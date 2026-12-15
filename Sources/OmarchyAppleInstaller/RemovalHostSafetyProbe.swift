#if os(macOS)
  import Darwin
  import Foundation

  /// Exact macOS APFS trapped-space geometry (`P > C`) bound to the partition's
  /// store UUID, APFS container UUID, disk, BSD identifier, and byte offset so
  /// reboot authorization proves a reboot occurred since *this* resize geometry
  /// was observed.
  struct TrappedSpaceGeometry: Equatable, Sendable, Codable {
    let disk: String
    let partitionIdentifier: String
    let partitionOffset: UInt64
    let storeUUID: String
    let containerUUID: String
    let partitionBytes: UInt64
    let containerCeilingBytes: UInt64

    var trappedBytes: UInt64 {
      partitionBytes > containerCeilingBytes ? partitionBytes - containerCeilingBytes : 0
    }
  }

  /// Durable record of trapped APFS geometry observed on a prior boot.
  /// Authorized only when no Omarchy install ran on this boot (`last-install-boot-session`
  /// and `execution-journals/` mtimes), the observation file's mtime and
  /// `observedAtUnixSeconds` are strictly prior to `kern.boottime`, age is
  /// within `maxObservationAgeSeconds`, and `bootSessionUUID` differs from
  /// the current boot. Cleared fail-closed on install submission and healthy
  /// non-trapped removal inspection, and cleared on removal completion.
  ///
  /// Note on OS boundary: macOS exposes no kernel APFS resize-epoch or devfs
  /// resize timestamp for already-exited external `diskutil` invocations, so
  /// this record guards against unrecorded same-boot stalls while the removal
  /// ticket also asks the owner to confirm they restarted since any interrupted
  /// disk resize.
  struct TrappedSpaceObservation: Equatable, Sendable, Codable {
    let bootSessionUUID: String
    let storeUUID: String
    let containerUUID: String
    let partitionOffset: UInt64
    let partitionBytes: UInt64
    let containerCeilingBytes: UInt64
    let observedAtUnixSeconds: Double

    var observedAt: Date {
      Date(timeIntervalSince1970: observedAtUnixSeconds)
    }

    func matches(_ geometry: TrappedSpaceGeometry) -> Bool {
      storeUUID == geometry.storeUUID
        && containerUUID == geometry.containerUUID
        && partitionOffset == geometry.partitionOffset
        && partitionBytes == geometry.partitionBytes
        && containerCeilingBytes == geometry.containerCeilingBytes
    }
  }

  /// Durable checkpoint for a tight-free-space trapped-space recovery
  /// (`gap < 1 GiB`). Written provisionally (`validated: false`, carrying
  /// `originalPartitionBytes` and `originalCeilingBytes`) immediately before
  /// Step 1 runs so an interruption right after Step 1 completes can still
  /// resume after journal reconciliation, then refreshed to `validated: true`
  /// with exact measured `postNotchPartitionBytes` once Step 1 validates.
  struct InterruptedTightNotchCheckpoint: Equatable, Sendable, Codable {
    let storeUUID: String
    let containerUUID: String
    let partitionOffset: UInt64
    let postNotchPartitionBytes: UInt64
    let targetMacOSBytes: UInt64
    let validated: Bool
    let originalPartitionBytes: UInt64?
    let originalCeilingBytes: UInt64?

    init(
      storeUUID: String,
      containerUUID: String,
      partitionOffset: UInt64,
      postNotchPartitionBytes: UInt64,
      targetMacOSBytes: UInt64,
      validated: Bool = true,
      originalPartitionBytes: UInt64? = nil,
      originalCeilingBytes: UInt64? = nil
    ) {
      self.storeUUID = storeUUID
      self.containerUUID = containerUUID
      self.partitionOffset = partitionOffset
      self.postNotchPartitionBytes = postNotchPartitionBytes
      self.targetMacOSBytes = targetMacOSBytes
      self.validated = validated
      self.originalPartitionBytes = originalPartitionBytes
      self.originalCeilingBytes = originalCeilingBytes
    }

    init(from decoder: any Decoder) throws {
      let values = try decoder.container(keyedBy: CodingKeys.self)
      storeUUID = try values.decode(String.self, forKey: .storeUUID)
      containerUUID = try values.decode(String.self, forKey: .containerUUID)
      partitionOffset = try values.decode(UInt64.self, forKey: .partitionOffset)
      postNotchPartitionBytes = try values.decode(UInt64.self, forKey: .postNotchPartitionBytes)
      targetMacOSBytes = try values.decode(UInt64.self, forKey: .targetMacOSBytes)
      if values.contains(.validated) {
        validated = try values.decode(Bool.self, forKey: .validated)
      } else {
        validated = true
      }
      if values.contains(.originalPartitionBytes) {
        originalPartitionBytes = try values.decode(UInt64.self, forKey: .originalPartitionBytes)
      } else {
        originalPartitionBytes = nil
      }
      if values.contains(.originalCeilingBytes) {
        originalCeilingBytes = try values.decode(UInt64.self, forKey: .originalCeilingBytes)
      } else {
        originalCeilingBytes = nil
      }
    }

    func matchesLivePartitionSize(_ liveSize: UInt64) -> Bool {
      if validated {
        return postNotchPartitionBytes == liveSize
      }
      guard let originalPartitionBytes, let originalCeilingBytes,
        liveSize >= originalCeilingBytes,
        liveSize < originalPartitionBytes
      else {
        return false
      }
      let delta =
        postNotchPartitionBytes >= liveSize
        ? postNotchPartitionBytes - liveSize
        : liveSize - postNotchPartitionBytes
      return delta <= InstallBootSessionMarker.tightNotchAlignmentTolerance
    }
  }

  /// Reads and writes `<workingDirectory>/last-install-boot-session`, checks
  /// `execution-journals/` modification times against `kern.boottime`, and
  /// manages `<workingDirectory>/trapped-space-observation.json` so
  /// `Remove Omarchy` never resizes a container from a same-boot stalled resize.
  enum InstallBootSessionMarker {
    static let fileName = "last-install-boot-session"
    static let trappedObservationFileName = "trapped-space-observation.json"
    static let interruptedTightNotchFileName = "interrupted-tight-notch.json"
    static let executionJournalsDirectoryName = "execution-journals"
    /// Maximum age of a pre-boot observation before a fresh restart is required.
    static let maxObservationAgeSeconds: TimeInterval = 24 * 60 * 60

    /// Validates and canonicalizes a standard 36-character UUID string.
    /// Rejects truncated, empty, or malformed tokens so corrupted markers
    /// can never compare unequal and falsely authorize a same-boot repair.
    static func normalizeUUID(_ raw: String) -> String? {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard trimmed.count == 36, let parsed = UUID(uuidString: trimmed) else {
        return nil
      }
      return parsed.uuidString
    }

    static func currentBootSessionUUID() throws -> String {
      let raw = try SysctlHardwarePropertyReader().string(named: "kern.bootsessionuuid")
      guard let normalized = normalizeUUID(raw) else {
        throw AppleSiliconHostInspectionError.invalidHardwareProperty("kern.bootsessionuuid")
      }
      return normalized
    }

    static func currentBootTime() throws -> Date {
      var boot = timeval()
      var size = MemoryLayout<timeval>.size
      guard sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0,
        size == MemoryLayout<timeval>.size,
        boot.tv_sec > 0
      else {
        throw AppleSiliconHostInspectionError.hardwarePropertyUnavailable("kern.boottime")
      }
      return Date(
        timeIntervalSince1970: TimeInterval(boot.tv_sec) + TimeInterval(boot.tv_usec) / 1_000_000
      )
    }

    static func write(uuid: String, in workingDirectory: URL) throws {
      guard let normalized = normalizeUUID(uuid) else {
        throw AppleSiliconHostInspectionError.invalidHardwareProperty("kern.bootsessionuuid")
      }
      let markerURL = workingDirectory.appendingPathComponent(fileName, isDirectory: false)
      try writeRemovalRecord(Data((normalized + "\n").utf8), to: markerURL, in: workingDirectory)
      _ = Darwin.chmod(markerURL.path, S_IRUSR | S_IWUSR)
    }

    enum MarkerReadResult: Equatable {
      case present(String)
      case absent
      case unreadable
    }

    static func read(in workingDirectory: URL) -> MarkerReadResult {
      let url = workingDirectory.appendingPathComponent(fileName, isDirectory: false)
      switch readSmallRegularFile(at: url, maxBytes: 256) {
      case .absent:
        return .absent
      case .unreadable:
        return .unreadable
      case .data(let data, _):
        let raw = String(decoding: data, as: UTF8.self)
        guard let normalized = normalizeUUID(raw) else { return .unreadable }
        return .present(normalized)
      }
    }

    private enum SmallFileReadResult {
      case data(Data, modifiedAt: Date)
      case absent
      case unreadable
    }

    private static func readSmallRegularFile(at url: URL, maxBytes: Int) -> SmallFileReadResult {
      let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
      guard fd >= 0 else {
        return errno == ENOENT ? .absent : .unreadable
      }
      defer { Darwin.close(fd) }
      guard let read = readAllBytes(from: fd, maxBytes: maxBytes) else {
        return .unreadable
      }
      return .data(read.data, modifiedAt: read.modifiedAt)
    }

    private static func readAllBytes(
      from fd: Int32,
      maxBytes: Int
    ) -> (data: Data, modifiedAt: Date)? {
      var status = stat()
      guard fstat(fd, &status) == 0,
        (status.st_mode & S_IFMT) == S_IFREG,
        status.st_size > 0,
        status.st_size <= maxBytes
      else {
        return nil
      }
      let modified = modificationDate(from: status)
      let expected = Int(status.st_size)
      var buffer = [UInt8](repeating: 0, count: expected)
      var offset = 0
      while offset < expected {
        let count = buffer.withUnsafeMutableBytes { raw -> Int in
          guard let base = raw.baseAddress else { return -1 }
          return Darwin.read(fd, base.advanced(by: offset), expected - offset)
        }
        if count <= 0 {
          if count < 0 && errno == EINTR { continue }
          return nil
        }
        offset += count
      }
      return (Data(buffer), modified)
    }

    private static func modificationDate(from status: stat) -> Date {
      Date(
        timeIntervalSince1970: TimeInterval(status.st_mtimespec.tv_sec)
          + TimeInterval(status.st_mtimespec.tv_nsec) / 1_000_000_000
      )
    }

    private static func unlinkAndSyncFile(named name: String, in workingDirectory: URL) throws {
      let url = workingDirectory.appendingPathComponent(name, isDirectory: false)
      if Darwin.unlink(url.path) == 0 {
        try synchronizeDirectory(workingDirectory)
        return
      }
      let code = errno
      if code == ENOENT {
        return
      }
      throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    /// Returns the newest modification time of ANY file in `execution-journals/`
    /// (including `.performance.jsonl`, transcripts, evidence, and receipts).
    /// Returns `.absent` only when the directory genuinely does not exist (`ENOENT`);
    /// any permission, `readdir`, or `fstatat` failure returns `.unreadable` so
    /// callers fail closed.
    enum JournalMtimeResult: Equatable {
      case absent
      case empty
      case newest(Date)
      case unreadable
    }

    static func newestExecutionJournalMtime(in workingDirectory: URL) -> JournalMtimeResult {
      let journalsDir = workingDirectory.appendingPathComponent(
        executionJournalsDirectoryName, isDirectory: true
      )
      let fd = Darwin.open(journalsDir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard fd >= 0 else {
        return errno == ENOENT ? .absent : .unreadable
      }
      defer { Darwin.close(fd) }
      var dirStat = stat()
      guard fstat(fd, &dirStat) == 0, (dirStat.st_mode & S_IFMT) == S_IFDIR else {
        return .unreadable
      }
      let listing = Darwin.dup(fd)
      guard listing >= 0, let stream = fdopendir(listing) else {
        if listing >= 0 { Darwin.close(listing) }
        return .unreadable
      }
      defer { closedir(stream) }

      var newest: Date?
      while true {
        errno = 0
        guard let entry = readdir(stream) else {
          if errno != 0 {
            return .unreadable
          }
          break
        }
        let name = withUnsafeBytes(of: entry.pointee.d_name) {
          String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
        }
        if name == "." || name == ".." { continue }
        var itemStat = stat()
        guard fstatat(fd, name, &itemStat, AT_SYMLINK_NOFOLLOW) == 0 else {
          return .unreadable
        }
        let modified = modificationDate(from: itemStat)
        if let existing = newest {
          if modified > existing { newest = modified }
        } else {
          newest = modified
        }
      }
      if let newest {
        return .newest(newest)
      }
      return .empty
    }

    enum ObservationReadResult: Equatable {
      case present(TrappedSpaceObservation, modifiedAt: Date)
      case absent
      case unreadable
    }

    static func readTrappedObservation(in workingDirectory: URL) -> ObservationReadResult {
      let url = workingDirectory.appendingPathComponent(
        trappedObservationFileName, isDirectory: false
      )
      switch readSmallRegularFile(at: url, maxBytes: 4096) {
      case .absent:
        return .absent
      case .unreadable:
        return .unreadable
      case .data(let data, let modifiedAt):
        guard
          let decoded = try? JSONDecoder().decode(TrappedSpaceObservation.self, from: data),
          let normalizedBootUUID = normalizeUUID(decoded.bootSessionUUID),
          let normalizedStoreUUID = normalizeUUID(decoded.storeUUID),
          let normalizedContainerUUID = normalizeUUID(decoded.containerUUID),
          decoded.partitionBytes > 0,
          decoded.containerCeilingBytes > 0,
          decoded.containerCeilingBytes < decoded.partitionBytes,
          decoded.observedAtUnixSeconds.isFinite,
          decoded.observedAtUnixSeconds > 0
        else {
          return .unreadable
        }
        return .present(
          TrappedSpaceObservation(
            bootSessionUUID: normalizedBootUUID,
            storeUUID: normalizedStoreUUID,
            containerUUID: normalizedContainerUUID,
            partitionOffset: decoded.partitionOffset,
            partitionBytes: decoded.partitionBytes,
            containerCeilingBytes: decoded.containerCeilingBytes,
            observedAtUnixSeconds: decoded.observedAtUnixSeconds
          ),
          modifiedAt: modifiedAt
        )
      }
    }

    static func writeTrappedObservation(
      _ observation: TrappedSpaceObservation,
      in workingDirectory: URL
    ) throws {
      guard let normalizedBootUUID = normalizeUUID(observation.bootSessionUUID),
        let normalizedStoreUUID = normalizeUUID(observation.storeUUID),
        let normalizedContainerUUID = normalizeUUID(observation.containerUUID),
        observation.partitionBytes > 0,
        observation.containerCeilingBytes > 0,
        observation.containerCeilingBytes < observation.partitionBytes,
        observation.observedAtUnixSeconds.isFinite,
        observation.observedAtUnixSeconds > 0
      else {
        throw AppleSiliconHostInspectionError.invalidHardwareProperty("trapped-space-observation")
      }
      let canonical = TrappedSpaceObservation(
        bootSessionUUID: normalizedBootUUID,
        storeUUID: normalizedStoreUUID,
        containerUUID: normalizedContainerUUID,
        partitionOffset: observation.partitionOffset,
        partitionBytes: observation.partitionBytes,
        containerCeilingBytes: observation.containerCeilingBytes,
        observedAtUnixSeconds: observation.observedAtUnixSeconds
      )
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      let data = try encoder.encode(canonical)
      let url = workingDirectory.appendingPathComponent(
        trappedObservationFileName, isDirectory: false
      )
      try writeRemovalRecord(data, to: url, in: workingDirectory)
      _ = Darwin.chmod(url.path, S_IRUSR | S_IWUSR)
    }

    static func clearTrappedObservation(in workingDirectory: URL) throws {
      try unlinkAndSyncFile(named: trappedObservationFileName, in: workingDirectory)
    }

    static let tightNotchAlignmentTolerance: UInt64 = 1_048_576

    enum InterruptedTightNotchReadResult: Equatable {
      case absent
      case unreadable
      case present(InterruptedTightNotchCheckpoint)
    }

    private static func canonicalizeInterruptedTightNotch(
      _ checkpoint: InterruptedTightNotchCheckpoint
    ) -> InterruptedTightNotchCheckpoint? {
      guard let normalizedStoreUUID = normalizeUUID(checkpoint.storeUUID),
        let normalizedContainerUUID = normalizeUUID(checkpoint.containerUUID),
        checkpoint.postNotchPartitionBytes > 0,
        checkpoint.targetMacOSBytes > checkpoint.postNotchPartitionBytes
      else {
        return nil
      }
      let remainingGap = checkpoint.targetMacOSBytes - checkpoint.postNotchPartitionBytes
      if checkpoint.validated {
        guard checkpoint.originalPartitionBytes == nil,
          checkpoint.originalCeilingBytes == nil,
          remainingGap >= RemovalLayout.minimumVerifiedNotchGap,
          remainingGap < RemovalLayout.minimumFreeSpace
        else {
          return nil
        }
      } else {
        guard let originalPartitionBytes = checkpoint.originalPartitionBytes,
          let originalCeilingBytes = checkpoint.originalCeilingBytes,
          originalCeilingBytes > 0,
          originalCeilingBytes < checkpoint.postNotchPartitionBytes,
          checkpoint.postNotchPartitionBytes < originalPartitionBytes,
          originalPartitionBytes - checkpoint.postNotchPartitionBytes
            < RemovalLayout.minimumFreeSpace,
          originalPartitionBytes <= checkpoint.targetMacOSBytes,
          remainingGap >= RemovalLayout.minimumVerifiedNotchGap,
          remainingGap < RemovalLayout.minimumFreeSpace + tightNotchAlignmentTolerance
        else {
          return nil
        }
      }
      return InterruptedTightNotchCheckpoint(
        storeUUID: normalizedStoreUUID,
        containerUUID: normalizedContainerUUID,
        partitionOffset: checkpoint.partitionOffset,
        postNotchPartitionBytes: checkpoint.postNotchPartitionBytes,
        targetMacOSBytes: checkpoint.targetMacOSBytes,
        validated: checkpoint.validated,
        originalPartitionBytes: checkpoint.originalPartitionBytes,
        originalCeilingBytes: checkpoint.originalCeilingBytes
      )
    }

    static func readInterruptedTightNotch(
      in workingDirectory: URL
    ) -> InterruptedTightNotchReadResult {
      let url = workingDirectory.appendingPathComponent(
        interruptedTightNotchFileName, isDirectory: false
      )
      switch readSmallRegularFile(at: url, maxBytes: 4096) {
      case .absent:
        return .absent
      case .unreadable:
        return .unreadable
      case .data(let data, _):
        guard
          let decoded = try? JSONDecoder().decode(InterruptedTightNotchCheckpoint.self, from: data),
          let canonical = canonicalizeInterruptedTightNotch(decoded)
        else {
          return .unreadable
        }
        return .present(canonical)
      }
    }

    static func writeInterruptedTightNotch(
      _ checkpoint: InterruptedTightNotchCheckpoint,
      in workingDirectory: URL
    ) throws {
      guard let canonical = canonicalizeInterruptedTightNotch(checkpoint) else {
        throw AppleSiliconHostInspectionError.invalidHardwareProperty("interrupted-tight-notch")
      }
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      let data = try encoder.encode(canonical)
      let url = workingDirectory.appendingPathComponent(
        interruptedTightNotchFileName, isDirectory: false
      )
      try writeRemovalRecord(data, to: url, in: workingDirectory)
      _ = Darwin.chmod(url.path, S_IRUSR | S_IWUSR)
    }

    static func clearInterruptedTightNotch(in workingDirectory: URL) throws {
      try unlinkAndSyncFile(named: interruptedTightNotchFileName, in: workingDirectory)
    }
  }

  enum InterruptedTightNotchMatchState: Equatable, Sendable {
    case absent
    case mismatch
    case unreadable
    case matches(InterruptedTightNotchCheckpoint)
  }

  /// Injectable safety seam guarding `Remove Omarchy` against concurrent APFS
  /// resizes and same-boot trapped-space repair attempts.
  protocol RemovalHostSafetyProbing: Sendable {
    func hasActiveResizeProcess() -> Bool
    func hasActiveAPFSPreparationProcess() -> Bool
    func requireRebootBeforeTrappedSpaceRecovery(
      for geometry: TrappedSpaceGeometry,
      allowRecordingObservation: Bool
    ) throws
    func clearTrappedObservation() throws
    func recordInterruptedTightNotch(_ checkpoint: InterruptedTightNotchCheckpoint) throws
    func clearInterruptedTightNotch() throws
    func interruptedTightNotchState(
      macOS: RemovalPartition,
      target: UInt64,
      in snapshot: RemovalSnapshot
    ) -> InterruptedTightNotchMatchState
  }

  extension RemovalHostSafetyProbing {
    func hasActiveAPFSPreparationProcess() -> Bool {
      hasActiveResizeProcess()
    }

    func requireRebootBeforeTrappedSpaceRecovery(for geometry: TrappedSpaceGeometry) throws {
      try requireRebootBeforeTrappedSpaceRecovery(for: geometry, allowRecordingObservation: true)
    }

    func clearTrappedObservation() throws {}

    func recordInterruptedTightNotch(_ checkpoint: InterruptedTightNotchCheckpoint) throws {}

    func clearInterruptedTightNotch() throws {}

    func interruptedTightNotchState(
      macOS: RemovalPartition,
      target: UInt64,
      in snapshot: RemovalSnapshot
    ) -> InterruptedTightNotchMatchState {
      .absent
    }
  }

  struct SystemRemovalHostSafetyProbe: RemovalHostSafetyProbing {
    let workingDirectory: URL?
    let activeResizeDetector: ActiveAPFSResizeDetector
    let readBootSessionUUID: @Sendable () throws -> String
    let readBootTime: @Sendable () throws -> Date
    let readNow: @Sendable () -> Date
    let readMarker: @Sendable (URL) -> InstallBootSessionMarker.MarkerReadResult
    let readNewestJournalMtime: @Sendable (URL) -> InstallBootSessionMarker.JournalMtimeResult
    let readObservation: @Sendable (URL) -> InstallBootSessionMarker.ObservationReadResult
    let writeObservation: @Sendable (TrappedSpaceObservation, URL) throws -> Void
    let clearObservation: @Sendable (URL) throws -> Void

    init(
      workingDirectory: URL? = nil,
      activeResizeDetector: ActiveAPFSResizeDetector = ActiveAPFSResizeDetector(),
      readBootSessionUUID: @escaping @Sendable () throws -> String =
        InstallBootSessionMarker.currentBootSessionUUID,
      readBootTime: @escaping @Sendable () throws -> Date =
        InstallBootSessionMarker.currentBootTime,
      readNow: @escaping @Sendable () -> Date = Date.init,
      readMarker: @escaping @Sendable (URL) -> InstallBootSessionMarker.MarkerReadResult =
        InstallBootSessionMarker.read(in:),
      readNewestJournalMtime:
        @escaping @Sendable (URL) -> InstallBootSessionMarker.JournalMtimeResult =
        InstallBootSessionMarker.newestExecutionJournalMtime(in:),
      readObservation:
        @escaping @Sendable (URL) -> InstallBootSessionMarker.ObservationReadResult =
        InstallBootSessionMarker.readTrappedObservation(in:),
      writeObservation: @escaping @Sendable (TrappedSpaceObservation, URL) throws -> Void = {
        observation, directory in
        try InstallBootSessionMarker.writeTrappedObservation(observation, in: directory)
      },
      clearObservation: @escaping @Sendable (URL) throws -> Void = { directory in
        try InstallBootSessionMarker.clearTrappedObservation(in: directory)
      }
    ) {
      self.workingDirectory = workingDirectory
      self.activeResizeDetector = activeResizeDetector
      self.readBootSessionUUID = readBootSessionUUID
      self.readBootTime = readBootTime
      self.readNow = readNow
      self.readMarker = readMarker
      self.readNewestJournalMtime = readNewestJournalMtime
      self.readObservation = readObservation
      self.writeObservation = writeObservation
      self.clearObservation = clearObservation
    }

    func hasActiveResizeProcess() -> Bool {
      activeResizeDetector.hasActiveResizeProcess()
    }

    func hasActiveAPFSPreparationProcess() -> Bool {
      activeResizeDetector.hasActiveAPFSPreparationProcess()
    }

    func clearTrappedObservation() throws {
      guard let workingDirectory else { return }
      try clearObservation(workingDirectory)
    }

    func recordInterruptedTightNotch(_ checkpoint: InterruptedTightNotchCheckpoint) throws {
      guard let workingDirectory else { return }
      try InstallBootSessionMarker.writeInterruptedTightNotch(checkpoint, in: workingDirectory)
    }

    func clearInterruptedTightNotch() throws {
      guard let workingDirectory else { return }
      try InstallBootSessionMarker.clearInterruptedTightNotch(in: workingDirectory)
    }

    func interruptedTightNotchState(
      macOS: RemovalPartition,
      target: UInt64,
      in snapshot: RemovalSnapshot
    ) -> InterruptedTightNotchMatchState {
      guard let workingDirectory else { return .absent }
      switch InstallBootSessionMarker.readInterruptedTightNotch(in: workingDirectory) {
      case .absent:
        return .absent
      case .unreadable:
        return .unreadable
      case .present(let checkpoint):
        guard checkpoint.storeUUID.uppercased() == snapshot.macOSStoreUUID.uppercased(),
          checkpoint.containerUUID.uppercased() == snapshot.macOSContainerUUID.uppercased(),
          checkpoint.partitionOffset == macOS.offset,
          let ceiling = snapshot.macOSContainerCeiling,
          ceiling == macOS.size,
          checkpoint.matchesLivePartitionSize(macOS.size),
          checkpoint.targetMacOSBytes == target,
          target > macOS.size,
          target - macOS.size >= RemovalLayout.minimumVerifiedNotchGap,
          target - macOS.size < RemovalLayout.minimumFreeSpace
        else {
          return .mismatch
        }
        return .matches(checkpoint)
      }
    }

    func requireRebootBeforeTrappedSpaceRecovery(
      for geometry: TrappedSpaceGeometry,
      allowRecordingObservation: Bool
    ) throws {
      guard !geometry.disk.isEmpty,
        !geometry.partitionIdentifier.isEmpty,
        let normalizedStoreUUID = InstallBootSessionMarker.normalizeUUID(geometry.storeUUID),
        let normalizedContainerUUID = InstallBootSessionMarker.normalizeUUID(
          geometry.containerUUID
        ),
        geometry.partitionBytes > 0,
        geometry.containerCeilingBytes > 0,
        geometry.containerCeilingBytes < geometry.partitionBytes
      else {
        throw RemovalFailure(message: RemovalText.rebootStateUnverifiable)
      }
      let canonicalGeometry = TrappedSpaceGeometry(
        disk: geometry.disk,
        partitionIdentifier: geometry.partitionIdentifier,
        partitionOffset: geometry.partitionOffset,
        storeUUID: normalizedStoreUUID,
        containerUUID: normalizedContainerUUID,
        partitionBytes: geometry.partitionBytes,
        containerCeilingBytes: geometry.containerCeilingBytes
      )

      let currentUUID: String
      do {
        guard let normalized = InstallBootSessionMarker.normalizeUUID(try readBootSessionUUID())
        else {
          throw RemovalFailure(message: RemovalText.rebootStateUnverifiable)
        }
        currentUUID = normalized
      } catch let failure as RemovalFailure {
        throw failure
      } catch {
        throw RemovalFailure(message: RemovalText.rebootStateUnverifiable)
      }

      let bootTime: Date
      do {
        bootTime = try readBootTime()
      } catch {
        throw RemovalFailure(message: RemovalText.rebootStateUnverifiable)
      }

      let now = readNow()
      guard now >= bootTime else {
        throw RemovalFailure(message: RemovalText.rebootStateUnverifiable)
      }

      guard let workingDirectory else {
        throw RemovalFailure(message: RemovalText.rebootStateUnverifiable)
      }

      func recordCurrentBootObservationAndRefuse() throws -> Never {
        guard allowRecordingObservation else {
          throw RemovalFailure(message: RemovalText.restartObservationExpiredReopenReview)
        }
        let observation = TrappedSpaceObservation(
          bootSessionUUID: currentUUID,
          storeUUID: canonicalGeometry.storeUUID,
          containerUUID: canonicalGeometry.containerUUID,
          partitionOffset: canonicalGeometry.partitionOffset,
          partitionBytes: canonicalGeometry.partitionBytes,
          containerCeilingBytes: canonicalGeometry.containerCeilingBytes,
          observedAtUnixSeconds: now.timeIntervalSince1970
        )
        do {
          try writeObservation(observation, workingDirectory)
        } catch {
          throw RemovalFailure(message: RemovalText.rebootStateUnverifiable)
        }
        throw RemovalFailure(message: RemovalText.restartRequiredBeforeTrappedSpaceRecovery)
      }

      // Veto 1: any install run on this boot refuses trapped-space recovery,
      // and (during review) records the current trapped geometry on this boot
      // so one clean restart authorizes recovery on the next boot.
      switch readMarker(workingDirectory) {
      case .present(let rawMarkerUUID):
        guard let markerUUID = InstallBootSessionMarker.normalizeUUID(rawMarkerUUID) else {
          throw RemovalFailure(message: RemovalText.rebootStateUnverifiable)
        }
        if markerUUID == currentUUID {
          try recordCurrentBootObservationAndRefuse()
        }
      case .unreadable:
        throw RemovalFailure(message: RemovalText.rebootStateUnverifiable)
      case .absent:
        break
      }

      // Veto 2: any file modified in execution-journals/ on or after bootTime
      // refuses trapped-space recovery (even if the boot marker is absent/stale).
      switch readNewestJournalMtime(workingDirectory) {
      case .absent, .empty:
        break
      case .unreadable:
        throw RemovalFailure(message: RemovalText.rebootStateUnverifiable)
      case .newest(let modified):
        guard bootTime > modified else {
          try recordCurrentBootObservationAndRefuse()
        }
      }

      // Require a prior-boot observation of this exact trapped geometry written
      // strictly before `bootTime`, within the bounded 24-hour window, with
      // file mtime < bootTime. Corrupted or tampered observation files fail closed.
      switch readObservation(workingDirectory) {
      case .unreadable:
        throw RemovalFailure(message: RemovalText.rebootStateUnverifiable)
      case .present(let observation, let modifiedAt):
        let age = now.timeIntervalSince(observation.observedAt)
        if observation.matches(canonicalGeometry),
          observation.bootSessionUUID != currentUUID,
          modifiedAt < bootTime,
          observation.observedAt < bootTime,
          age >= 0,
          age <= InstallBootSessionMarker.maxObservationAgeSeconds
        {
          return
        }
      case .absent:
        break
      }

      // Refresh the current-boot observation on every review refusal (including
      // revisiting an expired same-boot record) so the timestamp stays fresh
      // for the subsequent restart.
      try recordCurrentBootObservationAndRefuse()
    }
  }

  /// Deterministic test double for `RemovalHostSafetyProbing`.
  struct StubRemovalHostSafetyProbe: RemovalHostSafetyProbing {
    var activeResize: Bool
    var rebootFailure: RemovalFailure?

    init(activeResize: Bool = false, rebootFailure: RemovalFailure? = nil) {
      self.activeResize = activeResize
      self.rebootFailure = rebootFailure
    }

    func hasActiveResizeProcess() -> Bool { activeResize }

    func requireRebootBeforeTrappedSpaceRecovery(
      for geometry: TrappedSpaceGeometry,
      allowRecordingObservation: Bool
    ) throws {
      _ = (geometry, allowRecordingObservation)
      if let rebootFailure { throw rebootFailure }
    }
  }
#endif
