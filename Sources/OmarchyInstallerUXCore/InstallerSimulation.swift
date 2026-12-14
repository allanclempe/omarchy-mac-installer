#if DEBUG && os(macOS)
  import Foundation
  import OmarchyAppleInstallerTrustCore
  import RecoveryAccountCore

  public enum InstallerSimulationScenario: String, CaseIterable, Identifiable, Sendable {
    case success, freeSpace
    case apfsShrinkActive, apfsShrinkExtendedWaitActive, apfsShrinkExtendedWaitQuiet
    case unsupported, engineUnavailable, existingInstall, missingHelper
    case downloadFailure, invalidDownload, outdatedInstaller, planFailure, insufficientSpace,
      tightDisk, reserveColorPreview, lowReserve
    case noMacRelease, modelNotOnChannel, channelUnreachable
    case allocationClamped, allocationAligned, approvalChanged, credentialsRejected, connectionLost
    case emptyReply, helperFailure, degradedProgress, recoveryRetry, manualRecovery
    case shutdownFailure, completed, installationMedia, spaceChanged, preparedResumeMismatch
    case skippedRecoveryAccount, startedRecoveryAccount

    public var id: String { rawValue }
    public var title: String {
      switch self {
      case .success: "Successful installation → Recovery"
      case .freeSpace: "Free space available · retain macOS"
      case .apfsShrinkActive: "APFS shrink · active (~4 min, ~140 MB/s)"
      case .apfsShrinkExtendedWaitActive: "APFS shrink · extended wait (>30 min, active)"
      case .apfsShrinkExtendedWaitQuiet: "APFS shrink · extended wait (>30 min, quiet)"
      case .unsupported: "Unsupported Mac"
      case .engineUnavailable: "Engine unavailable"
      case .existingInstall: "Existing installation"
      case .skippedRecoveryAccount: "Existing installation · recovery account skipped"
      case .startedRecoveryAccount: "Existing installation · recovery account unfinished"
      case .missingHelper: "Installation service missing"
      case .downloadFailure: "Download interrupted"
      case .invalidDownload: "Download verification failed"
      case .outdatedInstaller: "Outdated installer"
      case .noMacRelease: "Channel has no Mac release yet"
      case .modelNotOnChannel: "Channel doesn’t include this Mac"
      case .channelUnreachable: "Channel release list missing (404)"
      case .planFailure: "No eligible disk allocation"
      case .insufficientSpace: "Not enough space · quantified shortfall"
      case .tightDisk: "Tight disk · live space cautions"
      case .reserveColorPreview: "UI preview · drag across macOS reserve"
      case .lowReserve: "Tight disk · macOS already below its reserve"
      case .allocationClamped: "Disk size adjusted during review"
      case .allocationAligned: "Disk alignment · whole GB unchanged"
      case .approvalChanged: "Plan changes before approval"
      case .credentialsRejected: "Credentials rejected on first attempt"
      case .connectionLost: "Connection lost after a disk change"
      case .emptyReply: "Installation result missing"
      case .helperFailure: "Installation service fails after a disk change"
      case .degradedProgress: "Live progress interrupted"
      case .recoveryRetry: "Recovery fails, then retry succeeds"
      case .manualRecovery: "Manual recovery required"
      case .shutdownFailure: "Shutdown request fails"
      case .completed: "Installation complete → first-boot check"
      case .installationMedia: "Installation media required"
      case .spaceChanged: "Space shrinks before install · engine refuses plan"
      case .preparedResumeMismatch: "Prepared resume target changed"
      }
    }

    public var guidance: String {
      switch self {
      case .apfsShrinkActive:
        "Holds during APFS shrinking (~4 min elapsed, ~140 MB/s active throughput) so you can inspect the indeterminate progress bar and live disk activity line, then finishes the remaining stages cleanly."
      case .apfsShrinkExtendedWaitActive:
        "Holds past the 30-minute threshold (~34 min elapsed) with active ~140 MB/s disk throughput so you can inspect the indeterminate bar, live throughput readout, and extended-wait banner together."
      case .apfsShrinkExtendedWaitQuiet:
        "Holds past the 30-minute threshold (~36 min elapsed) with quiet disk throughput (~0.04 MB/s) so you can compare the quiet indicator and extended-wait guidance against an active shrink."
      case .reserveColorPreview:
        "UI-only fixture with a wider slider range: choose 42 GB for exactly 38 GB free in macOS, then drag above and below it. The macOS segment and warning should change together. The real planner normally caps the slider at the reserve."
      case .lowReserve:
        "macOS already has only 35 GB free, below its 38 GB reserve, so the planner can take no space from it. The installer refuses with the full shortfall: Omarchy's 40 GB minimum plus the 3 GB macOS needs to get back to its reserve."
      case .allocationClamped:
        "Choose a larger size, then apply it. The simulated limit returns to the original size. Confirm the displayed size resets and acknowledgement clears."
      case .missingHelper:
        "Approve the plan. Install must remain unavailable. Use Edit disk size to return to review."
      case .credentialsRejected:
        "Submit the test account. The first attempt is rejected; the next succeeds."
      case .preparedResumeMismatch:
        "The saved APFS target no longer matches. Confirm the failure explains prior preparation, preserves Last verified activity, and offers no fresh installation or blind retry."
      case .connectionLost, .emptyReply, .helperFailure:
        "Check the last verified activity. Starting another installation must remain unavailable."
      case .recoveryRetry:
        "Retry Recovery using the test account. The simulation must not repeat disk preparation."
      case .shutdownFailure:
        "Request shutdown from Recovery. Confirm your Mac stays on and the steps remain visible."
      case .spaceChanged:
        "Install the 137 GB plan. The engine refuses it before changing the disk. Choose Check available space: the new plan offers 133 GB, the acknowledgement clears, and the next install succeeds."
      case .unsupported:
        "The simulated Mac is a MacBook Pro 14-inch (M4 Pro). The message must name it and list the M1, M2 and M3 families from the simulated signed catalog."
      case .noMacRelease:
        "The test channel's signed catalog lists no Mac. Its channel label says No Mac release yet, and Continue explains the channel has nothing to install, not a network or verification problem."
      case .modelNotOnChannel:
        "The test channel's signed catalog lists other Macs only. Its channel label says Not available for this Mac, and Continue names this Mac and the models the channel supports."
      case .skippedRecoveryAccount:
        "Recovery finished but the optional recovery account was skipped. The page says Omarchy is already installed without an inline recovery-password note. Installation → Set Up Recovery Password… shows the Recovery steps with Shut down, which shows the simulated shutdown message, and Cancel returns."
      case .startedRecoveryAccount:
        "Recovery finished and a recovery account was started but never authorized. The page says Omarchy is already installed with an Optional note about finishing it. Installation → Finish Recovery Password… shows the resume and authorize steps with Shut down, and Cancel returns."
      case .channelUnreachable:
        "The test channel's catalog address returns 404. Its channel label says Couldn’t load, and Continue reports a server problem, never a missing Mac release."
      default:
        "Walk through the installer with test data. Check keyboard navigation, smaller windows, and activity details. Reset starts again."
      }
    }
  }

  /// An in-memory environment. It never constructs a live adapter, reads the
  /// host, opens a socket, invokes XPC, downloads files, or requests OS shutdown.
  /// Synthetic transcripts still pass through the real journal decoder.
  public final class InstallerSimulationEnvironment: InstallerEnvironment, @unchecked Sendable {
    public let scenario: InstallerSimulationScenario
    private let delay: Duration
    public let simulatesBackgroundDownload: Bool
    private let lock = NSLock()
    private var approved = false
    private var attempts = 0
    private var cancelled = false
    private var prefetchGeneration = UUID()
    private var prefetchTask: Task<Void, Never>?
    private var currentPrefetchState: PayloadPrefetchState
    private var prefetchObservers = [UUID: @Sendable (PayloadPrefetchState) -> Void]()
    private var prefetchWaiters = [UUID: CheckedContinuation<Void, any Error>]()
    public let channel: ReleaseChannel
    private static let simulatedPayloadBytes: UInt64 = 4_000_000_000

    public init(
      scenario: InstallerSimulationScenario, channel: ReleaseChannel = .edge,
      delay: Duration = .milliseconds(600),
      simulatesBackgroundDownload: Bool? = nil
    ) {
      let backgroundDownload = simulatesBackgroundDownload ?? (delay > .zero)
      self.scenario = scenario
      self.channel = channel
      self.delay = delay
      self.simulatesBackgroundDownload = backgroundDownload
      self.currentPrefetchState = backgroundDownload ? .idle : .verified
    }

    public var isSimulation: Bool { true }
    public var payloadPrefetchRequired: Bool { simulatesBackgroundDownload }
    public var payloadPrefetchState: PayloadPrefetchState {
      lock.withLock { currentPrefetchState }
    }
    public var simulatedShrinkDisplay: SimulatedShrinkDisplay? {
      switch scenario {
      case .apfsShrinkActive:
        SimulatedShrinkDisplay(
          initialElapsed: 4 * 60,
          throughputBytesPerSecond: 140_000_000,
          throughputJitterBytesPerSecond: 8_500_000
        )
      case .apfsShrinkExtendedWaitActive:
        SimulatedShrinkDisplay(
          initialElapsed: 34 * 60 + 12,
          throughputBytesPerSecond: 140_000_000,
          throughputJitterBytesPerSecond: 8_500_000
        )
      case .apfsShrinkExtendedWaitQuiet:
        SimulatedShrinkDisplay(
          initialElapsed: 36 * 60 + 45,
          throughputBytesPerSecond: 40_000,
          throughputJitterBytesPerSecond: 20_000
        )
      default:
        nil
      }
    }
    public var installationBlocked: Bool { scenario == .unsupported }
    public var engineSupported: Bool { scenario != .unsupported && scenario != .engineUnavailable }
    public var hasApprovedPlan: Bool { lock.withLock { approved } }
    public var helperStatus: HelperDisplay {
      HelperDisplay(status: scenario == .missingHelper ? .missing : .current)
    }
    public func refreshHelperStatus() -> HelperDisplay { helperStatus }
    public func probeHelperStatus() async -> HelperDisplay { helperStatus }
    public func ensureHelper(
      _ authorization: MachineOwnerAuthorization, reenablingSwitchedOff: Bool
    ) async throws {}
    public func cancel() {
      lock.withLock { cancelled = true }
      cancelPayloadPrefetch()
    }

    public func cancelPayloadPrefetch() {
      let (task, waiters) = lock.withLock {
        () -> (Task<Void, Never>?, [CheckedContinuation<Void, any Error>]) in
        prefetchGeneration = UUID()
        let task = prefetchTask
        prefetchTask = nil
        currentPrefetchState = simulatesBackgroundDownload ? .idle : .verified
        let waiters = Array(prefetchWaiters.values)
        prefetchWaiters.removeAll()
        return (task, waiters)
      }
      task?.cancel()
      for waiter in waiters {
        waiter.resume(throwing: PayloadPrefetchError.cancelled)
      }
    }

    public func restartPayloadPrefetch() {
      guard simulatesBackgroundDownload else { return }
      cancelPayloadPrefetch()
      beginSimulatedPrefetchIfNeeded()
    }

    public func prefetchPayload(
      progress: @escaping @Sendable (PayloadPrefetchState) -> Void
    ) async throws {
      guard simulatesBackgroundDownload else {
        progress(.verified)
        return
      }
      beginSimulatedPrefetchIfNeeded()
      let token = UUID()
      let current = lock.withLock { () -> PayloadPrefetchState in
        prefetchObservers[token] = progress
        return currentPrefetchState
      }
      defer { lock.withLock { prefetchObservers[token] = nil } }
      progress(current)
      switch current {
      case .verified:
        return
      case .failed(let message):
        throw PayloadPrefetchError.failed(message)
      case .cancelled:
        throw PayloadPrefetchError.cancelled
      default:
        break
      }
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation {
          (continuation: CheckedContinuation<Void, any Error>) in
          lock.lock()
          if Task.isCancelled || cancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
          }
          switch currentPrefetchState {
          case .verified:
            lock.unlock()
            continuation.resume()
          case .failed(let message):
            lock.unlock()
            continuation.resume(throwing: PayloadPrefetchError.failed(message))
          case .cancelled:
            lock.unlock()
            continuation.resume(throwing: PayloadPrefetchError.cancelled)
          default:
            prefetchWaiters[token] = continuation
            lock.unlock()
          }
        }
      } onCancel: {
        let waiter = lock.withLock { prefetchWaiters.removeValue(forKey: token) }
        waiter?.resume(throwing: CancellationError())
      }
    }

    public func waitUntilPayloadVerified() async throws {
      try await prefetchPayload(progress: { _ in })
    }

    private func beginSimulatedPrefetchIfNeeded() {
      guard simulatesBackgroundDownload else { return }
      let generation: UUID? = lock.withLock {
        if cancelled { return nil }
        if prefetchTask != nil || currentPrefetchState == .verified {
          return nil
        }
        let next = UUID()
        prefetchGeneration = next
        currentPrefetchState = .downloading(completed: 0, total: Self.simulatedPayloadBytes)
        return next
      }
      guard let generation else { return }
      let stepDuration: Duration =
        delay == .zero
        ? .milliseconds(5) : (delay >= .seconds(2) ? .seconds(1) : .milliseconds(450))
      let task = Task { [weak self] in
        guard let self else { return }
        let steps: UInt64 = 16
        let stepBytes = Self.simulatedPayloadBytes / steps
        for step in 1...steps {
          do {
            try await Task.sleep(for: stepDuration)
          } catch {
            return
          }
          guard
            self.publishSimulatedPrefetch(
              .downloading(completed: step * stepBytes, total: Self.simulatedPayloadBytes),
              for: generation)
          else { return }
        }
        guard self.publishSimulatedPrefetch(.verifying, for: generation) else { return }
        do {
          try await Task.sleep(for: stepDuration)
        } catch {
          return
        }
        _ = self.publishSimulatedPrefetch(.verified, for: generation)
      }
      lock.withLock {
        if prefetchGeneration == generation {
          prefetchTask = task
        } else {
          task.cancel()
        }
      }
    }

    private func publishSimulatedPrefetch(
      _ state: PayloadPrefetchState, for generation: UUID
    ) -> Bool {
      let published:
        ([@Sendable (PayloadPrefetchState) -> Void], [CheckedContinuation<Void, any Error>])? =
          lock.withLock {
            guard !cancelled, prefetchGeneration == generation else { return nil }
            currentPrefetchState = state
            let observers = Array(prefetchObservers.values)
            if state == .verified {
              prefetchTask = nil
              let waiters = Array(prefetchWaiters.values)
              prefetchWaiters.removeAll()
              return (observers, waiters)
            }
            return (observers, [])
          }
      guard let (observers, waiters) = published else { return false }
      for observer in observers {
        observer(state)
      }
      for waiter in waiters {
        waiter.resume()
      }
      return true
    }

    public func inspectRecoveryAccount() async throws -> RecoveryAccountReply? {
      guard [.skippedRecoveryAccount, .startedRecoveryAccount].contains(scenario) else {
        return nil
      }
      let target = RecoveryAccountTarget(
        volumeName: "Omarchy", systemUUID: "11111111-1111-4111-8111-111111111111",
        dataUUID: "22222222-2222-4222-8222-222222222222",
        groupUUID: "33333333-3333-4333-8333-333333333333",
        prebootUUID: "44444444-4444-4444-8444-444444444444")
      return RecoveryAccountReply(
        ticket: "simulated", target: target,
        record: scenario == .startedRecoveryAccount
          ? RecoveryAccountRecord(
            target: target, username: "omarchy-owner",
            generatedUID: "55555555-5555-4555-8555-555555555555", phase: "awaiting-ownership")
          : nil,
        accountDeferred: true)
    }

    private func tick() async throws {
      try Task.checkCancellation()
      guard !lock.withLock({ cancelled }) else { throw CancellationError() }
      if delay > .zero { try await Task.sleep(for: delay) }
      guard !lock.withLock({ cancelled }) else { throw CancellationError() }
    }

    private func dwell(for duration: Duration) async throws {
      guard delay > .zero else { return }
      let step = Duration.milliseconds(200)
      let steps = max(1, Int(duration / step))
      for _ in 0..<steps {
        try Task.checkCancellation()
        guard !lock.withLock({ cancelled }) else { throw CancellationError() }
        try await Task.sleep(for: step)
      }
      guard !lock.withLock({ cancelled }) else { throw CancellationError() }
    }

    private var shrinkDwellDuration: Duration? {
      switch scenario {
      case .apfsShrinkActive:
        delay >= .seconds(2) ? .seconds(45) : .seconds(20)
      case .apfsShrinkExtendedWaitActive, .apfsShrinkExtendedWaitQuiet:
        .seconds(45)
      default:
        nil
      }
    }

    public func inspect() async throws -> HostDisplay {
      try await tick()
      return HostDisplay(
        chipAndSpace: "Simulated Mac · 464 GB free", supported: engineSupported,
        blockingReason: scenario == .engineUnavailable ? PlainLanguage.engineUnavailable : nil,
        existingInstalls: [.existingInstall, .skippedRecoveryAccount, .startedRecoveryAccount]
          .contains(scenario)
          ? [ExistingInstallDisplay(sourceIdentifier: "Simulated disk", sizeDescription: "137 GB")]
          : [],
        unsupportedModel: scenario == .unsupported
          ? UnsupportedModelDisplay(
            deviceIdentifier: "apple,j614s", modelIdentifier: "Mac16,8",
            supportedDeviceIdentifiers: Self.simulatedCatalogDevices)
          : nil)
    }

    /// Today's channels as a Mac sees them: only edge has a Mac release. The
    /// three channel scenarios change what the test channel offers.
    public func channelAvailability() async -> [ReleaseChannel: ReleaseChannelAvailability] {
      var availability: [ReleaseChannel: ReleaseChannelAvailability] = [
        .stable: .noRelease, .rc: .noRelease, .edge: .available,
      ]
      switch scenario {
      case .noMacRelease: availability[channel] = .noRelease
      case .modelNotOnChannel:
        availability[channel] = .modelUnavailable(
          supportedDeviceIdentifiers: Self.simulatedCatalogDevices)
      case .channelUnreachable: availability[channel] = .checkFailed(.network)
      default: availability[channel] = .available
      }
      return availability
    }

    /// The 35 Macs every channel enables (scripts/supported-models.json): every
    /// M1, M2 and M3 Mac and the MacBook Neo.
    public static let simulatedCatalogDevices = [
      "apple,j274", "apple,j293", "apple,j313", "apple,j456", "apple,j457", "apple,j314s",
      "apple,j314c", "apple,j316s", "apple,j316c", "apple,j375c", "apple,j375d", "apple,j413",
      "apple,j415", "apple,j473", "apple,j493", "apple,j414s", "apple,j414c", "apple,j416s",
      "apple,j416c", "apple,j474s", "apple,j475c", "apple,j475d", "apple,j180d", "apple,j433",
      "apple,j434", "apple,j504", "apple,j613", "apple,j615", "apple,j514s", "apple,j514c",
      "apple,j514m", "apple,j516s", "apple,j516c", "apple,j516m", "apple,j700",
    ]

    private var refusedOnce: Bool {
      scenario == .spaceChanged && lock.withLock { attempts > 0 }
    }

    public func preparePlan(
      omarchyBytes: UInt64?,
      progress: @escaping @Sendable (AssetProgressUpdate) -> Void
    ) async throws -> PlanPreparationDisplay {
      progress(AssetProgressUpdate(stage: .fetchingCatalog))
      try await tick()
      switch scenario {
      case .channelUnreachable: throw InstallerReleaseConfigurationError.unexpectedHTTPStatus(404)
      case .noMacRelease: throw InstallerAssetPreparationError.noMacRelease
      case .modelNotOnChannel:
        throw InstallerAssetPreparationError.notInCatalog(
          deviceIdentifier: "apple,j614s", modelIdentifier: "Mac16,8",
          supportedDeviceIdentifiers: Self.simulatedCatalogDevices)
      case .outdatedInstaller:
        throw InstallerAssetPreparationError.installerOutdated(
          current: InstallerVersion(major: 1, minor: 0, patch: 0),
          minimum: InstallerVersion(major: 2, minor: 0, patch: 0),
          downloadURL: URL(string: "https://example.invalid/simulation")!)
      default: break
      }
      if scenario == .downloadFailure {
        throw URLError(.networkConnectionLost)
      }
      if scenario == .invalidDownload {
        throw ArtifactStageError.digestMismatch(
          expected: "simulation-expected", actual: "simulation-corrupt")
      }
      if scenario == .planFailure {
        throw InstallerAllocationRecommendationError.noEligibleCandidate
      }
      if scenario == .insufficientSpace {
        throw InstallerAllocationRecommendationError.insufficientSpace(
          requiredBytes: 40_000_000_000, availableBytes: 34_500_000_000)
      }
      // As the planner does: a macOS container already below its reserve
      // offers no space, and the shortfall adds the reserve deficit.
      if scenario == .lowReserve {
        throw InstallerAllocationRecommendationError.insufficientSpace(
          requiredBytes: 43_000_000_000, availableBytes: 0)
      }
      if [.tightDisk, .reserveColorPreview].contains(scenario) {
        let maximum: UInt64 =
          scenario == .reserveColorPreview ? 60_000_000_000 : 42_000_000_000
        let chosen = min(maximum, max(40_000_000_000, omarchyBytes ?? 40_000_000_000))
        beginSimulatedPrefetchIfNeeded()
        return .plan(
          PlanDisplay(
            diskTotalBytes: 245_000_000_000, omarchyBytes: chosen,
            bindingDigest: "simulation-tight-\(chosen)", minimumBytes: 40_000_000_000,
            maximumBytes: maximum,
            macOSFreeBeforeAllocationBytes: 80_000_000_000,
            recommendedOmarchyBytes: 77_000_000_000))
      }
      progress(AssetProgressUpdate(stage: .planning))
      try await tick()
      beginSimulatedPrefetchIfNeeded()
      let initial: UInt64 = 137_438_953_472
      let maximum: UInt64 =
        scenario == .allocationClamped && omarchyBytes != nil
        ? initial : (refusedOnce ? 133_000_000_000 : 700_000_000_000)
      let requested = min(maximum, max(80_000_000_000, omarchyBytes ?? initial))
      let unit = PinnedAsahiPlanRequest.allocationUnitBytes
      let length = scenario == .allocationAligned ? requested - requested % unit : requested
      return .plan(
        PlanDisplay(
          diskTotalBytes: scenario == .freeSpace ? 900_000_000_000 : 994_662_584_320,
          omarchyBytes: length,
          bindingDigest: "simulation-\(length)", minimumBytes: 80_000_000_000,
          maximumBytes: maximum,
          fixedMacOSBytes: scenario == .freeSpace ? 100_000_000_000 : nil))
    }

    public func approve() throws {
      if scenario == .approvalChanged { throw SimulationError.planChanged }
      lock.withLock { approved = true }
    }
    public func discardApproval() { lock.withLock { approved = false } }

    public func execute(
      operation: InstallOperationKind, authorization: MachineOwnerAuthorization,
      encryptLinuxDisk: Bool,
      journal: @escaping @Sendable (Data) -> Void
    ) async throws -> CompletionDisplay {
      _ = encryptLinuxDisk
      // The dummy authorization is deliberately never inspected or retained.
      guard hasApprovedPlan else { throw SimulationError.planChanged }
      let attempt = lock.withLock {
        attempts += 1
        return attempts
      }
      try await tick()
      if scenario == .credentialsRejected && attempt == 1 {
        throw EngineXPCSubmissionError.machineOwnerCredentialsRejected
      }
      if scenario == .spaceChanged && attempt == 1 {
        throw EngineXPCSubmissionError.engineFailed(
          EngineFailureNotice(
            reason: .approvedSpaceChanged, exitStatus: 1, diskUnchanged: true,
            summary: "omarchy_execution.ExecutionAdmissionError: approved extent changed"))
      }
      if operation == .retryRecoveryAuthorization { return completion() }
      for (index, line) in Self.journalLines.enumerated() {
        try await tick()
        journal(scenario == .degradedProgress && index == 5 ? Data("broken\n".utf8) : line)
        if index == 3, let shrinkDwellDuration {
          try await dwell(for: shrinkDwellDuration)
        }
        if index == 4 && scenario == .preparedResumeMismatch {
          throw EngineXPCSubmissionError.engineFailed(
            EngineFailureNotice(
              reason: .preparedResumeMismatch, exitStatus: 1, diskUnchanged: false,
              summary:
                "prepared resume target does not match checkpoint")
          )
        }
        if index == 5 {
          if scenario == .connectionLost { throw EngineXPCSubmissionError.connectionFailed }
          if scenario == .helperFailure {
            throw EngineXPCSubmissionError.helperRejected(domain: "Simulation", code: 1)
          }
          if scenario == .emptyReply { throw EngineXPCSubmissionError.emptyResponse }
        }
        if index == 7 && scenario == .recoveryRetry && operation == .install {
          throw EngineXPCSubmissionError.recoveryAuthorizationFailed
        }
      }
      return completion()
    }

    private func completion() -> CompletionDisplay {
      let next: InstallerNextAction =
        switch scenario {
        case .manualRecovery: .manualRecovery
        case .completed: .verifyInstalledSystem
        case .installationMedia: .attachInstallationMedia
        default: .enterRecovery
        }
      let handoff: HandoffDisplay? =
        next == .enterRecovery || next == .attachInstallationMedia
        ? HandoffDisplay(
          headline: next == .enterRecovery
            ? PlainLanguage.recoveryHeadline : PlainLanguage.mediaHeadline,
          steps: PlainLanguage.recoverySteps(for: [
            "enterOneTrueRecovery", "authenticateMachineOwner",
          ])) : nil
      return CompletionDisplay(
        nextAction: next, headline: PlainLanguage.doneHeadline,
        subheadline: PlainLanguage.nextActionMessage(next), verified: [], handoff: handoff)
    }

    public func requestShutdown() -> Bool { scenario != .shutdownFailure }

    enum SimulationError: Error { case planChanged }

    public static var journalLines: [Data] {
      LiveInstallJournalModel.lines(in: Data(syntheticJournal.utf8)).map { $0 + [0x0A] }
    }
    // Synthetic protocol records; no hardware evidence or reusable approval.
    private static let syntheticJournal = #"""
      {"payload":{"device_identifier":"apple,j314s","support":"supported"},"schema_version":1,"sequence":1,"type":"inspection"}
      {"payload":{"candidates":[{"kind":"resize","length_bytes":994662584320,"minimum_container_bytes":201113731072,"minimum_install_bytes":76562825216,"offset_bytes":524312576,"source_identifier":"disk0s2"}],"layout_digest":"sha256:45772bb3571562eea859a31406a494f4e1dcfc85928097af5e78e880ce94f7f0","system_store_identifier":"disk0"},"schema_version":1,"sequence":2,"type":"inventory"}
      {"payload":{"candidate_kind":"resize","device_identifier":"apple,j314s","engine_digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","engine_version":"simulation","layout_digest":"sha256:45772bb3571562eea859a31406a494f4e1dcfc85928097af5e78e880ce94f7f0","length_bytes":137438953472,"metadata_digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","offset_bytes":857747943424,"payload_digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","plan_digest":"5aa8b12b40e4ad60d9ca4156f3a946bcf1f8e5f491185f40cff4f43b8d29272a","required_human_steps":["enterOneTrueRecovery","authenticateMachineOwner"],"source_identifier":"disk0s2","store_identifier":"disk0"},"schema_version":1,"sequence":3,"type":"plan"}
      {"payload":{"name":"apfs_preparation_started","plan_digest":"5aa8b12b40e4ad60d9ca4156f3a946bcf1f8e5f491185f40cff4f43b8d29272a"},"schema_version":1,"sequence":4,"type":"event"}
      {"payload":{"evidence_digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","identifier":"apfs-target-prepared","phase":"apfs_preparation","plan_digest":"5aa8b12b40e4ad60d9ca4156f3a946bcf1f8e5f491185f40cff4f43b8d29272a"},"schema_version":1,"sequence":5,"type":"checkpoint"}
      {"payload":{"name":"stub_and_esp_started","plan_digest":"5aa8b12b40e4ad60d9ca4156f3a946bcf1f8e5f491185f40cff4f43b8d29272a"},"schema_version":1,"sequence":6,"type":"event"}
      {"payload":{"evidence_digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","identifier":"stub-and-esp-installed","phase":"stub_and_esp","plan_digest":"5aa8b12b40e4ad60d9ca4156f3a946bcf1f8e5f491185f40cff4f43b8d29272a"},"schema_version":1,"sequence":7,"type":"checkpoint"}
      {"payload":{"name":"recovery_handoff_started","plan_digest":"5aa8b12b40e4ad60d9ca4156f3a946bcf1f8e5f491185f40cff4f43b8d29272a"},"schema_version":1,"sequence":8,"type":"event"}
      {"payload":{"evidence_digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","identifier":"recovery-handoff-prepared","phase":"awaiting_recovery","plan_digest":"5aa8b12b40e4ad60d9ca4156f3a946bcf1f8e5f491185f40cff4f43b8d29272a"},"schema_version":1,"sequence":9,"type":"checkpoint"}
      {"payload":{"outcome":"awaiting_recovery","plan_digest":"5aa8b12b40e4ad60d9ca4156f3a946bcf1f8e5f491185f40cff4f43b8d29272a"},"schema_version":1,"sequence":10,"type":"completion"}
      """#
  }
#endif
