#if os(macOS)
  import Darwin
  import Foundation

  /// Reconciles an uncommitted `apfs_preparation_started` execution journal left
  /// behind when `diskutil apfs resizeContainer` (e.g. `-69716: Storage system
  /// verify or repair failed`) or `addPartition` failed without changing the
  /// visible partition table or leaving trapped APFS space.
  ///
  /// Retires the matching journal (and its diagnostic `.performance.jsonl`
  /// timing log, if present) into `retired-execution-journals/` only when every
  /// guard holds simultaneously:
  /// 1. The journal is a well-formed, owner-only 4-line transcript that passes
  ///    full `EngineTranscriptDecoder` validation (including `inspection`,
  ///    `inventory`, `layout_digest`, `plan_digest` recomputation, and
  ///    inventory-to-plan matching), ends at `apfs_preparation_started` for
  ///    this exact admitted `resize` or `free` plan, and has no unexpected
  ///    companion files (only `<journal>.performance.jsonl` is allowed).
  /// 2. No active APFS preparation mutation (`diskutil apfs resizeContainer`,
  ///    `diskutil addPartition`, or `diskutil apfs updatePreboot`) is running
  ///    (and process inspection succeeds with no unreadable `(diskutil)`),
  ///    verified both before and after reading the live disk snapshot.
  /// 3. The live disk snapshot still has the untouched 3-partition macOS frame
  ///    (`Apple_APFS_ISC`, macOS `Apple_APFS`, `Apple_APFS_Recovery`) on the
  ///    plan's exact store, with `CapacityCeiling == size` (zero trapped APFS
  ///    space), no interrupted tight-notch recovery checkpoint, and exact
  ///    pre-mutation geometry matching the journaled plan (`macOS.end ==
  ///    plan.offset + plan.length` for `resize`, `macOS.end == plan.offset` and
  ///    `plan.offset + plan.length <= recovery.offset` for `free`).
  ///
  /// Note on scope: visible disk geometry cannot rule out internal APFS or
  /// Preboot side effects from an earlier failed `diskutil` call; instead,
  /// verifying the untouched partition layout, equal APFS container ceiling,
  /// and absence of active resizes ensures retrying `prepare_target` cannot
  /// double-shrink an already-shrunk container or collide with a created stub,
  /// while `diskutil`'s own pre-resize verification still guards internal APFS
  /// health.
  ///
  /// Retirement moves the optional `.performance.jsonl` timing log first so any
  /// failure before the primary `.jsonl` `renameat` leaves the primary journal
  /// active in `execution-journals/`. Moving the primary `.jsonl` via `renameat`
  /// is the commit point; if a subsequent `fsync` fails, the error aborts the
  /// current submission without invoking the executor (note that the primary
  /// journal has already been moved out of `execution-journals/` in the
  /// filesystem namespace).
  ///
  /// Positively verified clean or checkpointed resume states return
  /// `.notApplicable`. Confirmed intact uncommitted `apfs_preparation_started`
  /// journals that fail live verification return `.leftInPlace` (preserving
  /// recovery markers; the engine's `validate_stage1_resume` deterministically
  /// rejects them with `AmbiguousMutationState` before any disk operation).
  /// Unverifiable, corrupted, truncated, or unsafe journal states throw so the
  /// helper terminates submission without clearing recovery markers or invoking
  /// the executor.
  enum UncommittedAPFSJournalReconciler {
    enum CandidateKind: String, Equatable, Sendable {
      case resize
      case free
    }

    struct ParsedJournal: Equatable, Sendable {
      let planDigest: String
      let deviceIdentifier: String
      let storeIdentifier: String
      let candidateKind: CandidateKind
      let sourceIdentifier: String
      let offsetBytes: UInt64
      let lengthBytes: UInt64
    }

    enum Outcome: Equatable, Sendable {
      /// No uncommitted `apfs_preparation_started` journal matched this package:
      /// journal is absent, a clean 0-byte initial file, a read-only 1–3 record
      /// transcript, or a positively verified checkpointed/completed resume.
      case notApplicable
      /// A decoder-verified uncommitted `apfs_preparation_started` journal
      /// exists for this package, but live safety/disk verification or an
      /// orphaned companion file prevented retirement. Callers must preserve
      /// recovery markers (`trapped-space-observation.json`,
      /// `interrupted-tight-notch.json`, `last-install-boot-session`).
      case leftInPlace
      /// The uncommitted journal (and optional `.performance.jsonl` companion)
      /// was retired into `retired-execution-journals/`.
      case reconciled
    }

    struct JournalIdentity: Equatable, Sendable {
      let dev: dev_t
      let ino: ino_t
      let size: off_t
    }

    private struct CandidateRead {
      let transcript: Data
      let identity: JournalIdentity
      let hasPerformanceCompanion: Bool
      let hasOtherCompanion: Bool
    }

    private enum CandidateScanResult {
      /// Journal is absent or is a verified empty (0-byte) initial journal with
      /// no non-performance companion files.
      case absentOrEmpty
      case candidate(CandidateRead)
      case unsafeOrUnreadable
    }

    enum RetirementError: Error, Equatable {
      case unsafeOrUnverifiableJournal
      case unsafeWorkingDirectory
      case unsafeJournalDirectory
      case journalChangedBeforeRename
      case unsafePerformanceCompanion
      case archiveCreationFailed
      case renameFailed(Int32)
      case syncFailed(Int32)
    }

    /// Matches `PinnedAsahiEngineExecutor.maximumTranscriptBytes` (4 MiB).
    static let maximumTranscriptBytes: Int64 = 4 * 1024 * 1024
    static let performanceCompanionSuffix = ".performance.jsonl"

    static func reconcileIfUnchanged(
      package: ImportedEngineHandoffPackage,
      workingDirectory: URL,
      disks: any RemovalDiskOperating,
      expectedOwner: uid_t = geteuid(),
      retireOverride: ((URL, String, [URL]) throws -> Void)? = nil
    ) throws -> Outcome {
      guard
        let journalURL = EngineJournalLocator.journalURL(
          workingDirectory: workingDirectory,
          bindingDigest: package.bindingDigest
        )
      else {
        return .notApplicable
      }

      let journalsDir = workingDirectory.appendingPathComponent(
        "execution-journals",
        isDirectory: true
      )
      let filename = journalURL.lastPathComponent

      let initial: CandidateRead
      switch scanUncommittedJournalCandidate(
        filename: filename,
        in: journalsDir,
        expectedOwner: expectedOwner
      ) {
      case .absentOrEmpty:
        return .notApplicable
      case .unsafeOrUnreadable:
        // Never clear recovery markers or invoke the executor when the journal
        // file/directory state cannot be verified (e.g. symlink, bad mode,
        // readdir error, or 0-byte journal paired with orphaned evidence).
        throw RetirementError.unsafeOrUnverifiableJournal
      case .candidate(let read):
        initial = read
      }

      // Positively classify the journal using EngineTranscriptDecoder before
      // deciding whether it is a valid clean/resume state, a confirmed
      // uncommitted apfs_preparation_started journal, or an unverifiable state.
      guard let envelopes = decodeExactNewlineTranscript(initial.transcript) else {
        // Truncated (e.g. partial 5th checkpoint line), malformed, or forged
        // transcripts are unverifiable: fail closed at the helper boundary.
        throw RetirementError.unsafeOrUnverifiableJournal
      }

      if isConfirmedCleanOrCheckpointedResume(
        envelopes,
        hasOtherCompanion: initial.hasOtherCompanion
      ) {
        return .notApplicable
      }

      // Anything else with non-performance companions (e.g. a valid 4-record
      // apfs_preparation_started journal with orphaned checkpoint evidence) must
      // remain in place without clearing recovery markers.
      if initial.hasOtherCompanion {
        guard isConfirmedUncommittedAPFS(envelopes) else {
          throw RetirementError.unsafeOrUnverifiableJournal
        }
        return .leftInPlace
      }

      guard
        let parsed = extractReconcilableAPFSPlan(
          envelopes,
          expectedPlanDigest: package.planDigest,
          expectedDeviceIdentifier: package.deviceIdentifier,
          expectedStoreIdentifier: package.storeIdentifier
        )
      else {
        // Confirmed uncommitted resize/free apfs_preparation_started journal
        // whose plan digest or device/store identifiers do not match this
        // submission stays in place for engine rejection; any other
        // uncommitted, incompatible (e.g. replace/repair), or unexpected
        // transcript state fails closed at the helper boundary.
        if isConfirmedUncommittedAPFS(envelopes) {
          return .leftInPlace
        }
        throw RetirementError.unsafeOrUnverifiableJournal
      }

      guard !disks.hasActiveAPFSPreparationProcess() else {
        return .leftInPlace
      }

      let snapshot: RemovalSnapshot
      do {
        snapshot = try disks.snapshot()
      } catch {
        return .leftInPlace
      }

      guard snapshotProvesUntouchedLayout(snapshot, for: parsed, disks: disks) else {
        return .leftInPlace
      }

      // Re-verify no active APFS preparation mutation started while reading the
      // disk snapshot.
      guard !disks.hasActiveAPFSPreparationProcess() else {
        return .leftInPlace
      }

      let removalName = "reconciled-\(UUID().uuidString)"
      if let retireOverride {
        guard
          case .candidate(let rechecked) = scanUncommittedJournalCandidate(
            filename: filename,
            in: journalsDir,
            expectedOwner: expectedOwner
          ),
          !rechecked.hasOtherCompanion,
          rechecked.identity == initial.identity,
          rechecked.transcript == initial.transcript
        else {
          throw RetirementError.journalChangedBeforeRename
        }
        var files = [URL]()
        if rechecked.hasPerformanceCompanion {
          files.append(journalsDir.appendingPathComponent(filename + performanceCompanionSuffix))
        }
        files.append(journalURL)
        try retireOverride(workingDirectory, removalName, files)
        return .reconciled
      }

      try retireJournalAtomically(
        filename: filename,
        expectedIdentity: initial.identity,
        expectedTranscript: initial.transcript,
        workingDirectory: workingDirectory,
        removalName: removalName,
        expectedOwner: expectedOwner
      )
      return .reconciled
    }

    /// Validates `transcript` with the full `EngineTranscriptDecoder` contract
    /// (inspection, inventory, layout digest, recomputed plan digest, and
    /// inventory-to-plan matching) and then enforces the strict 4-line
    /// `apfs_preparation_started` shape for this exact admitted `resize` or
    /// `free` plan.
    static func parseUncommittedAPFSJournal(
      _ transcript: Data,
      expectedPlanDigest: String,
      expectedDeviceIdentifier: String,
      expectedStoreIdentifier: String
    ) -> ParsedJournal? {
      guard let envelopes = decodeExactNewlineTranscript(transcript) else {
        return nil
      }
      return extractReconcilableAPFSPlan(
        envelopes,
        expectedPlanDigest: expectedPlanDigest,
        expectedDeviceIdentifier: expectedDeviceIdentifier,
        expectedStoreIdentifier: expectedStoreIdentifier
      )
    }

    private static func decodeExactNewlineTranscript(_ transcript: Data)
      -> [EngineContractEnvelope]?
    {
      guard transcript.last == 0x0A else { return nil }
      let rawLines = transcript.split(separator: 0x0A, omittingEmptySubsequences: false).dropLast()
      guard !rawLines.isEmpty, rawLines.allSatisfy({ !$0.isEmpty }) else { return nil }
      guard let envelopes = try? EngineTranscriptDecoder().decode(transcript),
        envelopes.count == rawLines.count
      else {
        return nil
      }
      return envelopes
    }

    private struct EngineStageSpec {
      let event: String
      let checkpoint: String
      let phase: String
      let retryableBeforeCheckpoint: Bool
    }

    /// Mirrors `omarchy_stage1.STAGES`, `omarchy_stage1.REPLACE_STAGES`, and
    /// `omarchy_repair.REPAIR_STAGES` verbatim.
    private static func stageSequence(for candidateKind: String) -> (
      stages: [EngineStageSpec], completionOutcome: String
    )? {
      let baseInstallStages: [EngineStageSpec] = [
        EngineStageSpec(
          event: "apfs_preparation_started",
          checkpoint: "apfs-target-prepared",
          phase: "apfs_preparation",
          retryableBeforeCheckpoint: false
        ),
        EngineStageSpec(
          event: "stub_and_esp_started",
          checkpoint: "stub-and-esp-installed",
          phase: "stub_and_esp",
          retryableBeforeCheckpoint: false
        ),
        EngineStageSpec(
          event: "recovery_handoff_started",
          checkpoint: "recovery-handoff-prepared",
          phase: "awaiting_recovery",
          retryableBeforeCheckpoint: true
        ),
      ]
      switch candidateKind {
      case "resize", "free":
        return (baseInstallStages, "awaiting_recovery")
      case "replace":
        return (
          [
            EngineStageSpec(
              event: "existing_removal_started",
              checkpoint: "existing-install-removed",
              phase: "existing_removal",
              retryableBeforeCheckpoint: false
            )
          ] + baseInstallStages,
          "awaiting_recovery"
        )
      case "repair":
        return (
          [
            EngineStageSpec(
              event: "existing_install_validation_started",
              checkpoint: "existing-install-validated",
              phase: "preflight",
              retryableBeforeCheckpoint: true
            ),
            EngineStageSpec(
              event: "repair_content_write_started",
              checkpoint: "repair-content-written",
              phase: "stub_and_esp",
              retryableBeforeCheckpoint: false
            ),
            EngineStageSpec(
              event: "repair_readback_validation_started",
              checkpoint: "repair-content-validated",
              phase: "awaiting_recovery",
              retryableBeforeCheckpoint: true
            ),
            EngineStageSpec(
              event: "repair_boot_policy_authorization_started",
              checkpoint: "repair-boot-policy-authorized",
              phase: "boot_policy",
              retryableBeforeCheckpoint: true
            ),
          ],
          "installed"
        )
      default:
        return nil
      }
    }

    /// Positively identifies journals that are valid for normal execution/resume
    /// under `omarchy_stage1.validate_stage1_resume` and `omarchy_repair.run_repair`:
    /// - Read-only 1–3 record journals (`inspection`, `inventory`, `plan`) with
    ///   no mutation events and no non-performance companion files.
    /// - Ordered candidate-specific stage sequences where every checkpoint has
    ///   its preceding intent event, every uncheckpointed started stage is
    ///   explicitly `retryableBeforeCheckpoint`, and any `completion` record
    ///   matches the candidate's expected outcome with all required checkpoints
    ///   recorded.
    private static func isConfirmedCleanOrCheckpointedResume(
      _ envelopes: [EngineContractEnvelope],
      hasOtherCompanion: Bool
    ) -> Bool {
      if envelopes.count <= 3 {
        let readOnly = envelopes.allSatisfy {
          switch $0.message {
          case .inspection, .inventory, .plan: return true
          case .event, .checkpoint, .completion: return false
          }
        }
        return readOnly && !hasOtherCompanion
      }

      guard case .inspection = envelopes[0].message,
        case .inventory = envelopes[1].message,
        case .plan(let plan) = envelopes[2].message,
        let spec = stageSequence(for: plan.candidateKind)
      else {
        return false
      }

      var stageIndex = 0
      var stageStarted = false
      var completedOutcome: String?

      for envelope in envelopes.dropFirst(3) {
        // Nothing may appear after a completion record.
        if completedOutcome != nil {
          return false
        }
        switch envelope.message {
        case .inspection, .inventory, .plan:
          return false
        case .event(let event):
          guard stageIndex < spec.stages.count,
            !stageStarted,
            event.planDigest == plan.planDigest,
            event.name == spec.stages[stageIndex].event
          else {
            return false
          }
          stageStarted = true
        case .checkpoint(let checkpoint):
          guard stageIndex < spec.stages.count,
            stageStarted,
            checkpoint.planDigest == plan.planDigest,
            checkpoint.identifier == spec.stages[stageIndex].checkpoint,
            checkpoint.phase == spec.stages[stageIndex].phase
          else {
            return false
          }
          stageStarted = false
          stageIndex += 1
        case .completion(let completion):
          guard completion.planDigest == plan.planDigest,
            completion.outcome == spec.completionOutcome,
            !stageStarted,
            stageIndex == spec.stages.count
          else {
            return false
          }
          completedOutcome = completion.outcome
        }
      }

      if completedOutcome != nil {
        return true
      }
      if stageStarted {
        return spec.stages[stageIndex].retryableBeforeCheckpoint
      }
      return true
    }

    /// True only for a decoder-verified 4-record `resize` or `free` transcript
    /// ending in `apfs_preparation_started` (guaranteed to be rejected
    /// immediately by `validate_stage1_resume` with `AmbiguousMutationState`).
    private static func isConfirmedUncommittedAPFS(_ envelopes: [EngineContractEnvelope]) -> Bool {
      guard envelopes.count == 4,
        case .inspection = envelopes[0].message,
        case .inventory = envelopes[1].message,
        case .plan(let plan) = envelopes[2].message,
        case .event(let event) = envelopes[3].message,
        CandidateKind(rawValue: plan.candidateKind) != nil,
        event.planDigest == plan.planDigest,
        event.name == "apfs_preparation_started"
      else {
        return false
      }
      return true
    }

    private static func extractReconcilableAPFSPlan(
      _ envelopes: [EngineContractEnvelope],
      expectedPlanDigest: String,
      expectedDeviceIdentifier: String,
      expectedStoreIdentifier: String
    ) -> ParsedJournal? {
      guard envelopes.count == 4,
        case .inspection(let inspection) = envelopes[0].message,
        case .inventory = envelopes[1].message,
        case .plan(let plan) = envelopes[2].message,
        case .event(let event) = envelopes[3].message,
        inspection.support == "supported",
        inspection.deviceIdentifier == expectedDeviceIdentifier,
        plan.planDigest == expectedPlanDigest,
        plan.deviceIdentifier == expectedDeviceIdentifier,
        plan.storeIdentifier == expectedStoreIdentifier,
        let candidateKind = CandidateKind(rawValue: plan.candidateKind),
        !plan.sourceIdentifier.isEmpty,
        plan.lengthBytes > 0,
        !plan.offsetBytes.addingReportingOverflow(plan.lengthBytes).overflow,
        event.planDigest == plan.planDigest,
        event.name == "apfs_preparation_started"
      else {
        return nil
      }

      return ParsedJournal(
        planDigest: plan.planDigest,
        deviceIdentifier: plan.deviceIdentifier,
        storeIdentifier: plan.storeIdentifier,
        candidateKind: candidateKind,
        sourceIdentifier: plan.sourceIdentifier,
        offsetBytes: plan.offsetBytes,
        lengthBytes: plan.lengthBytes
      )
    }

    /// Returns true only when `snapshot` confirms the untouched 3-partition
    /// macOS frame, equal APFS container ceiling (`CapacityCeiling == size`),
    /// no interrupted tight-notch recovery checkpoint, and exact pre-mutation
    /// geometry matching `plan`.
    static func snapshotProvesUntouchedLayout(
      _ snapshot: RemovalSnapshot,
      for plan: ParsedJournal,
      disks: any RemovalDiskOperating
    ) -> Bool {
      guard snapshot.disk == plan.storeIdentifier else { return false }
      let parts = snapshot.partitions.sorted { $0.offset < $1.offset }
      guard parts.count == 3,
        Set(parts.map(\.uuid)).count == 3,
        parts.allSatisfy({ $0.size > 0 && !$0.offset.addingReportingOverflow($0.size).overflow }),
        zip(parts, parts.dropFirst()).allSatisfy({ $0.end <= $1.offset }),
        parts[2].end <= snapshot.diskSize
      else {
        return false
      }

      let isc = parts[0]
      let macOS = parts[1]
      let recovery = parts[2]
      guard isc.type == "Apple_APFS_ISC",
        macOS.type == "Apple_APFS",
        macOS.uuid == snapshot.macOSStoreUUID,
        recovery.type == "Apple_APFS_Recovery",
        snapshot.containers.filter({
          $0.storeUUID == macOS.uuid && $0.uuid == snapshot.macOSContainerUUID
        }).count == 1
      else {
        return false
      }

      // Strictly require verified APFS container ceiling matching partition size
      // so trapped space (CapacityCeiling < size) or unreadable ceilings fail closed.
      guard let ceiling = snapshot.macOSContainerCeiling, ceiling == macOS.size else {
        return false
      }

      // Never retire a journal if an interrupted tight-notch recovery checkpoint
      // is present, mismatched, or unreadable.
      let candidateTarget = recovery.offset - macOS.offset
      guard
        disks.interruptedTightNotchState(
          macOS: macOS,
          target: candidateTarget,
          in: snapshot
        ) == .absent
      else {
        return false
      }

      let planEnd = plan.offsetBytes + plan.lengthBytes
      switch plan.candidateKind {
      case .resize:
        // Source partition must still be the running macOS APFS store, its end
        // must still equal planEnd (proving zero bytes were shrunk), and no
        // >= 1 GiB free gap may sit after it.
        guard macOS.identifier == plan.sourceIdentifier,
          macOS.offset <= plan.offsetBytes,
          macOS.end == planEnd,
          recovery.offset - macOS.end < RemovalLayout.minimumFreeSpace
        else {
          return false
        }
        return true
      case .free:
        // Match the engine's `_find_free_extent` contract: no middle partitions
        // exist (parts.count == 3), the free extent starts at the exact
        // approved offset (`macOS.end == plan.offsetBytes`), and enough
        // unallocated space remains before Recovery (`planEnd <= recovery.offset`).
        guard macOS.end == plan.offsetBytes,
          planEnd <= recovery.offset
        else {
          return false
        }
        return true
      }
    }

    /// Scans `directory` safely without following symlinks, verifying owner-only
    /// permissions, checking `readdir` errors via `errno`, recording whether
    /// `<filename>.performance.jsonl` or any other companion exists, and reading
    /// `filename` along with its `(st_dev, st_ino, st_size)` identity.
    private static func scanUncommittedJournalCandidate(
      filename: String,
      in directory: URL,
      expectedOwner: uid_t
    ) -> CandidateScanResult {
      let dirFD = Darwin.open(
        directory.path,
        O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
      )
      guard dirFD >= 0 else {
        return errno == ENOENT ? .absentOrEmpty : .unsafeOrUnreadable
      }
      defer { Darwin.close(dirFD) }

      return scanOpenJournalDirectory(
        dirFD: dirFD,
        filename: filename,
        expectedOwner: expectedOwner
      )
    }

    private static func scanOpenJournalDirectory(
      dirFD: Int32,
      filename: String,
      expectedOwner: uid_t
    ) -> CandidateScanResult {
      var dirStat = stat()
      guard fstat(dirFD, &dirStat) == 0,
        (dirStat.st_mode & S_IFMT) == S_IFDIR,
        dirStat.st_uid == expectedOwner,
        dirStat.st_mode & 0o077 == 0
      else {
        return .unsafeOrUnreadable
      }

      let listFD = dup(dirFD)
      guard listFD >= 0, let stream = fdopendir(listFD) else {
        if listFD >= 0 { Darwin.close(listFD) }
        return .unsafeOrUnreadable
      }
      defer { closedir(stream) }

      let companionPrefix = filename + "."
      let allowedPerformanceCompanion = filename + performanceCompanionSuffix
      var foundJournal = false
      var hasPerformanceCompanion = false
      var hasOtherCompanion = false
      while true {
        errno = 0
        guard let entry = readdir(stream) else {
          if errno != 0 {
            return .unsafeOrUnreadable
          }
          break
        }
        let name = withUnsafeBytes(of: entry.pointee.d_name) {
          String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
        }
        if name == filename {
          foundJournal = true
        } else if name == allowedPerformanceCompanion {
          hasPerformanceCompanion = true
        } else if name.hasPrefix(companionPrefix) {
          hasOtherCompanion = true
        }
      }
      guard foundJournal else {
        // Orphaned companion evidence without a journal is unverifiable.
        return hasOtherCompanion ? .unsafeOrUnreadable : .absentOrEmpty
      }

      let fileFD = openat(dirFD, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
      guard fileFD >= 0 else { return .unsafeOrUnreadable }
      defer { Darwin.close(fileFD) }

      var fileStat = stat()
      guard fstat(fileFD, &fileStat) == 0,
        (fileStat.st_mode & S_IFMT) == S_IFREG,
        fileStat.st_uid == expectedOwner,
        fileStat.st_mode & 0o077 == 0,
        fileStat.st_size >= 0,
        fileStat.st_size <= maximumTranscriptBytes
      else {
        return .unsafeOrUnreadable
      }

      // A verified 0-byte regular file is a valid initial journal accepted by
      // both PinnedAsahiEngineExecutor and omarchy_contract.Journal, provided
      // no non-performance companion exists.
      if fileStat.st_size == 0 {
        return hasOtherCompanion ? .unsafeOrUnreadable : .absentOrEmpty
      }

      let handle = FileHandle(fileDescriptor: fileFD, closeOnDealloc: false)
      guard let data = try? handle.readToEnd(),
        data.count == Int(fileStat.st_size)
      else {
        return .unsafeOrUnreadable
      }

      let identity = JournalIdentity(
        dev: fileStat.st_dev,
        ino: fileStat.st_ino,
        size: fileStat.st_size
      )
      return .candidate(
        CandidateRead(
          transcript: data,
          identity: identity,
          hasPerformanceCompanion: hasPerformanceCompanion,
          hasOtherCompanion: hasOtherCompanion
        )
      )
    }

    /// Retires the optional `.performance.jsonl` timing companion first, then
    /// commits retirement via POSIX `renameat` on the primary `.jsonl` journal
    /// using open directory file descriptors and verified
    /// `(st_dev, st_ino, st_size)` identity, followed by `fsync` on every
    /// modified directory.
    private static func retireJournalAtomically(
      filename: String,
      expectedIdentity: JournalIdentity,
      expectedTranscript: Data,
      workingDirectory: URL,
      removalName: String,
      expectedOwner: uid_t
    ) throws {
      let workFD = Darwin.open(
        workingDirectory.path,
        O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
      )
      guard workFD >= 0 else { throw RetirementError.unsafeWorkingDirectory }
      defer { Darwin.close(workFD) }

      var workStat = stat()
      guard fstat(workFD, &workStat) == 0,
        (workStat.st_mode & S_IFMT) == S_IFDIR,
        workStat.st_uid == expectedOwner,
        workStat.st_mode & 0o077 == 0
      else {
        throw RetirementError.unsafeWorkingDirectory
      }

      let journalsFD = openat(
        workFD,
        "execution-journals",
        O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
      )
      guard journalsFD >= 0 else { throw RetirementError.unsafeJournalDirectory }
      defer { Darwin.close(journalsFD) }

      guard
        case .candidate(let rechecked) = scanOpenJournalDirectory(
          dirFD: journalsFD,
          filename: filename,
          expectedOwner: expectedOwner
        ),
        !rechecked.hasOtherCompanion,
        rechecked.identity == expectedIdentity,
        rechecked.transcript == expectedTranscript
      else {
        throw RetirementError.journalChangedBeforeRename
      }

      let perfFilename = filename + performanceCompanionSuffix
      if rechecked.hasPerformanceCompanion {
        var perfStat = stat()
        guard fstatat(journalsFD, perfFilename, &perfStat, AT_SYMLINK_NOFOLLOW) == 0,
          (perfStat.st_mode & S_IFMT) == S_IFREG,
          perfStat.st_uid == expectedOwner,
          perfStat.st_mode & 0o077 == 0
        else {
          throw RetirementError.unsafePerformanceCompanion
        }
      }

      // Open or create `retired-execution-journals/` safely relative to workFD.
      if mkdirat(workFD, "retired-execution-journals", S_IRWXU) != 0 && errno != EEXIST {
        throw RetirementError.archiveCreationFailed
      }
      let retiredFD = openat(
        workFD,
        "retired-execution-journals",
        O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
      )
      guard retiredFD >= 0 else { throw RetirementError.archiveCreationFailed }
      defer { Darwin.close(retiredFD) }

      var retiredStat = stat()
      guard fstat(retiredFD, &retiredStat) == 0,
        (retiredStat.st_mode & S_IFMT) == S_IFDIR,
        retiredStat.st_uid == expectedOwner,
        retiredStat.st_mode & 0o077 == 0
      else {
        throw RetirementError.archiveCreationFailed
      }

      // Create a fresh unique destination directory under retiredFD.
      var destName = removalName
      var attempt = 1
      while mkdirat(retiredFD, destName, S_IRWXU) != 0 {
        guard errno == EEXIST, attempt < 100 else {
          throw RetirementError.archiveCreationFailed
        }
        attempt += 1
        destName = "\(removalName)-\(attempt)"
      }

      let destFD = openat(
        retiredFD,
        destName,
        O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
      )
      guard destFD >= 0 else { throw RetirementError.archiveCreationFailed }
      defer { Darwin.close(destFD) }

      // Move optional diagnostic performance log first so any failure before
      // the primary journal rename leaves the primary journal active.
      if rechecked.hasPerformanceCompanion {
        guard renameat(journalsFD, perfFilename, destFD, perfFilename) == 0 else {
          throw RetirementError.renameFailed(errno)
        }
      }

      // Final inode check on the primary journal right before the commit renameat.
      var preRenameStat = stat()
      guard fstatat(journalsFD, filename, &preRenameStat, AT_SYMLINK_NOFOLLOW) == 0,
        preRenameStat.st_dev == expectedIdentity.dev,
        preRenameStat.st_ino == expectedIdentity.ino,
        preRenameStat.st_size == expectedIdentity.size
      else {
        throw RetirementError.journalChangedBeforeRename
      }

      guard renameat(journalsFD, filename, destFD, filename) == 0 else {
        throw RetirementError.renameFailed(errno)
      }

      for fd in [destFD, journalsFD, retiredFD, workFD] {
        guard fsync(fd) == 0 else {
          throw RetirementError.syncFailed(errno)
        }
      }
    }
  }
#endif
