#if os(macOS)
  import Foundation
  import Darwin
  import RecoveryAccountCore

  public enum EngineHandoffOperation: String, Equatable, Sendable {
    case install
    case retryRecoveryAuthorization = "retry-recovery-authorization"
  }

  public protocol ImportedEngineHandoffExecuting: Sendable {
    func execute(
      _ package: ImportedEngineHandoffPackage,
      authorization: MachineOwnerAuthorization,
      operation: EngineHandoffOperation
    ) async throws -> Data
  }

  public enum ClosedEngineHelperError: Error, Equatable, Sendable {
    case busy
    case invalidOperation
    case invalidMachineOwnerCredentials
    case invalidClientRequirement
    case unsupportedDevice(String)
    case transcriptDeviceMismatch
    case transcriptIncomplete
    case transcriptPlanMismatch
    case installConfPlanIncomplete
    case installConfTargetMismatch
    case installConfReplay
    /// A removal completed and the helper, one the app installed itself, is
    /// uninstalling itself; it takes no more work. The app sets up a fresh
    /// helper for the next action.
    /// Last, so the bridged error codes of the earlier cases never change.
    case retiring
    /// An app from another build is replacing this helper; it takes no new
    /// work meanwhile, so replacing it can never cut a job short.
    case beingReplaced
    /// An earlier removal's record stops before it completed; nothing is
    /// installed until the record and the disk layout are checked.
    case earlierRemovalUnfinished
    /// An earlier removal completed, but the journals of the installation it
    /// removed couldn't be set aside. Left in place, a reinstall at the same
    /// size would find them complete and skip installing, so nothing is
    /// installed until setting them aside works; each request tries again.
    case earlierInstallRecordUncleared
    /// The helper could not read or durably record the current boot session
    /// UUID before starting a privileged installation.
    case bootSessionUnavailable
  }

  /// Whether the helper is idle, working on a job, or held for replacement by
  /// one app. One lock decides it, so "may it be replaced?" and "may this job
  /// start?" never both say yes, and only one app at a time holds it.
  final class HelperWorkState: @unchecked Sendable {
    private enum Phase {
      case idle
      case working
      case replacing(token: String, since: ContinuousClock.Instant)
    }

    private let lock = NSLock()
    private var phase = Phase.idle
    /// A hold that is neither renewed nor released (a crashed app) stops
    /// blocking work after this long. The holder renews it immediately before
    /// it replaces the helper, so a lapse never lets it replace a working one.
    private let replacementLapse: TimeInterval
    /// Optional durable state directory for writing the root-owned active-job
    /// marker while a job is in flight (protecting in-process helper work from
    /// being mistaken for idle by an unreachable-helper fallback check).
    private let workingDirectory: URL?
    private let currentBootSessionUUID: @Sendable () -> String?
    private let currentPID: @Sendable () -> Int32
    private let currentProcessStartTime:
      @Sendable (pid_t) -> HelperActiveJobMarker.ProcessStartTime?
    private let now: @Sendable () -> Date
    private let isOtherHelperProcessAlive: @Sendable (HelperActiveJobMarker) -> Bool?
    private var activeJobLockFD: Int32?
    private var activeJobMarker: HelperActiveJobMarker?
    private var replacementLockFD: Int32?
    private var replacementExpiryGeneration: UInt64 = 0
    private var replacementExpiryTask: Task<Void, Never>?

    init(
      replacementLapse: TimeInterval = 120,
      workingDirectory: URL? = nil,
      currentBootSessionUUID: @escaping @Sendable () -> String? = {
        try? InstallBootSessionMarker.currentBootSessionUUID()
      },
      currentPID: @escaping @Sendable () -> Int32 = { getpid() },
      currentProcessStartTime:
        @escaping @Sendable (pid_t) -> HelperActiveJobMarker.ProcessStartTime? = {
          HelperActiveJobMarker.processStartTime(for: $0)
        },
      now: @escaping @Sendable () -> Date = { Date() },
      isOtherHelperProcessAlive: @escaping @Sendable (HelperActiveJobMarker) -> Bool? = {
        HelperActiveJobMarker.isHelperProcessAlive($0, liveHelperPID: nil, expectedOwner: geteuid())
      }
    ) {
      self.replacementLapse = replacementLapse
      self.workingDirectory = workingDirectory
      self.currentBootSessionUUID = currentBootSessionUUID
      self.currentPID = currentPID
      self.currentProcessStartTime = currentProcessStartTime
      self.now = now
      self.isOtherHelperProcessAlive = isOtherHelperProcessAlive
    }

    deinit {
      replacementExpiryTask?.cancel()
      if let fd = activeJobLockFD {
        HelperActiveJobMarker.releaseJobLock(fd)
      }
      if let fd = replacementLockFD {
        HelperActiveJobMarker.releaseJobLock(fd)
      }
    }

    /// Measured on a monotonic clock, so a change to the system time never
    /// shortens or stretches a hold.
    private func lapsed(_ since: ContinuousClock.Instant) -> Bool {
      ContinuousClock.now - since > .seconds(replacementLapse)
    }

    var isWorking: Bool {
      lock.withLock {
        if case .working = phase { return true }
        return false
      }
    }

    func beginJob() throws {
      try lock.withLock {
        var transferredLockFD: Int32?
        switch phase {
        case .idle:
          break
        case .working:
          throw ClosedEngineHelperError.busy
        case .replacing(_, let since):
          guard lapsed(since) else { throw ClosedEngineHelperError.beingReplaced }
          replacementExpiryTask?.cancel()
          replacementExpiryTask = nil
          replacementExpiryGeneration &+= 1
          transferredLockFD = replacementLockFD
          replacementLockFD = nil
          phase = .idle
        }
        if let workingDirectory {
          guard
            let bootSessionUUID = currentBootSessionUUID().flatMap(
              InstallBootSessionMarker.normalizeUUID)
          else {
            if let fd = transferredLockFD {
              HelperActiveJobMarker.releaseJobLock(fd)
            }
            throw ClosedEngineHelperError.bootSessionUnavailable
          }
          let lockFD: Int32
          if let reused = transferredLockFD {
            lockFD = reused
          } else {
            do {
              lockFD = try HelperActiveJobMarker.acquireJobLock(
                in: workingDirectory,
                expectedOwner: geteuid()
              )
            } catch HelperActiveJobMarker.LockError.heldByAnotherProcess {
              throw ClosedEngineHelperError.busy
            } catch {
              throw ClosedEngineHelperError.bootSessionUnavailable
            }
          }

          var committed = false
          defer {
            if !committed {
              HelperActiveJobMarker.releaseJobLock(lockFD)
            }
          }

          let myPID = currentPID()
          // While holding the cross-process flock, refuse to overwrite an
          // active durable marker owned by another still-live helper process in
          // the same boot session (or an unreadable/corrupted marker path).
          switch HelperActiveJobMarker.read(
            in: workingDirectory,
            expectedOwner: geteuid()
          ) {
          case .absent:
            break
          case .unreadable:
            throw ClosedEngineHelperError.bootSessionUnavailable
          case .present(let existing):
            if existing.bootSessionUUID == bootSessionUUID,
              existing.pid != myPID,
              isOtherHelperProcessAlive(existing) != false
            {
              throw ClosedEngineHelperError.busy
            }
          }
          let marker = HelperActiveJobMarker(
            pid: myPID,
            bootSessionUUID: bootSessionUUID,
            startedAtUnixSeconds: now().timeIntervalSince1970,
            processStartTime: currentProcessStartTime(myPID)
          )
          do {
            try HelperActiveJobMarker.write(marker, in: workingDirectory)
          } catch {
            throw ClosedEngineHelperError.bootSessionUnavailable
          }
          committed = true
          activeJobLockFD = lockFD
          activeJobMarker = marker
        } else if let fd = transferredLockFD {
          HelperActiveJobMarker.releaseJobLock(fd)
        }
        phase = .working
      }
    }

    func endJob() {
      lock.withLock {
        if case .working = phase {
          if let workingDirectory, let marker = activeJobMarker {
            HelperActiveJobMarker.clearIfMatching(
              marker,
              in: workingDirectory,
              expectedOwner: geteuid()
            )
          }
          if let lockFD = activeJobLockFD {
            HelperActiveJobMarker.releaseJobLock(lockFD)
          }
          activeJobLockFD = nil
          activeJobMarker = nil
          phase = .idle
        }
      }
    }

    /// True when no job runs (neither in-process nor in another live helper
    /// holding the cross-process lock or active-job marker) and no other app
    /// holds the replacement. Holds the cross-process directory `flock` (without
    /// writing `active-job.json`, so `observeWork()` stays `.idle`) across the
    /// lifetime of the reservation so no competing helper process can start a
    /// job during replacement. The same token renews its hold; unrenewed holds
    /// automatically release their lock once `replacementLapse` elapses.
    func beginReplacement(token: String) -> Bool {
      lock.withLock {
        switch phase {
        case .working:
          return false
        case .replacing(let holder, let since) where holder != token && !lapsed(since):
          return false
        case .idle:
          if let workingDirectory {
            guard
              let lockFD = try? HelperActiveJobMarker.acquireJobLock(
                in: workingDirectory,
                expectedOwner: geteuid()
              )
            else {
              return false
            }
            if hasExternalActiveMarkerLocked(in: workingDirectory) {
              HelperActiveJobMarker.releaseJobLock(lockFD)
              return false
            }
            replacementLockFD = lockFD
          }
        case .replacing:
          if let workingDirectory {
            if replacementLockFD == nil {
              guard
                let lockFD = try? HelperActiveJobMarker.acquireJobLock(
                  in: workingDirectory,
                  expectedOwner: geteuid()
                )
              else {
                phase = .idle
                return false
              }
              replacementLockFD = lockFD
            }
            if hasExternalActiveMarkerLocked(in: workingDirectory) {
              releaseReplacementLockLocked()
              phase = .idle
              return false
            }
          }
        }
        let started = ContinuousClock.now
        phase = .replacing(token: token, since: started)
        scheduleReplacementExpiryLocked(since: started)
        return true
      }
    }

    private func hasExternalActiveMarkerLocked(in workingDirectory: URL) -> Bool {
      let owner = geteuid()
      switch HelperActiveJobMarker.read(in: workingDirectory, expectedOwner: owner) {
      case .absent:
        return false
      case .unreadable:
        return true
      case .present(let existing):
        guard
          let currentBoot = currentBootSessionUUID().flatMap(
            InstallBootSessionMarker.normalizeUUID)
        else {
          return true
        }
        guard existing.bootSessionUUID == currentBoot else {
          return false
        }
        let myPID = currentPID()
        if existing.pid == myPID {
          // A marker carrying a different process start time for our own PID
          // belonged to a crashed earlier incarnation whose PID was reused.
          if let markerStart = existing.processStartTime,
            let myStart = currentProcessStartTime(myPID),
            markerStart != myStart
          {
            return false
          }
          return true
        }
        return isOtherHelperProcessAlive(existing) != false
      }
    }

    private func scheduleReplacementExpiryLocked(since: ContinuousClock.Instant) {
      replacementExpiryTask?.cancel()
      replacementExpiryTask = nil
      guard replacementLockFD != nil else { return }
      replacementExpiryGeneration &+= 1
      let generation = replacementExpiryGeneration
      let lapse = replacementLapse
      replacementExpiryTask = Task.detached { [weak self] in
        let deadline = since + .seconds(lapse) + .milliseconds(5)
        try? await Task.sleep(until: deadline, clock: .continuous)
        guard !Task.isCancelled else { return }
        self?.expireReplacementLockIfLapsed(generation: generation)
      }
    }

    private func expireReplacementLockIfLapsed(generation: UInt64) {
      lock.withLock {
        guard replacementExpiryGeneration == generation,
          case .replacing(_, let since) = phase,
          lapsed(since)
        else {
          return
        }
        releaseReplacementLockLocked()
        phase = .idle
      }
    }

    private func releaseReplacementLockLocked() {
      replacementExpiryTask?.cancel()
      replacementExpiryTask = nil
      replacementExpiryGeneration &+= 1
      if let fd = replacementLockFD {
        HelperActiveJobMarker.releaseJobLock(fd)
        replacementLockFD = nil
      }
    }

    /// Releases the hold, only for the app that holds it.
    func cancelReplacement(token: String) {
      lock.withLock {
        if case .replacing(let holder, _) = phase, holder == token {
          releaseReplacementLockLocked()
          phase = .idle
        }
      }
    }
  }

  /// A flag set once and read from any thread.
  final class HelperRetirementFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
  }

  public actor ClosedEngineHelperServer {
    private let workingDirectory: URL
    private let credentialValidator: any MachineOwnerCredentialValidating
    private let executor: any ImportedEngineHandoffExecuting
    private let importer: EngineHandoffPackageImporter
    private let catalogAuthenticator: HelperCatalogAuthenticator?
    private let requireCatalogAuthentication: Bool
    private let removalDisks: any RemovalDiskOperating
    private let removalAdminValidator: @Sendable (MachineOwnerAuthorization) throws -> Void
    private let espDisks: any InstallConfESPDiskOperating
    private let selfUninstaller: any HelperSelfUninstalling
    /// Holds `kIOPMAssertionTypeNoIdleSleep` during privileged disk work so
    /// idle sleep cannot interrupt long APFS shrinks or removals. Tradeoff: if
    /// an operation stalls on battery, the Mac stays awake until the user
    /// intervenes.
    private let keepAwakeFactory: @Sendable (String) -> any InstallerKeepAwakeHolding
    private let currentBootSessionUUID: @Sendable () -> String?
    static let installKeepAwakeReason = "Omarchy installer modifying disk"
    static let removalKeepAwakeReason = "Omarchy installer removing installation"
    /// Jobs and replacement share this state; see `HelperWorkState`.
    nonisolated let work: HelperWorkState
    /// Coordinates advisory typed + raw journal streaming across active runs
    /// and reconnected clients. Kept outside the actor so `attachProgress`
    /// answers immediately even during long synchronous work.
    nonisolated let progressHub = TypedHelperProgressHub()
    /// Set once a removal completes and the helper is uninstalling itself. Kept
    /// outside the actor so ping and the version check can read it at once,
    /// even while the actor is busy verifying a payload for a long job.
    private nonisolated let retirement = HelperRetirementFlag()
    public nonisolated var isRetiring: Bool { retirement.isSet }
    private var completedInstallPlan: CompletedEngineInstallPlan?
    private var installConfConsumed = false
    private var recoveryAccountTargets: [String: (CompletedRecoveryInstallation, Date)] = [:]
    private var removalPlan:
      (ticket: OmarchyRemovalTicket, plan: OmarchyRemovalPlan, expires: Date)?

    /// Shared production executor composition used by `OmarchyAppleInstallerHelper`
    /// and composition tests: routes live `free`/`resize` installs and Recovery
    /// authorization retries through pure-Swift `NativeStage1InstallExecutor`,
    /// keeping `PinnedAsahiEngineExecutor` only as fallback for `replace` and
    /// `repair-installed-system` candidates.
    public static func productionExecutor(
      environment: [String: String] = ProcessInfo.processInfo.environment,
      dependencies: NativeStage1ExecutorDependencies? = nil
    ) -> NativeStage1InstallExecutor {
      makeProductionExecutor(environment: environment, dependencies: dependencies)
    }

    static func makeProductionExecutor(
      environment: [String: String] = ProcessInfo.processInfo.environment,
      dependencies: NativeStage1ExecutorDependencies? = nil,
      fallbackEffectiveUserID: @escaping @Sendable () -> uid_t = { geteuid() },
      fallbackRestoreImageRequirement: String? = nil,
      fallbackVerifyRestoreImage: (@Sendable (URL, String) throws -> Void)? = nil,
      onFallbackExecutionAttempt: (@Sendable () -> Void)? = nil,
      onFallbackArchiveExtractionAttempt: (@Sendable (URL) -> Void)? = nil,
      onFallbackPythonProcessLaunchAttempt: (@Sendable (URL) -> Void)? = nil
    ) -> NativeStage1InstallExecutor {
      let requirement =
        fallbackRestoreImageRequirement
        ?? RestoreImageHelper.requirement(environment: environment)
      let fallback = PinnedAsahiEngineExecutor(
        effectiveUserID: fallbackEffectiveUserID,
        restoreImageRequirement: requirement,
        verifyRestoreImage: fallbackVerifyRestoreImage
          ?? { try RestoreImageHelper.verify($0, requirement: $1) },
        onExecutionAttempt: onFallbackExecutionAttempt,
        onArchiveExtractionAttempt: onFallbackArchiveExtractionAttempt,
        onPythonProcessLaunchAttempt: onFallbackPythonProcessLaunchAttempt
      )
      return NativeStage1InstallExecutor(
        fallbackExecutor: fallback,
        dependencies: dependencies
          ?? NativeStage1ExecutorDependencies(
            fullReadback: environment["OMARCHY_FULL_READBACK"] == "1"
          )
      )
    }

    public init(
      workingDirectory: URL,
      executor: any ImportedEngineHandoffExecuting,
      credentialValidator: any MachineOwnerCredentialValidating =
        OpenDirectoryMachineOwnerCredentialValidator(),
      selfUninstaller: any HelperSelfUninstalling = NoHelperSelfUninstall(),
      catalogAuthenticator: HelperCatalogAuthenticator? = nil,
      requireCatalogAuthentication: Bool? = nil
    ) {
      self.workingDirectory = workingDirectory
      self.executor = executor
      self.credentialValidator = credentialValidator
      self.catalogAuthenticator = catalogAuthenticator
      self.requireCatalogAuthentication =
        requireCatalogAuthentication
        ?? (executor is PinnedAsahiEngineExecutor || executor is NativeStage1InstallExecutor
          || geteuid() == 0)
      let bootSession: @Sendable () -> String? = {
        try? InstallBootSessionMarker.currentBootSessionUUID()
      }
      work = HelperWorkState(
        workingDirectory: workingDirectory,
        currentBootSessionUUID: bootSession
      )
      importer = EngineHandoffPackageImporter()
      var disks = MacRemovalDiskOperator()
      disks.installJournals = workingDirectory.appendingPathComponent(
        "execution-journals", isDirectory: true)
      removalDisks = disks
      removalAdminValidator = requireRemovalAdministrator
      espDisks = DiskutilInstallConfESPOperator()
      self.selfUninstaller = selfUninstaller
      keepAwakeFactory = {
        CompositeInstallerKeepAwake([
          IOPMInstallerKeepAwake(reason: $0),
          StorageKitIdleExitGuard(),
        ])
      }
      currentBootSessionUUID = bootSession
    }

    init(
      workingDirectory: URL, executor: any ImportedEngineHandoffExecuting,
      credentialValidator: any MachineOwnerCredentialValidating,
      removalDisks: any RemovalDiskOperating,
      removalAdminValidator: @escaping @Sendable (MachineOwnerAuthorization) throws -> Void,
      espDisks: any InstallConfESPDiskOperating = DiskutilInstallConfESPOperator(),
      selfUninstaller: any HelperSelfUninstalling = NoHelperSelfUninstall(),
      work: HelperWorkState? = nil,
      keepAwakeFactory: @escaping @Sendable (String) -> any InstallerKeepAwakeHolding = {
        IOPMInstallerKeepAwake(reason: $0)
      },
      currentBootSessionUUID: @escaping @Sendable () -> String? = {
        try? InstallBootSessionMarker.currentBootSessionUUID()
      },
      catalogAuthenticator: HelperCatalogAuthenticator? = nil,
      requireCatalogAuthentication: Bool? = nil,
      importer: EngineHandoffPackageImporter = EngineHandoffPackageImporter()
    ) {
      self.workingDirectory = workingDirectory
      self.executor = executor
      self.credentialValidator = credentialValidator
      self.catalogAuthenticator = catalogAuthenticator
      self.requireCatalogAuthentication =
        requireCatalogAuthentication
        ?? (executor is PinnedAsahiEngineExecutor || executor is NativeStage1InstallExecutor
          || geteuid() == 0)
      self.work =
        work
        ?? HelperWorkState(
          workingDirectory: workingDirectory,
          currentBootSessionUUID: currentBootSessionUUID
        )
      self.importer = importer
      self.removalDisks = removalDisks
      self.removalAdminValidator = removalAdminValidator
      self.espDisks = espDisks
      self.selfUninstaller = selfUninstaller
      self.keepAwakeFactory = keepAwakeFactory
      self.currentBootSessionUUID = currentBootSessionUUID
    }

    /// - Parameter clientBundle: the bundle of the installer asking, whose own
    ///   Recovery template a handoff installs on the stub.
    public func recoveryAccount(
      action: String, ticket: String, username: String, password: Data,
      clientBundle: URL? = nil
    ) async throws -> RecoveryAccountReply {
      guard !isRetiring else { throw ClosedEngineHelperError.retiring }
      guard ["inspect", "handoff"].contains(action) else {
        throw ClosedEngineHelperError.invalidOperation
      }
      try work.beginJob()
      defer { work.endJob() }
      let directory = workingDirectory
      if action == "inspect" {
        guard
          let completed = try await Task.detached(operation: {
            try RecoveryAccountHandoff.discover(in: directory)
          }).value
        else { return RecoveryAccountReply() }
        let id = UUID().uuidString
        recoveryAccountTargets = recoveryAccountTargets.filter { $0.value.1 > Date() }
        recoveryAccountTargets[id] = (completed, Date().addingTimeInterval(1800))
        let record = try await Task.detached {
          try RecoveryAccountInstaller.inspect(completed.target)
        }.value
        return RecoveryAccountReply(
          ticket: id, target: completed.target, record: record,
          accountDeferred: completed.accountDeferred)
      }
      guard let (approved, expiry) = recoveryAccountTargets[ticket], expiry > Date(),
        let observed = try await Task.detached(operation: {
          try RecoveryAccountHandoff.discover(in: directory, binding: approved.binding)
        }).value,
        observed.isSameInstallation(as: approved)
      else {
        throw AccountSetupFailure(
          "The account target changed or expired. Reopen this installer to inspect it again.")
      }
      let record: RecoveryAccountRecord? = try await Task.detached {
        try RecoveryAccountHandoff.requireStartupSelection(for: observed.target)
        try RecoveryAccountHandoff.updateRecoveryApp(
          for: observed.target, clientBundle: clientBundle)
        return try RecoveryAccountInstaller.inspect(observed.target)

      }.value
      recoveryAccountTargets[ticket] = (observed, Date().addingTimeInterval(1800))
      return RecoveryAccountReply(
        ticket: ticket, target: observed.target, record: record,
        accountDeferred: observed.accountDeferred)
    }

    public func removal(
      ticketID: UUID?, confirmation: String, authorization: MachineOwnerAuthorization?
    ) async throws -> OmarchyRemovalReply {
      guard !isRetiring else { throw ClosedEngineHelperError.retiring }
      try work.beginJob()
      defer { work.endJob() }
      do {
        _ = try UncommittedAPFSJournalReconciler.finalizePendingRetirementIfPresent(
          in: workingDirectory)
      } catch {
        throw RemovalFailure(
          message:
            "An interrupted installation journal retirement couldn’t be verified before removal. Check the saved installation record before changing any disks."
        )
      }
      do {
        try settleEarlierRemovals(in: workingDirectory)
      } catch EarlierRemovalProblem.installRecordUncleared {
        throw RemovalFailure(
          message:
            "After an earlier removal, the installer couldn’t set aside its record of the installation it removed. Try again; if this keeps happening, check the saved removal record before changing any disks."
        )
      } catch {
        throw RemovalFailure(
          message:
            "An earlier removal didn’t finish. Check the saved removal record and disk layout before changing any disks."
        )
      }
      let disks = removalDisks
      let validateAdministrator = removalAdminValidator
      if ticketID == nil {
        removalPlan = nil
        let plan = try await Task.detached {
          try OmarchyRemovalPlan(disks: disks)
        }.value
        let ticket = plan.ticket(id: UUID())
        removalPlan = (ticket, plan, Date().addingTimeInterval(300))
        return OmarchyRemovalReply(ticket: ticket, message: plan.summary)
      }
      guard let authorization, let approved = removalPlan,
        approved.ticket.id == ticketID, approved.expires > Date(),
        confirmation == approved.ticket.confirmation
      else {
        throw RemovalFailure(
          message:
            "The confirmation is incorrect or has expired. Close this window and review removal again. Nothing was changed."
        )
      }
      // One use only, including failures. A fresh review must obtain a new plan.
      removalPlan = nil
      let makeKeepAwake = keepAwakeFactory
      let validator = credentialValidator
      let workingDirectory = self.workingDirectory
      let journalURL = workingDirectory.appendingPathComponent(
        "removal-\(approved.ticket.id.uuidString).json")
      let removalOutcome = await Task.detached {
        () -> (reply: OmarchyRemovalReply, settled: Bool) in
        var phase = "checking"
        do {
          do { try validator.validate(authorization) } catch {
            throw RemovalFailure(message: "The macOS account or password was not accepted.")
          }
          try validateAdministrator(authorization)
          // Acquire after credential checks and release before retirement can
          // arm its exit countdown, so bad credentials never touch host guards
          // and cleanup finishes before helper self-uninstall begins.
          let keepAwake = makeKeepAwake(Self.removalKeepAwakeReason)
          keepAwake.acquire()
          defer { keepAwake.release() }
          let executor = OmarchyRemovalExecutor(disks: disks)
          try executor.execute(approved.plan, authorization: authorization) { next in
            // The private journal is durable before each mutation, without
            // credentials. Its install journals are set aside only after
            // "complete", and the record says so only once that is durable.
            let journal = RemovalJournal(
              plan: approved.plan, phase: next, executionJournalsRetired: false)
            try writeRemovalRecord(
              JSONEncoder().encode(journal), to: journalURL, in: workingDirectory)
            phase = next
          }
          let name = approved.plan.installation?.name
          var message =
            name.map {
              "“\($0)” and its data have been removed. The freed space is now part of macOS."
            }
            ?? (approved.plan.isTrappedSpaceRecovery
              ? "The trapped space has been returned to macOS."
              : "The free space is now part of macOS.")
          var settled = false
          do {
            try settleCompletedRemoval(journalURL, in: workingDirectory)
            settled = true
          } catch {
            // The removal itself is done. Installing stays blocked until the
            // journals are set aside: every later request tries again.
            message +=
              " The installer couldn’t yet set aside its record of the earlier installation. It tries again before the next installation and won’t install until that works."
          }
          return (OmarchyRemovalReply(completed: true, message: message), settled)
        } catch {
          if (error as? RemovalFailure)?.nothingDeleted == true,
            (try? FileManager.default.removeItem(at: journalURL)) != nil
          {
            // Once the file is gone the reply says so. A failed fsync can at
            // worst bring the record back, which only blocks until reviewed.
            phase = "checking"
            try? synchronizeDirectory(workingDirectory)
          }
          let detail = (error as? RemovalFailure)?.message ?? "macOS could not complete removal."
          let message: String
          if phase == "checking" {
            message =
              (error as? RemovalFailure)?.complete == true
              ? detail : "\(detail) No disk changes were made."
          } else if approved.plan.isTrappedSpaceRecovery {
            message =
              "Trapped-space recovery stopped partway. \(detail) Don’t start again; the removal record was kept for recovery."
          } else if approved.plan.kind == .freeSpace {
            message =
              "macOS couldn’t confirm it took the free space. The space may still be unallocated. \(detail) Don’t start again; the removal record was kept for recovery."
          } else if phase == "returning-space-to-macos" || phase == "complete" {
            message =
              "“\(approved.plan.installation?.name ?? "Omarchy")” was removed, but the installer couldn’t confirm its space went back to macOS. The space may still be unallocated. \(detail) Don’t start removal again; the removal record was kept for recovery."
          } else {
            message =
              "Removal stopped, and some data in “\(approved.plan.installation?.name ?? "Omarchy")” may already be deleted. \(detail) Don’t start removal again; the removal record was kept for recovery."
          }
          return (OmarchyRemovalReply(requiresReview: phase != "checking", message: message), false)
        }
      }.value
      let reply = removalOutcome.reply
      if reply.completed, removalOutcome.settled, !approved.plan.isTrappedSpaceRecovery,
        selfUninstaller.uninstallsAfterRemoval
      {
        // Nothing of Omarchy is left and journal retirement is durable, so a
        // helper the app installed itself goes too; the app sets it up again at
        // the next install. When settlement failed, the helper stays in place
        // with its unsettled removal record intact so the next request retries
        // retirement before any new install can proceed.
        retirement.set()
        selfUninstaller.uninstallAfterRemoval()
      }
      return reply
    }

    /// What this helper's records say about a removal whose reply the app
    /// lost. Settles earlier removals first, as any new request would, so a
    /// completed removal whose install journals were not set aside yet gets
    /// another try now.
    public func removalFinalization(ticketID: UUID) -> RemovalFinalization {
      guard !isRetiring else { return .unknown }
      do { try work.beginJob() } catch { return .busy }
      defer { work.endJob() }
      let record = workingDirectory.appendingPathComponent(
        "removal-\(ticketID.uuidString).json")
      guard FileManager.default.fileExists(atPath: record.path) else { return .unknown }
      do {
        _ = try UncommittedAPFSJournalReconciler.finalizePendingRetirementIfPresent(
          in: workingDirectory)
      } catch {
        return .installRecordUncleared
      }
      do {
        try settleEarlierRemovals(in: workingDirectory)
      } catch EarlierRemovalProblem.installRecordUncleared {
        return .installRecordUncleared
      } catch {
        return .unfinished
      }
      return .finalized
    }

    /// Replays the durable root-owned journal for `bindingDigest` from offset 0
    /// and attaches the caller to live advisory updates if the run is active.
    /// Nonisolated so reconnecting clients are never blocked by long work.
    public nonisolated func attachProgress(
      bindingDigest: String,
      typedSink: (any TypedHelperProgressSink)? = nil,
      journalSink: (any EngineJournalProgressSink)? = nil,
      embedReplayInReply: Bool = false
    ) throws -> (reply: TypedHelperAttachReply, subscriberID: UUID?) {
      guard !isRetiring else { throw ClosedEngineHelperError.retiring }
      return try progressHub.attach(
        bindingDigest: bindingDigest,
        workingDirectory: workingDirectory,
        expectedOwner: geteuid(),
        typedSink: typedSink,
        journalSink: journalSink,
        embedReplayInReply: embedReplayInReply
      )
    }

    public nonisolated func detachProgressSubscriber(_ subscriberID: UUID) {
      progressHub.detachSubscriber(subscriberID)
    }

    /// `progress` is optional and advisory: when a connected app exports the
    /// journal callback, the helper tails the run's journal and forwards whole
    /// lines. Passing nil reproduces the previous behavior exactly.
    public func submit(
      packageDirectory: FileHandle,
      authorization: MachineOwnerAuthorization,
      operation: EngineHandoffOperation = .install,
      progress: (any EngineJournalProgressSink)? = nil,
      typedProgress: (any TypedHelperProgressSink)? = nil,
      catalogEnvelope: HelperCatalogEnvelope? = nil
    ) async throws -> Data {
      try await runSubmission(
        controlDirectory: packageDirectory,
        directArtifacts: nil,
        catalogEnvelope: catalogEnvelope,
        authorization: authorization,
        operation: operation,
        progress: progress,
        typedProgress: typedProgress,
        onSubscriberRegistered: nil
      )
    }

    /// Authenticated direct-FD submission: imports `engine`, `metadata`,
    /// `payload`, and optional `repairManifest` directly from app-supplied FDs
    /// via `HardenedPayloadImporter`, independently verifies the signed
    /// `HelperCatalogEnvelope` against the helper's compiled-in trust root,
    /// root-owned acceptance store, compiled hardware ceiling, and freshly
    /// observed live geometry, and emits advisory typed progress events backed
    /// by the durable root-owned execution journal.
    public func submitAuthenticated(
      controlDirectory: FileHandle,
      artifactDescriptors: DirectHandoffArtifactDescriptors,
      catalogEnvelope: HelperCatalogEnvelope,
      authorization: MachineOwnerAuthorization,
      operation: EngineHandoffOperation = .install,
      progress: (any EngineJournalProgressSink)? = nil,
      typedProgress: (any TypedHelperProgressSink)? = nil,
      onSubscriberRegistered: (@Sendable (UUID) -> Void)? = nil
    ) async throws -> Data {
      try await runSubmission(
        controlDirectory: controlDirectory,
        directArtifacts: artifactDescriptors,
        catalogEnvelope: catalogEnvelope,
        authorization: authorization,
        operation: operation,
        progress: progress,
        typedProgress: typedProgress,
        onSubscriberRegistered: onSubscriberRegistered
      )
    }

    private func runSubmission(
      controlDirectory: FileHandle,
      directArtifacts: DirectHandoffArtifactDescriptors?,
      catalogEnvelope: HelperCatalogEnvelope?,
      authorization: MachineOwnerAuthorization,
      operation: EngineHandoffOperation,
      progress: (any EngineJournalProgressSink)?,
      typedProgress: (any TypedHelperProgressSink)?,
      onSubscriberRegistered: (@Sendable (UUID) -> Void)?
    ) async throws -> Data {
      guard !isRetiring else { throw ClosedEngineHelperError.retiring }
      try work.beginJob()
      defer { work.endJob() }

      let (runID, submitterSubscriberID) = progressHub.beginRun(
        bindingDigest: nil,
        submitterTypedSink: typedProgress,
        submitterJournalSink: progress
      )
      if let submitterSubscriberID {
        onSubscriberRegistered?(submitterSubscriberID)
      }
      defer { progressHub.endRun(runID: runID, submitterSubscriberID: submitterSubscriberID) }

      var currentBindingDigest: String?
      do {
        do {
          try settleEarlierRemovals(in: workingDirectory)
        } catch EarlierRemovalProblem.installRecordUncleared {
          throw ClosedEngineHelperError.earlierInstallRecordUncleared
        } catch {
          throw ClosedEngineHelperError.earlierRemovalUnfinished
        }

        progressHub.emitHelperPhase("validating_credentials")
        do {
          try InstallerPerformance.measure("credential_validation") {
            try credentialValidator.validate(authorization)
          }
        } catch {
          throw ClosedEngineHelperError.invalidMachineOwnerCredentials
        }

        let effectiveAuthenticator: HelperCatalogAuthenticator?
        let precheckedControl: ParsedHandoffControlPackage?
        if let catalogEnvelope {
          let authenticator =
            try catalogAuthenticator
            ?? HelperCatalogAuthenticator.productionDefault(workingDirectory: workingDirectory)
          try authenticator.verifyEnvelopeSignature(catalogEnvelope)
          let control = try importer.parseControlPackage(
            from: controlDirectory,
            directArtifacts: directArtifacts
          )
          try authenticator.precheckSubmission(
            envelope: catalogEnvelope,
            request: control.parsedRequest,
            identity: control.parsedIdentity,
            declaredArtifacts: control.declaredArtifacts,
            operation: operation
          )
          effectiveAuthenticator = authenticator
          precheckedControl = control
        } else if requireCatalogAuthentication {
          throw HelperCatalogAuthError.missingCatalogEnvelope
        } else {
          effectiveAuthenticator = nil
          precheckedControl = nil
        }

        let keepAwake = keepAwakeFactory(Self.installKeepAwakeReason)
        keepAwake.acquire()
        defer { keepAwake.release() }

        progressHub.emitHelperPhase("importing_artifacts")
        let package = try InstallerPerformance.measure("helper_import") {
          if let precheckedControl {
            return try importer.prepare(
              precheckedControl: precheckedControl,
              controlDirectory: controlDirectory,
              artifactDescriptors: directArtifacts,
              in: workingDirectory
            )
          }
          if let directArtifacts {
            return try importer.prepare(
              controlDirectory: controlDirectory,
              artifactDescriptors: directArtifacts,
              in: workingDirectory
            )
          }
          return try importer.prepare(from: controlDirectory, in: workingDirectory)
        }
        defer {
          package.verifiedArtifactHandles?.closeAll()
          try? FileManager.default.removeItem(at: package.packageURL)
        }
        currentBindingDigest = package.bindingDigest
        progressHub.setActiveBindingDigest(package.bindingDigest)

        var resolvedHardwareProfile: ResolvedBoardHardwareProfile?
        if let catalogEnvelope, let effectiveAuthenticator {
          progressHub.emitHelperPhase(
            "authenticating_catalog", bindingDigest: package.bindingDigest)
          guard let parsedRequest = package.parsedRequest,
            let parsedIdentity = package.parsedIdentity,
            let verifiedArtifacts = package.verifiedArtifacts
          else {
            throw HelperCatalogAuthError.bindingDigestMismatch
          }
          let authenticated = try effectiveAuthenticator.authenticate(
            envelope: catalogEnvelope,
            request: parsedRequest,
            identity: parsedIdentity,
            verifiedArtifacts: verifiedArtifacts,
            operation: operation,
            metadataURL: package.metadataURL
          )
          guard authenticated.reconstructedBindingDigest == package.bindingDigest,
            authenticated.reconstructedPlanDigest == package.planDigest
          else {
            throw HelperCatalogAuthError.bindingDigestMismatch
          }
          resolvedHardwareProfile = authenticated.resolvedHardwareProfile
        }

        guard let bootSessionUUID = currentBootSessionUUID() else {
          throw ClosedEngineHelperError.bootSessionUnavailable
        }

        progressHub.emitHelperPhase("reconciling_journal", bindingDigest: package.bindingDigest)
        var reconciliationOutcome: UncommittedAPFSJournalReconciler.Outcome = .notApplicable
        if operation == .install {
          let directory = workingDirectory
          let disks = removalDisks
          do {
            reconciliationOutcome = try await Task.detached {
              try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
                package: package,
                workingDirectory: directory,
                disks: disks
              )
            }.value
          } catch {
            throw ClosedEngineHelperError.earlierInstallRecordUncleared
          }
        }

        var retiredCurrentJournal = false
        if reconciliationOutcome == .reconciled,
          let currentJournalURL = EngineJournalLocator.journalURL(
            workingDirectory: workingDirectory,
            bindingDigest: package.bindingDigest
          ),
          !FileManager.default.fileExists(atPath: currentJournalURL.path)
        {
          retiredCurrentJournal = true
          progressHub.noteJournalRetired(bindingDigest: package.bindingDigest)
        }

        // Preserve prior-boot recovery evidence (trapped-space observations,
        // tight-notch checkpoints, boot-session marker) when reconciliation
        // explicitly refused an uncommitted APFS journal.
        if reconciliationOutcome != .leftInPlace {
          do {
            try InstallBootSessionMarker.clearTrappedObservation(in: workingDirectory)
            try InstallBootSessionMarker.clearInterruptedTightNotch(in: workingDirectory)
            try InstallBootSessionMarker.write(uuid: bootSessionUUID, in: workingDirectory)
          } catch {
            throw ClosedEngineHelperError.bootSessionUnavailable
          }
        }

        var tailer: EngineJournalTailer?
        if let journalURL = EngineJournalLocator.journalURL(
          workingDirectory: workingDirectory,
          bindingDigest: package.bindingDigest
        ) {
          let bridge = TypedHelperProgressJournalBridge(
            hub: progressHub,
            expectFreshJournal: retiredCurrentJournal
          )
          let started = EngineJournalTailer(
            journalURL: journalURL,
            expectedOwner: geteuid(),
            sink: bridge
          )
          await started.start()
          tailer = started
        }

        progressHub.emitHelperPhase("executing_engine", bindingDigest: package.bindingDigest)
        let executionPackage = package.withResolvedHardwareProfile(resolvedHardwareProfile)
        let result: Data
        do {
          result = try await executor.execute(
            executionPackage,
            authorization: authorization,
            operation: operation
          )
        } catch {
          await tailer?.stop()
          if case .engineFailed(let report) = error as? PinnedAsahiEngineExecutionError {
            // The redacted stderr tail stays here, root-only; only the notice
            // travels back to the app.
            EngineFailureDiagnosticsStore.write(
              report,
              operation: operation.rawValue,
              in: workingDirectory
            )
          }
          throw error
        }
        await tailer?.stop()

        let transcript = try AppleInstallerTrustCore()
          .validateEngineTranscript(result)
        guard transcript.support == .supported else {
          throw ClosedEngineHelperError.unsupportedDevice(
            package.deviceIdentifier
          )
        }
        guard transcript.deviceIdentifier == package.deviceIdentifier,
          transcript.plan?.deviceIdentifier == package.deviceIdentifier
        else {
          throw ClosedEngineHelperError.transcriptDeviceMismatch
        }
        guard transcript.plan?.planDigest == package.planDigest else {
          throw ClosedEngineHelperError.transcriptPlanMismatch
        }
        guard transcript.completion != nil else {
          throw ClosedEngineHelperError.transcriptIncomplete
        }
        if let plan = transcript.plan {
          let completed = CompletedEngineInstallPlan(
            storeIdentifier: plan.storeIdentifier,
            offsetBytes: plan.offsetBytes,
            lengthBytes: plan.lengthBytes
          )
          if completedInstallPlan != completed {
            installConfConsumed = false
          }
          completedInstallPlan = completed
        }
        if transcript.completion == .awaitingRecovery {
          RecoveryAccountHandoff.stageManualSetupLauncherIfNeeded(
            in: workingDirectory,
            binding: package.bindingDigest
          )
        }
        progressHub.emitHelperPhase("completed", bindingDigest: package.bindingDigest)
        return result
      } catch {
        progressHub.emitError(error, bindingDigest: currentBindingDigest)
        throw error
      }
    }

    public func writeInstallConf(
      document: Data,
      storeIdentifier: String,
      offsetBytes: UInt64,
      lengthBytes: UInt64,
      authorization: MachineOwnerAuthorization
    ) async throws {
      guard !isRetiring else { throw ClosedEngineHelperError.retiring }
      try work.beginJob()
      defer { work.endJob() }
      do {
        try credentialValidator.validate(authorization)
      } catch {
        throw ClosedEngineHelperError.invalidMachineOwnerCredentials
      }
      guard let completed = completedInstallPlan else {
        throw ClosedEngineHelperError.installConfPlanIncomplete
      }
      guard !installConfConsumed else {
        throw ClosedEngineHelperError.installConfReplay
      }
      guard completed.storeIdentifier == storeIdentifier,
        completed.offsetBytes == offsetBytes,
        completed.lengthBytes == lengthBytes
      else {
        throw ClosedEngineHelperError.installConfTargetMismatch
      }
      let conf = try InstallConf.parse(document)
      let disks = espDisks
      let workingDirectory = self.workingDirectory
      let store = completed.storeIdentifier
      let offset = completed.offsetBytes
      let length = completed.lengthBytes
      do {
        try await Task.detached {
          try InstallConfESPMountWriter(
            disks: disks,
            workingDirectory: workingDirectory
          ).write(
            conf,
            storeIdentifier: store,
            offsetBytes: offset,
            lengthBytes: length
          )
        }.value
        installConfConsumed = true
      } catch let error as InstallConfESPError where error.followedConfirmedWrite {
        installConfConsumed = true
        throw error
      }
    }
  }

  private struct CompletedEngineInstallPlan: Equatable, Sendable {
    let storeIdentifier: String
    let offsetBytes: UInt64
    let lengthBytes: UInt64
  }

  private struct RemovalJournal: Codable {
    let plan: OmarchyRemovalPlan
    let phase: String
    /// False until the install journals of the removed installation are set
    /// aside after "complete". Missing from records of earlier versions.
    let executionJournalsRetired: Bool?
  }

  public final class ClosedEngineXPCServiceEndpoint:
    NSObject, ClosedEngineXPCService
  {
    private let server: ClosedEngineHelperServer
    private let version: String
    private let retirement: PackageInstalledAppRetirement
    private let mayRetirePackageApps: Bool
    private let clientRequirement: String?
    private let directEndpoint: NSXPCListenerEndpoint?

    /// - Parameter version: the helper's build version, or empty when it
    ///   carries none.
    /// - Parameter clientRequirement: the requirement a caller must still
    ///   meet for its bundle to supply the Recovery template at a handoff.
    /// - Parameter mayRetirePackageApps: helpers running from
    ///   PrivilegedHelperTools (installed by SMJobBless or the local developer
    ///   package) may retire the package's app; the app only requests
    ///   retirement after it has installed a helper itself via SMJobBless. An
    ///   ad hoc build's helper runs from inside that app and accepts any
    ///   client with the app's identifier, so it leaves it alone.
    /// - Parameter directEndpoint: process-scoped anonymous listener endpoint
    ///   for peer-bound removal connections that cannot reconnect to another
    ///   process if this helper exits.
    public init(
      server: ClosedEngineHelperServer, version: String = "",
      retirement: PackageInstalledAppRetirement = PackageInstalledAppRetirement(),
      mayRetirePackageApps: Bool = ClosedEngineXPCServiceEndpoint.runsFromPrivilegedHelperTools(),
      clientRequirement: String? = nil,
      directEndpoint: NSXPCListenerEndpoint? = nil
    ) {
      self.server = server
      self.clientRequirement = clientRequirement
      self.version = version
      self.retirement = retirement
      self.mayRetirePackageApps = mayRetirePackageApps
      self.directEndpoint = directEndpoint
    }

    public static func runsFromPrivilegedHelperTools() -> Bool {
      let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
      return executable.path.hasPrefix("/Library/PrivilegedHelperTools/")
    }

    /// A retiring helper answers no, so the app treats it as gone and sets up
    /// a fresh one rather than sending it work.
    /// Answers at once, never waiting on the server's actor, so a helper
    /// busy with a long job still answers and is not mistaken for broken.
    public func ping(reply: @escaping @Sendable (Bool) -> Void) {
      reply(!server.isRetiring)
    }

    public func helperVersion(reply: @escaping @Sendable (String) -> Void) {
      reply(server.isRetiring ? "" : version)
    }

    public func recoveryAccount(
      action: String, ticket: String, username: String, password: Data,
      reply: @escaping @Sendable (Data?, NSError?) -> Void
    ) {
      // NSXPCConnection.current() is only valid synchronously inside the
      // exported method, so the caller is resolved before the Task.
      let clientBundle = clientRequirement.flatMap { requirement in
        NSXPCConnection.current().flatMap {
          RecoveryAccountHandoff.clientBundle(pid: $0.processIdentifier, requirement: requirement)
        }
      }
      let server = server
      Task {
        do {
          let result = try await server.recoveryAccount(
            action: action, ticket: ticket, username: username, password: password,
            clientBundle: clientBundle)
          reply(try JSONEncoder().encode(result), nil)
        } catch {
          let message =
            (error as? AccountSetupFailure)?.message
            ?? "The helper could not finish the recovery account setup. Your installation has been preserved."
          reply(try? JSONEncoder().encode(RecoveryAccountReply(message: message)), nil)
        }
      }
    }

    /// Answers at once: yes if no job runs and no other app holds the
    /// replacement; from then on no job starts, so the caller can replace
    /// this helper without cutting a job short.
    public func prepareForReplacement(
      token: String, reply: @escaping @Sendable (Bool) -> Void
    ) {
      reply(!token.isEmpty && server.work.beginReplacement(token: token))
    }

    public func cancelReplacement(token: String, reply: @escaping @Sendable () -> Void) {
      server.work.cancelReplacement(token: token)
      reply()
    }

    public func retirePackageInstalledApps(reply: @escaping @Sendable (String) -> Void) {
      let server = server
      let retirement = retirement
      guard mayRetirePackageApps else {
        return reply("not installed by SMJobBless; nothing changed")
      }
      Task.detached {
        guard !server.isRetiring else {
          return reply("helper is retiring; nothing changed")
        }
        reply(PackageInstalledAppRetirement.summary(retirement.run()))
      }
    }

    public func removalEndpoint(reply: @escaping @Sendable (NSXPCListenerEndpoint?) -> Void) {
      reply(server.isRetiring ? nil : directEndpoint)
    }

    public func removal(
      ticket: String, confirmation: String, machineOwner: String, password: Data,
      reply: @escaping @Sendable (Data?, NSError?) -> Void
    ) {
      let server = server
      Task {
        do {
          guard ticket.isEmpty || UUID(uuidString: ticket) != nil,
            confirmation.utf8.count <= 256
          else { throw ClosedEngineHelperError.invalidOperation }
          let authorization =
            ticket.isEmpty
            ? nil : try MachineOwnerAuthorization(username: machineOwner, password: password)
          let result = try await server.removal(
            ticketID: UUID(uuidString: ticket), confirmation: confirmation,
            authorization: authorization)
          reply(try JSONEncoder().encode(result), nil)
        } catch {
          let message =
            (error as? RemovalFailure)?.message
            ?? "The helper could not prepare removal. Make sure this version of the app and its helper are installed and no installation is running."
          reply(try? JSONEncoder().encode(OmarchyRemovalReply(message: message)), nil)
        }
      }
    }

    public func removalFinalization(
      ticket: String, reply: @escaping @Sendable (String) -> Void
    ) {
      if server.work.isWorking {
        return reply(RemovalFinalization.busy.rawValue)
      }
      guard let id = UUID(uuidString: ticket) else {
        return reply(RemovalFinalization.unknown.rawValue)
      }
      let server = server
      Task { reply(await server.removalFinalization(ticketID: id).rawValue) }
    }

    public func submit(
      packageDirectory: FileHandle,
      operation: String,
      machineOwner: String,
      password: Data,
      reply: @escaping @Sendable (Data?, NSError?) -> Void
    ) {
      // NSXPCConnection.current() is only valid synchronously inside the
      // exported method, so the client proxy is captured before the Task.
      let client =
        NSXPCConnection.current()?
        .remoteObjectProxyWithErrorHandler { _ in
          // The peer exports no progress client: streaming stays off and the
          // authoritative reply path is untouched.
        } as? ClosedEngineProgressClient
      let sink = client.map(XPCJournalProgressSink.init(client:))
      let server = server
      Task {
        do {
          guard let operation = EngineHandoffOperation(rawValue: operation)
          else {
            throw ClosedEngineHelperError.invalidOperation
          }
          let authorization = try MachineOwnerAuthorization(
            username: machineOwner,
            password: password
          )
          let response = try await server.submit(
            packageDirectory: packageDirectory,
            authorization: authorization,
            operation: operation,
            progress: sink
          )
          reply(response, nil)
        } catch {
          reply(nil, EngineXPCErrorBridge.serviceError(for: error))
        }
      }
    }

    public func submitAuthenticated(
      controlDirectory: FileHandle,
      engineFile: FileHandle,
      metadataFile: FileHandle,
      payloadFile: FileHandle,
      repairManifestFile: FileHandle?,
      catalogEnvelope: Data,
      operation: String,
      machineOwner: String,
      password: Data,
      reply: @escaping @Sendable (Data?, NSError?) -> Void
    ) {
      let currentConnection = NSXPCConnection.current()
      let typedClient =
        currentConnection?
        .remoteObjectProxyWithErrorHandler { _ in } as? ClosedEngineTypedProgressClient
      let journalSink = typedClient.map(XPCJournalProgressSink.init(client:))
      let typedSink = typedClient.map(XPCTypedProgressSink.init(client:))
      let server = server
      let subscriberSlot = SubscriberDetachSlot()
      if let currentConnection {
        let previousInvalidation = currentConnection.invalidationHandler
        let previousInterruption = currentConnection.interruptionHandler
        currentConnection.invalidationHandler = {
          subscriberSlot.detach(from: server)
          previousInvalidation?()
        }
        currentConnection.interruptionHandler = {
          subscriberSlot.detach(from: server)
          previousInterruption?()
        }
      }
      let descriptors = DirectHandoffArtifactDescriptors(
        engine: engineFile,
        metadata: metadataFile,
        payload: payloadFile,
        repairManifest: repairManifestFile
      )
      Task {
        do {
          guard let operation = EngineHandoffOperation(rawValue: operation) else {
            throw ClosedEngineHelperError.invalidOperation
          }
          let decodedEnvelope = try HelperCatalogEnvelopeCodec.decode(catalogEnvelope)
          let authorization = try MachineOwnerAuthorization(
            username: machineOwner,
            password: password
          )
          let response = try await server.submitAuthenticated(
            controlDirectory: controlDirectory,
            artifactDescriptors: descriptors,
            catalogEnvelope: decodedEnvelope,
            authorization: authorization,
            operation: operation,
            progress: journalSink,
            typedProgress: typedSink,
            onSubscriberRegistered: { subscriberID in
              subscriberSlot.register(subscriberID, server: server)
            }
          )
          reply(response, nil)
        } catch {
          reply(nil, EngineXPCErrorBridge.serviceError(for: error))
        }
      }
    }

    public func attachProgress(
      bindingDigest: String,
      reply: @escaping @Sendable (Data?, NSError?) -> Void
    ) {
      let currentConnection = NSXPCConnection.current()
      let typedClient =
        currentConnection?
        .remoteObjectProxyWithErrorHandler { _ in } as? ClosedEngineTypedProgressClient
      let journalSink = typedClient.map(XPCJournalProgressSink.init(client:))
      let typedSink = typedClient.map(XPCTypedProgressSink.init(client:))
      do {
        let (attachReply, subscriberID) = try server.attachProgress(
          bindingDigest: bindingDigest,
          typedSink: typedSink,
          journalSink: journalSink,
          embedReplayInReply: true
        )
        if let subscriberID, let currentConnection {
          let server = server
          let previousInvalidation = currentConnection.invalidationHandler
          let previousInterruption = currentConnection.interruptionHandler
          currentConnection.invalidationHandler = {
            server.detachProgressSubscriber(subscriberID)
            previousInvalidation?()
          }
          currentConnection.interruptionHandler = {
            server.detachProgressSubscriber(subscriberID)
            previousInterruption?()
          }
        }
        reply(try TypedHelperProgressCodec.encodeAttachReply(attachReply), nil)
      } catch {
        reply(nil, EngineXPCErrorBridge.serviceError(for: error))
      }
    }

    public func writeInstallConf(
      document: Data,
      storeIdentifier: String,
      offsetBytes: UInt64,
      lengthBytes: UInt64,
      machineOwner: String,
      password: Data,
      reply: @escaping @Sendable (Data?, NSError?) -> Void
    ) {
      let server = server
      Task {
        do {
          let authorization = try MachineOwnerAuthorization(
            username: machineOwner,
            password: password
          )
          try await server.writeInstallConf(
            document: document,
            storeIdentifier: storeIdentifier,
            offsetBytes: offsetBytes,
            lengthBytes: lengthBytes,
            authorization: authorization
          )
          let (data, error) = InstallConfXPCCodec.encodeReply(error: nil, encrypt: true)
          reply(data, error)
        } catch {
          let encrypt = (try? InstallConf.parse(document))?.encrypt ?? true
          let (data, nsError) = InstallConfXPCCodec.encodeReply(
            error: error,
            encrypt: encrypt
          )
          reply(data, nsError)
        }
      }
    }
  }

  enum EarlierRemovalProblem: Error, Equatable {
    /// A record that is not a plain file, can't be read, or stops before
    /// "complete".
    case unfinished
    /// A completed removal whose install journals couldn't be set aside.
    case installRecordUncleared
  }

  /// The gate before every new request: each earlier removal's record must
  /// show it completed, with the install journals of the installation it
  /// removed set aside. A completed removal whose journals are not set aside
  /// yet, because the helper stopped in between or moving them failed, gets
  /// them set aside now. No install can have run since that removal, as this
  /// gate refused it, so the journals found are that installation's.
  func settleEarlierRemovals(in workingDirectory: URL) throws {
    do {
      _ = try UncommittedAPFSJournalReconciler.finalizePendingRetirementIfPresent(
        in: workingDirectory)
    } catch {
      throw EarlierRemovalProblem.installRecordUncleared
    }
    let entries: [URL]
    do {
      entries = try FileManager.default.contentsOfDirectory(
        at: workingDirectory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
    } catch {
      throw EarlierRemovalProblem.unfinished
    }
    for entry in entries
    where entry.lastPathComponent.hasPrefix("removal-") && entry.pathExtension == "json" {
      try settleCompletedRemoval(entry, in: workingDirectory)
    }
  }

  /// Sets aside the install journals once a removal's record says
  /// "complete", then records that durably. Does nothing for a record that
  /// already says so. `synchronize` is for tests.
  func settleCompletedRemoval(
    _ record: URL, in workingDirectory: URL,
    synchronize: (URL) throws -> Void = synchronizeDirectory
  ) throws {
    let properties = try? record.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
    guard properties?.isRegularFile == true, properties?.isSymbolicLink != true,
      let data = try? Data(contentsOf: record),
      var journal = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      journal["phase"] as? String == "complete"
    else { throw EarlierRemovalProblem.unfinished }
    var only: [URL]?
    let unconditionalClearRecoveryMarkers: Bool
    var eligibleLegacyTrappedMarker: EligibleLegacyRecoveryMarker?
    var eligibleLegacyTightNotchMarker: EligibleLegacyRecoveryMarker?
    switch journal["executionJournalsRetired"] as? Bool {
    case .some(true):
      return
    case .some(false):
      do {
        _ = try UncommittedAPFSJournalReconciler.finalizePendingRetirementIfPresent(
          in: workingDirectory)
      } catch {
        throw EarlierRemovalProblem.installRecordUncleared
      }
      unconditionalClearRecoveryMarkers = true
    case .none:
      do {
        _ = try UncommittedAPFSJournalReconciler.finalizePendingRetirementIfPresent(
          in: workingDirectory)
      } catch {
        throw EarlierRemovalProblem.installRecordUncleared
      }
      // Earlier versions set the journals aside in the same step and
      // recorded nothing, and an install may have run since. Journals created
      // before the record are the removed installation's and go, even if a
      // later install wrote to them; later ones stay. Dates that can't be
      // read decide nothing, so installing stays refused. Likewise, preserve
      // trapped-space / tight-notch recovery markers whenever post-removal
      // journals exist, their timestamps do not prove they predate this legacy
      // removal record, or a marker is replaced before deletion.
      guard let legacy = legacyJournals(before: record, in: workingDirectory) else {
        throw EarlierRemovalProblem.installRecordUncleared
      }
      only = !legacy.old.isEmpty && legacy.old.count == legacy.total ? nil : legacy.old
      unconditionalClearRecoveryMarkers = false
      let hasNewerJournals = legacy.total > legacy.old.count
      if !hasNewerJournals {
        eligibleLegacyTrappedMarker = legacyRecoveryMarkerIfPredating(
          named: InstallBootSessionMarker.trappedObservationFileName,
          recorded: legacy.recorded,
          in: workingDirectory
        )
        eligibleLegacyTightNotchMarker = legacyRecoveryMarkerIfPredating(
          named: InstallBootSessionMarker.interruptedTightNotchFileName,
          recorded: legacy.recorded,
          in: workingDirectory
        )
      }
    }
    do {
      let name = record.deletingPathExtension().lastPathComponent.dropFirst("removal-".count)
      try retireExecutionJournals(
        in: workingDirectory, removal: String(name), only: only, synchronize: synchronize)
      if unconditionalClearRecoveryMarkers {
        try InstallBootSessionMarker.clearTrappedObservation(in: workingDirectory)
        try InstallBootSessionMarker.clearInterruptedTightNotch(in: workingDirectory)
      } else {
        if let trapped = eligibleLegacyTrappedMarker {
          try clearLegacyRecoveryMarkerIfUnchanged(trapped, in: workingDirectory)
        }
        if let tightNotch = eligibleLegacyTightNotchMarker {
          try clearLegacyRecoveryMarkerIfUnchanged(tightNotch, in: workingDirectory)
        }
      }
      journal["executionJournalsRetired"] = true
      try writeRemovalRecord(
        JSONSerialization.data(withJSONObject: journal, options: [.sortedKeys]), to: record,
        in: workingDirectory)
    } catch {
      throw EarlierRemovalProblem.installRecordUncleared
    }
  }

  private struct EligibleLegacyRecoveryMarker {
    let fileName: String
    let dev: dev_t
    let ino: ino_t
    let size: off_t
    let created: Date
    let modified: Date
  }

  /// Captures the `(dev, ino, size, created, modified)` identity of a regular
  /// recovery-marker file in `workingDirectory` only when both its creation
  /// and modification timestamps are readable and `<= recorded`. Newer,
  /// ambiguous, symlinked, or unreadable markers are preserved.
  private func legacyRecoveryMarkerIfPredating(
    named fileName: String,
    recorded: Date,
    in workingDirectory: URL
  ) -> EligibleLegacyRecoveryMarker? {
    let dirFD = Darwin.open(
      workingDirectory.path,
      O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    )
    guard dirFD >= 0 else { return nil }
    defer { Darwin.close(dirFD) }

    let fileFD = openat(dirFD, fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fileFD >= 0 else { return nil }
    defer { Darwin.close(fileFD) }

    var st = stat()
    let url = workingDirectory.appendingPathComponent(fileName, isDirectory: false)
    guard fstat(fileFD, &st) == 0,
      (st.st_mode & S_IFMT) == S_IFREG,
      let values = try? url.resourceValues(
        forKeys: [.creationDateKey, .contentModificationDateKey]),
      let created = values.creationDate,
      let modified = values.contentModificationDate,
      created <= recorded,
      modified <= recorded
    else {
      return nil
    }
    return EligibleLegacyRecoveryMarker(
      fileName: fileName,
      dev: st.st_dev,
      ino: st.st_ino,
      size: st.st_size,
      created: created,
      modified: modified
    )
  }

  /// Unlinks an eligible legacy recovery marker only if its inode, size, and
  /// timestamps are still identical to the pre-retirement snapshot. If a newer
  /// marker replaced it concurrently, it is preserved untouched.
  private func clearLegacyRecoveryMarkerIfUnchanged(
    _ marker: EligibleLegacyRecoveryMarker,
    in workingDirectory: URL
  ) throws {
    let dirFD = Darwin.open(
      workingDirectory.path,
      O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    )
    guard dirFD >= 0 else {
      throw RemovalFailure(message: "The working directory couldn’t be verified.")
    }
    defer { Darwin.close(dirFD) }

    var st = stat()
    guard fstatat(dirFD, marker.fileName, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
      if errno == ENOENT { return }
      throw RemovalFailure(message: "The recovery marker couldn’t be verified.")
    }
    let url = workingDirectory.appendingPathComponent(marker.fileName, isDirectory: false)
    guard (st.st_mode & S_IFMT) == S_IFREG,
      st.st_dev == marker.dev,
      st.st_ino == marker.ino,
      st.st_size == marker.size,
      let values = try? url.resourceValues(
        forKeys: [.creationDateKey, .contentModificationDateKey]),
      values.creationDate == marker.created,
      values.contentModificationDate == marker.modified
    else {
      return
    }
    if unlinkat(dirFD, marker.fileName, 0) != 0 && errno != ENOENT {
      throw RemovalFailure(message: "The recovery marker couldn’t be cleared.")
    }
    guard fsync(dirFD) == 0 else {
      throw RemovalFailure(message: "The removal record couldn’t be saved.")
    }
  }

  /// The install journals created no later than the record, how many journals
  /// there are, and the removal record's modification timestamp; nil when any
  /// date can't be read. The engine creates a journal once per plan and only
  /// appends to it, so its creation date tells which install it began with.
  private func legacyJournals(
    before record: URL, in workingDirectory: URL
  ) -> (old: [URL], total: Int, recorded: Date)? {
    guard
      let recorded = try? record.resourceValues(forKeys: [.contentModificationDateKey])
        .contentModificationDate
    else { return nil }
    let journals = workingDirectory.appendingPathComponent(
      "execution-journals", isDirectory: true)
    guard FileManager.default.fileExists(atPath: journals.path) else {
      return ([], 0, recorded)
    }
    guard
      let entries = try? FileManager.default.contentsOfDirectory(
        at: journals, includingPropertiesForKeys: [.creationDateKey])
    else { return nil }
    var old: [URL] = []
    for entry in entries {
      guard let created = try? entry.resourceValues(forKeys: [.creationDateKey]).creationDate
      else { return nil }
      if created <= recorded { old.append(entry) }
    }
    return (old, entries.count, recorded)
  }

  /// Writes a removal record via temp file -> `fsync(file)` -> atomic
  /// `renameat` -> `fsync(dir)` so its contents are durable before the record
  /// path becomes visible.
  func writeRemovalRecord(_ data: Data, to record: URL, in workingDirectory: URL) throws {
    let targetDir = record.deletingLastPathComponent()
    let dirFD = Darwin.open(
      targetDir.path,
      O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    )
    guard dirFD >= 0 else {
      throw RemovalFailure(message: "The removal record couldn’t be saved.")
    }
    defer { Darwin.close(dirFD) }

    let fileName = record.lastPathComponent
    let tempName = ".\(fileName).\(getpid()).\(UUID().uuidString).tmp"
    let fileFD = openat(
      dirFD,
      tempName,
      O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
      S_IRUSR | S_IWUSR
    )
    guard fileFD >= 0 else {
      throw RemovalFailure(message: "The removal record couldn’t be saved.")
    }

    var fdOpen = true
    var tempLinked = true
    defer {
      if fdOpen { _ = Darwin.close(fileFD) }
      if tempLinked { _ = unlinkat(dirFD, tempName, 0) }
    }

    guard fchmod(fileFD, S_IRUSR | S_IWUSR) == 0 else {
      throw RemovalFailure(message: "The removal record couldn’t be saved.")
    }
    try data.withUnsafeBytes { raw in
      guard let base = raw.baseAddress else { return }
      var written = 0
      while written < raw.count {
        let count = Darwin.write(fileFD, base.advanced(by: written), raw.count - written)
        if count < 0 {
          if errno == EINTR { continue }
          throw RemovalFailure(message: "The removal record couldn’t be saved.")
        }
        if count == 0 {
          throw RemovalFailure(message: "The removal record couldn’t be saved.")
        }
        written += count
      }
    }
    guard fsync(fileFD) == 0 else {
      throw RemovalFailure(message: "The removal record couldn’t be saved.")
    }
    fdOpen = false
    guard Darwin.close(fileFD) == 0 else {
      throw RemovalFailure(message: "The removal record couldn’t be saved.")
    }
    guard renameat(dirFD, tempName, dirFD, fileName) == 0 else {
      throw RemovalFailure(message: "The removal record couldn’t be saved.")
    }
    tempLinked = false
    guard fsync(dirFD) == 0 else {
      throw RemovalFailure(message: "The removal record couldn’t be saved.")
    }
    if targetDir.standardizedFileURL != workingDirectory.standardizedFileURL {
      try synchronizeDirectory(workingDirectory)
    }
  }

  func synchronizeDirectory(_ directory: URL) throws {
    let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard descriptor >= 0 else {
      throw RemovalFailure(message: "The removal record couldn’t be saved.")
    }
    defer { Darwin.close(descriptor) }
    guard fsync(descriptor) == 0 else {
      throw RemovalFailure(message: "The removal record couldn’t be saved.")
    }
  }

  /// Install journals are named by the plan's binding digest, and removal
  /// returns the disk to the layout that plan was made from. Left in place,
  /// a reinstall at the same size finds its earlier journal complete and
  /// reports success without writing anything. They are kept for diagnosis
  /// under `retired-execution-journals/<removal ticket>`: the whole
  /// directory, or with `only`, just those journals.
  ///
  /// Every call ends by making the moves durable, including moves an earlier
  /// call made before it failed, so a retry never skips that step.
  func retireExecutionJournals(
    in workingDirectory: URL, removal: String, only: [URL]? = nil,
    synchronize: (URL) throws -> Void = synchronizeDirectory
  ) throws {
    let fileManager = FileManager.default
    let journals = workingDirectory.appendingPathComponent(
      "execution-journals", isDirectory: true)
    let retired = workingDirectory.appendingPathComponent(
      "retired-execution-journals", isDirectory: true)
    func freshDestination() throws -> URL {
      if !fileManager.fileExists(atPath: retired.path) {
        try fileManager.createDirectory(
          at: retired, withIntermediateDirectories: false,
          attributes: [.posixPermissions: 0o700])
      }
      var destination = retired.appendingPathComponent(removal, isDirectory: true)
      var attempt = 1
      while fileManager.fileExists(atPath: destination.path) {
        attempt += 1
        destination = retired.appendingPathComponent("\(removal)-\(attempt)", isDirectory: true)
      }
      return destination
    }
    if let only {
      if !only.isEmpty {
        let destination = try freshDestination()
        try fileManager.createDirectory(
          at: destination, withIntermediateDirectories: false,
          attributes: [.posixPermissions: 0o700])
        for journal in only {
          try fileManager.moveItem(
            at: journal, to: destination.appendingPathComponent(journal.lastPathComponent))
        }
      }
    } else if fileManager.fileExists(atPath: journals.path) {
      try fileManager.moveItem(at: journals, to: freshDestination())
    }
    if fileManager.fileExists(atPath: journals.path) {
      try synchronize(journals)
    }
    if fileManager.fileExists(atPath: retired.path) {
      for entry in try fileManager.contentsOfDirectory(
        at: retired, includingPropertiesForKeys: nil)
      where entry.lastPathComponent.hasPrefix(removal) {
        try synchronize(entry)
      }
      try synchronize(retired)
    }
    try synchronize(workingDirectory)
  }

  public final class AuthenticatedEngineXPCListenerDelegate:
    NSObject, NSXPCListenerDelegate
  {
    private let clientCodeSigningRequirement: String
    private let directListener: NSXPCListener
    private let endpoint: ClosedEngineXPCServiceEndpoint

    /// - Parameter helperVersion: the build version the helper reports; by
    ///   default the `CFBundleVersion` of its embedded Info.plist, or empty.
    public init(
      clientCodeSigningRequirement: String,
      server: ClosedEngineHelperServer,
      helperVersion: String = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
    ) throws {
      guard
        EngineCodeSigningRequirement.isValid(
          clientCodeSigningRequirement
        )
      else {
        throw ClosedEngineHelperError.invalidClientRequirement
      }
      self.clientCodeSigningRequirement = clientCodeSigningRequirement
      let directListener = NSXPCListener.anonymous()
      directListener.setConnectionCodeSigningRequirement(clientCodeSigningRequirement)
      self.directListener = directListener
      endpoint = ClosedEngineXPCServiceEndpoint(
        server: server, version: helperVersion,
        clientRequirement: clientCodeSigningRequirement,
        directEndpoint: directListener.endpoint)
      super.init()
      directListener.delegate = self
      directListener.activate()
    }

    deinit {
      directListener.invalidate()
    }

    public func listener(
      _ listener: NSXPCListener,
      shouldAcceptNewConnection connection: NSXPCConnection
    ) -> Bool {
      connection.setCodeSigningRequirement(clientCodeSigningRequirement)
      connection.remoteObjectInterface = NSXPCInterface(
        with: ClosedEngineTypedProgressClient.self
      )
      connection.exportedInterface = NSXPCInterface(
        with: ClosedEngineXPCService.self
      )
      connection.exportedObject = endpoint
      connection.activate()
      return true
    }
  }

  /// Coordinates detaching a submitter's progress subscriber if its XPC
  /// connection drops either before or after `beginRun` registers the ID.
  private final class SubscriberDetachSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var subscriberID: UUID?
    private var detached = false

    func register(_ id: UUID, server: ClosedEngineHelperServer) {
      let shouldDetachNow = lock.withLock { () -> Bool in
        if detached { return true }
        subscriberID = id
        return false
      }
      if shouldDetachNow {
        server.detachProgressSubscriber(id)
      }
    }

    func detach(from server: ClosedEngineHelperServer) {
      let id = lock.withLock { () -> UUID? in
        detached = true
        let existing = subscriberID
        subscriberID = nil
        return existing
      }
      if let id {
        server.detachProgressSubscriber(id)
      }
    }
  }
#endif
