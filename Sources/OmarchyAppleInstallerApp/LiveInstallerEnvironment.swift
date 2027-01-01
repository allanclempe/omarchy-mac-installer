import AppKit
import Foundation
import OmarchyAppleInstallerTrustCore
import OmarchyInstallerUXCore

/// The real installer environment.
///
/// It owns the trust objects the screens must never see — the host inspection,
/// the engine transcripts, the prepared plan, the review, the approval, and the
/// release configuration — and hands the UI only render-only display models.
/// Approval is always rebuilt from the retained review, never from a display
/// model, and no credential is ever stored here.
final class LiveInstallerEnvironment: InstallerEnvironment, @unchecked Sendable {
  private let lock = NSLock()
  private var hostInspection: AppleSiliconHostInspection?
  private var plannedVolumeName: String?
  private var storageTopology: StorageTopology?
  private var storageInstallRecognition: StorageInstallRecognition?
  private var engineInspection: ValidatedEngineTranscript?
  private var engineInspectionTranscript: Data?
  private var engineInspectionFailure: String?
  private var planReview: InstallerPlanReview?
  private var preparedPlan: PreparedInstallerPlanExecution?
  private var planApproval: CandidateBoundPlanApproval?
  private var reusableAssets: PreparedInstallerAssets?
  private var releaseConfiguration: InstallerReleaseConfiguration?
  private let buildProfile = InstallerBuildProfile.current
  private var selectedLane = ReleaseChannel.stable.rawValue
  private let prefetch = PayloadPrefetchOrchestrator()
  private var plannedPayload: StagedInstallerArtifact?

  private func accountClient() throws -> AuthenticatedEngineXPCSubmitter {
    let configuration = try InstallerReleaseConfigurationLocator().loadFromMainBundle()
    return try AuthenticatedEngineXPCSubmitter(
      machServiceName: configuration.helperMachServiceName,
      helperCodeSigningRequirement: configuration.helperCodeSigningRequirement)
  }

  func inspectRecoveryAccount() async throws -> RecoveryAccountReply? {
    guard refreshHelperStatus().isReady else { return nil }
    // Never wake a stopped incompatible helper during this optional startup
    // check (including package-managed builds whose older helper may predate
    // `removalFinalization`).
    let observation = await StartupHelperWorkProbe(
      submitter: InstallerHelperSetup.submitter
    ).observeDetailed()
    guard !StartupHelperWorkProbe.shouldSkipOptionalRecoveryLookup(observation: observation) else {
      return nil
    }
    // A helper another build installed refuses this app until helper setup
    // replaces it; until then it has no installation to report.
    guard await probeHelperStatus().isCurrent else { return nil }
    let reply = try await accountClient().recoveryAccount(action: "inspect")
    return reply.target == nil ? nil : reply
  }

  func prepareRecoveryHandoff(ticket: String) async throws -> RecoveryAccountReply {
    try await accountClient().recoveryAccount(action: "handoff", ticket: ticket)
  }

  func openStartupDisk() -> Bool {
    NSWorkspace.shared.open(
      URL(fileURLWithPath: "/System/Library/PreferencePanes/StartupDisk.prefPane"))
  }

  var payloadPrefetchRequired: Bool { true }

  var payloadPrefetchState: PayloadPrefetchState {
    prefetch.currentState()
  }
  // MARK: Fail-closed gates

  var installationBlocked: Bool {
    lock.withLock {
      guard let hostInspection else {
        return true
      }
      if case .blocked = hostInspection.eligibility {
        return true
      }
      return false
    }
  }

  var engineSupported: Bool {
    lock.withLock { engineInspection?.support == .supported }
  }

  var hasApprovedPlan: Bool {
    lock.withLock {
      preparedPlan != nil && planApproval != nil && releaseConfiguration != nil
    }
  }

  var helperStatus: HelperDisplay {
    InstallerHelperSetup.display
  }

  // MARK: Inspection

  func inspect() async throws -> HostDisplay {
    final class CapturedInspectionState: @unchecked Sendable {
      private let lock = NSLock()
      private var topology: StorageTopology?
      private var recognition: StorageInstallRecognition?
      func store(topology: StorageTopology) { lock.withLock { self.topology = topology } }
      func store(recognition: StorageInstallRecognition) {
        lock.withLock { self.recognition = recognition }
      }
      func load() -> (StorageTopology?, StorageInstallRecognition?) {
        lock.withLock { (topology, recognition) }
      }
    }
    let capturedState = CapturedInspectionState()
    let gate = HostInspectionGate.native(
      observeHelperWorkDetailed: {
        await StartupHelperWorkProbe(submitter: InstallerHelperSetup.submitter).observeDetailed()
      },
      detectActiveResize: {
        await Task.detached(priority: .userInitiated) {
          ActiveAPFSResizeDetector().detect()
        }.value
      },
      onTopologyCaptured: { topology in
        capturedState.store(topology: topology)
      },
      onRecognitionCaptured: { recognition in
        capturedState.store(recognition: recognition)
      },
      fallbackInspectEngine: { _ in
        let result = try await EngineInspectionRunner().inspect()
        return HostInspectionGate.EngineInspectionOutput(
          validated: result.validated,
          transcript: result.transcript
        )
      }
    )

    let outcome: HostInspectionGateOutcome
    do {
      outcome = try await gate.run(
        engineUnavailableMessage: PlainLanguage.engineUnavailable,
        engineIdentityMismatchMessage: PlainLanguage.engineIdentityMismatch
      )
    } catch {
      if let notice = NativeInstallPlanner.engineFailureNotice(for: error) {
        throw EngineXPCSubmissionError.engineFailed(notice)
      }
      throw error
    }

    switch outcome {
    case .activeWork(let helperWorking, let activeResize):
      resetInspectionState()
      let targetKind: ActiveResizeTargetKind
      if let store = activeResize?.storeIdentifier {
        targetKind = await Task.detached(priority: .userInitiated) {
          ResizeActivityMonitor.classifyTarget(store)
        }.value
      } else {
        targetKind = .unknown
      }
      return HostDisplay(
        chipAndSpace: "",
        supported: false,
        activeWork: ActiveWorkDisplay(
          helperWorking: helperWorking,
          activeResizePID: activeResize?.pid,
          activeResizeStartTime: activeResize?.startTime,
          activeResizeStoreIdentifier: activeResize?.storeIdentifier,
          activeResizeTarget: targetKind
        )
      )

    case .helperWorkUnknown(let reason):
      resetInspectionState()
      return HostDisplay(
        chipAndSpace: "",
        supported: false,
        workStateUnknown: true,
        workStateUnknownReason: reason
      )

    case .trappedContainer(let host, let topology, _, let canRecoverViaRemoval):
      let (probedTopology, capturedRecognition) = capturedState.load()
      resetInspectionState(
        host: host,
        topology: probedTopology,
        recognition: capturedRecognition
      )
      let chipAndFreeSpace =
        "\(host.identity.chip) · \(PlainLanguage.bytes(host.storage.containerFreeBytes)) free"
      let displayTopology: TrappedContainerTopology
      switch topology {
      case .directToRecovery:
        displayTopology = .directToRecovery
      case .middlePartitionsPresent:
        displayTopology = .middlePartitionsPresent
      case .unexpectedLayout:
        displayTopology = .unexpectedLayout
      case .unreadable:
        displayTopology = .unreadable
      }
      let notchBlockedByLowFreeSpace =
        !canRecoverViaRemoval
        && HostInspectionGate.trappedNotchBlockedByLowFreeSpace(
          partitionSize: host.storage.physicalStoreSizeBytes,
          containerCeiling: host.storage.containerCeilingBytes,
          containerFreeBytes: host.storage.containerFreeBytes
        )
      return HostDisplay(
        chipAndSpace: chipAndFreeSpace,
        chipAndFreeSpace: chipAndFreeSpace,
        supported: false,
        trappedContainer: TrappedContainerDisplay(
          containerBytes: host.storage.containerCeilingBytes,
          partitionBytes: host.storage.physicalStoreSizeBytes,
          trappedBytes: host.storage.trappedContainerBytes,
          containerFreeBytes: host.storage.containerFreeBytes,
          notchBlockedByLowFreeSpace: notchBlockedByLowFreeSpace,
          physicalStoreIdentifier: host.storage.physicalStoreIdentifier,
          canRecoverViaRemoval: canRecoverViaRemoval,
          topology: displayTopology
        ),
        powerButtonGuide: MacPowerButtonGuide(
          deviceIdentifier: host.identity.deviceIdentifier, modelIdentifier: host.identity.model)
      )

    case .inspected(let host, let engine, let transcript, let engineFailure):
      let (probedTopology, capturedRecognition) = capturedState.load()
      let effectiveRecognition = capturedRecognition ?? probedTopology?.recognizeForInstall()
      resetInspectionState(
        host: host,
        topology: probedTopology,
        recognition: effectiveRecognition,
        engine: engine,
        transcript: transcript,
        engineFailure: engineFailure
      )

      var unsupportedModel: UnsupportedModelDisplay?
      let modelRefused = engine?.support == .unsupported
      if modelRefused {
        unsupportedModel = UnsupportedModelDisplay(
          deviceIdentifier: host.identity.deviceIdentifier,
          modelIdentifier: host.identity.model,
          supportedDeviceIdentifiers: await supportedDeviceIdentifiers()
        )
      }

      return Self.display(
        host: host, topology: probedTopology, recognition: effectiveRecognition,
        engine: engine, engineFailure: engineFailure,
        unsupportedModel: unsupportedModel)
    }
  }

  private func resetInspectionState(
    host: AppleSiliconHostInspection? = nil,
    topology: StorageTopology? = nil,
    recognition: StorageInstallRecognition? = nil,
    engine: ValidatedEngineTranscript? = nil,
    transcript: Data? = nil,
    engineFailure: String? = nil
  ) {
    lock.withLock {
      hostInspection = host
      plannedVolumeName = nil
      storageTopology = topology
      storageInstallRecognition = recognition
      engineInspection = engine
      engineInspectionTranscript = transcript
      engineInspectionFailure = engineFailure
      planReview = nil
      preparedPlan = nil
      planApproval = nil
      reusableAssets = nil
      releaseConfiguration = nil
    }
    cancelPayloadPrefetch()
  }

  /// The signed catalog's model list for the unsupported-Mac message. Any
  /// failure (offline, unsigned, rolled back) just leaves the list out.
  private func supportedDeviceIdentifiers() async -> [String]? {
    guard let configuration = try? InstallerReleaseConfigurationLocator().loadFromMainBundle(),
      let workspace = try? installerWorkspace()
    else {
      return nil
    }
    let channel = ReleaseChannelPreference().resolve(configuration: configuration)
    let validationTime = Date()
    // Unreadable or unsafe rollback state shows no list rather than skipping
    // the rollback check.
    let previouslyAccepted: AcceptedCatalogIdentity?
    do {
      previouslyAccepted = try AcceptedCatalogIdentityStore.resolveStoreForRelease(
        directory: workspace.state,
        configuration: configuration,
        channel: channel,
        validationTime: validationTime
      ).load()
    } catch {
      return nil
    }
    return try? await InstallerReleaseAssetCoordinator().supportedDeviceIdentifiers(
      configuration: configuration,
      channel: channel,
      validationTime: validationTime,
      previouslyAcceptedCatalog: previouslyAccepted
    )
  }

  /// Every channel's catalog, checked side by side for this Mac. A channel
  /// whose rollback state cannot be read counts as unverifiable rather than
  /// skipping the rollback check.
  func channelAvailability() async -> [ReleaseChannel: ReleaseChannelAvailability] {
    guard let host = lock.withLock({ hostInspection }) else { return [:] }
    let deviceIdentifier = host.identity.deviceIdentifier
    let everyChannelFailed = { (error: any Error) in
      Dictionary(
        uniqueKeysWithValues: ReleaseChannel.allCases.map {
          ($0, ReleaseChannelAvailability(checkError: error))
        })
    }
    let configuration: InstallerReleaseConfiguration
    do {
      configuration = try InstallerReleaseConfigurationLocator().loadFromMainBundle()
    } catch {
      return everyChannelFailed(error)
    }
    // A sealed catalog answers for every channel alike, so it says nothing
    // about what each channel offers.
    guard configuration.sealedCatalogDocuments == nil else { return [:] }
    let stateDirectory: URL
    do {
      stateDirectory = try installerWorkspace().state
    } catch {
      return everyChannelFailed(error)
    }
    let installerVersion = InstallerVersion.current()
    let installerVersionPolicy = buildProfile.installerVersionPolicy()
    return await withTaskGroup(
      of: (ReleaseChannel, ReleaseChannelAvailability).self
    ) { group in
      for channel in ReleaseChannel.allCases {
        group.addTask {
          let previouslyAccepted: AcceptedCatalogIdentity?
          do {
            previouslyAccepted = try AcceptedCatalogIdentityStore(
              directory: stateDirectory,
              channel: channel
            ).load()
          } catch {
            return (channel, ReleaseChannelAvailability(checkError: error))
          }
          return (
            channel,
            await InstallerReleaseAssetCoordinator().availability(
              configuration: configuration,
              channel: channel,
              deviceIdentifier: deviceIdentifier,
              validationTime: Date(),
              previouslyAcceptedCatalog: previouslyAccepted,
              installerVersion: installerVersion,
              installerVersionPolicy: installerVersionPolicy
            )
          )
        }
      }
      var result = [ReleaseChannel: ReleaseChannelAvailability]()
      for await (channel, availability) in group {
        result[channel] = availability
      }
      return result
    }
  }

  // MARK: Plan preparation

  func preparePlan(
    omarchyBytes: UInt64?,
    progress: @escaping @Sendable (AssetProgressUpdate) -> Void
  ) async throws -> PlanPreparationDisplay {
    let (host, hasTranscript) = lock.withLock {
      let retained = (hostInspection, engineInspectionTranscript != nil)
      planReview = nil
      preparedPlan = nil
      planApproval = nil
      releaseConfiguration = nil
      return retained
    }

    guard let host, hasTranscript else {
      throw InstallerAppError.inspectionRequired
    }

    progress(AssetProgressUpdate(stage: .fetchingCatalog))

    let configuration = try InstallerReleaseConfigurationLocator()
      .loadFromMainBundle()
    let workspace = try installerWorkspace()
    let channel = ReleaseChannelPreference().resolve(configuration: configuration)
    let validationTime = Date()
    let catalogStore = try AcceptedCatalogIdentityStore.resolveStoreForRelease(
      directory: workspace.state,
      configuration: configuration,
      channel: channel,
      validationTime: validationTime
    )
    let previouslyAcceptedCatalog = try catalogStore.load()

    let collector = StagingProgressCollector(publish: progress)
    let release = try await InstallerReleaseAssetCoordinator()
      .prepareRelease(
        InstallerReleasePreparationRequest(
          host: host,
          configuration: configuration,
          channel: channel,
          validationTime: validationTime,
          previouslyAcceptedCatalog: previouslyAcceptedCatalog,
          installerVersion: InstallerVersion.current(),
          installerVersionPolicy: buildProfile.installerVersionPolicy(),
          stagingDirectory: workspace.staging
        ),
        progress: { event in
          collector.record(event)
        },
        previouslyPrepared: lock.withLock { reusableAssets },
        includePayload: false,
        onCatalogValidated: { try catalogStore.store($0) }
      )
    lock.withLock {
      reusableAssets = release.assets
      selectedLane = channel.rawValue
    }
    // The payload is pinned by the verified catalog and does not depend on the
    // plan, so it downloads while the engine checks the Mac and the owner picks
    // a size. The session cancels it if this preparation fails.
    beginPayloadPrefetch(release.assets.payload)

    progress(
      AssetProgressUpdate(stage: .inspectingEngine, rows: collector.rows())
    )

    // Sampled before native storage inspection reads free space, so a download
    // that moves on during inspection only makes the reserve more cautious.
    let payloadBytesOnDisk = prefetch.bytesOnDisk(for: release.assets.payload)
    let planningReserve = release.assets.planningReserveBytes(
      payloadBytesOnDisk: payloadBytesOnDisk)
    let freshTopology: StorageTopology
    do {
      freshTopology = try await Task.detached(priority: .userInitiated) {
        try StorageTopologyProbe().probe()
      }.value
    } catch {
      if let notice = NativeInstallPlanner.engineFailureNotice(for: error) {
        throw EngineXPCSubmissionError.engineFailed(notice)
      }
      throw error
    }
    let freshHost = try await Task.detached(priority: .userInitiated) {
      try AppleSiliconHostInspector().inspect(using: freshTopology)
    }.value
    guard freshHost.identity == host.identity else { throw InstallerAppError.hostChanged }
    if freshHost.storage.trappedContainerBytes > 0 {
      throw InstallerPlanPreparationError.trappedMacOSContainer(
        partitionSizeBytes: freshHost.storage.physicalStoreSizeBytes,
        containerCeilingBytes: freshHost.storage.containerCeilingBytes
      )
    }
    let signedInspection: EngineInspectionResult
    let planCoordinator: InstallerPlanPreparationCoordinator
    let effectiveRecognition: StorageInstallRecognition
    let activeTopology: StorageTopology
    if release.assets.repairManifest != nil {
      let stagedEngine = release.assets.engine
      let archive = try PinnedAsahiEngineArchive(
        fileURL: stagedEngine.fileURL,
        expectedDigest: stagedEngine.artifact.expectedDigest,
        expectedSizeBytes: stagedEngine.artifact.expectedSizeBytes
      )
      signedInspection = try await EngineInspectionRunner().inspect(archive)
      planCoordinator = InstallerPlanPreparationCoordinator(
        planner: PinnedAsahiEngineExecutor()
      )
      effectiveRecognition = freshTopology.recognizeForInstall()
      activeTopology = freshTopology
    } else {
      let firmware = try await Task.detached(priority: .userInitiated) {
        try IOKitHostFirmwareReader().read()
      }.value
      let metadata = try InstallerPayloadMetadata.load(from: release.assets.metadata.fileURL)
      lock.withLock { plannedVolumeName = metadata.defaultOSName }
      let signedHardwareProfile = release.assets.resolvedHardwareProfile
      let topologyRecognition = freshTopology.recognizeForInstall(osLabel: metadata.defaultOSName)
      let refusalTargets = Self.existingInstalls(
        in: nil,
        recognition: topologyRecognition,
        includeIncompleteRemnants: true
      )
      if !refusalTargets.isEmpty {
        return .existingInstallChoice(
          refusalTargets,
          removable: freshTopology.removalCanAcceptIncompleteLayout
        )
      }
      do {
        signedInspection = try EngineInspectionRunner().inspectNative(
          topology: freshTopology,
          firmware: firmware,
          metadata: metadata,
          signedHardwareProfile: signedHardwareProfile,
          requireFirmwareEligibility: true
        )
        planCoordinator = InstallerPlanPreparationCoordinator(
          nativePlanner: NativeInstallPlanner(signedHardwareProfile: signedHardwareProfile)
        )
        effectiveRecognition = signedInspection.recognition ?? topologyRecognition
        activeTopology = freshTopology
      } catch NativePlanningError.unverifiedUnmountedOSContainer {
        // Explicit fallback to the staged catalog Python engine ONLY when an
        // unmounted non-booted APFS OS container requires root/mount inspection
        // in `osenum.py`, and ONLY when all inventory-affecting metadata fields
        // match bundled `installer_data.json` so Python `inspect` cannot drift
        // from execution's `layout_digest`.
        do {
          try Self.validatePythonFallbackMetadataParity(
            firmware: firmware,
            stagedMetadata: metadata,
            signedHardwareProfile: signedHardwareProfile
          )
          let stagedEngine = release.assets.engine
          let archive = try PinnedAsahiEngineArchive(
            fileURL: stagedEngine.fileURL,
            expectedDigest: stagedEngine.artifact.expectedDigest,
            expectedSizeBytes: stagedEngine.artifact.expectedSizeBytes
          )
          signedInspection = try await EngineInspectionRunner().inspect(archive)
          // Re-probe immediately after Python fallback mounted secondary OS
          // volumes: if any volume is now root-only (`EACCES`/`EPERM`) or still
          // unverified, fail closed so unprivileged `PermissionError` inside
          // Python cannot produce a drifting `layout_digest`.
          let postFallbackTopology = try await Task.detached(priority: .userInitiated) {
            try StorageTopologyProbe().probe()
          }.value
          try NativeInstallPlanner.validatePostFallbackTopology(
            postFallbackTopology,
            inventory: signedInspection.validated.inventory
          )
          activeTopology = postFallbackTopology
          planCoordinator = InstallerPlanPreparationCoordinator(
            planner: PinnedAsahiEngineExecutor()
          )
          effectiveRecognition = postFallbackTopology.recognizeForInstall(
            osLabel: metadata.defaultOSName
          )
        } catch {
          if let notice = NativeInstallPlanner.engineFailureNotice(for: error) {
            throw EngineXPCSubmissionError.engineFailed(notice)
          }
          throw error
        }
      } catch NativePlanningError.trappedMacOSContainer(let partition, let ceiling) {
        throw InstallerPlanPreparationError.trappedMacOSContainer(
          partitionSizeBytes: partition,
          containerCeilingBytes: ceiling
        )
      } catch NativePlanningError.unsupportedDevice(let identifier) {
        throw InstallerPlanPreparationError.unsupportedDevice(identifier)
      } catch {
        if let notice = NativeInstallPlanner.engineFailureNotice(for: error) {
          throw EngineXPCSubmissionError.engineFailed(notice)
        }
        throw error
      }
    }
    guard
      signedInspection.validated.deviceIdentifier
        == host.identity.deviceIdentifier,
      signedInspection.validated.support == .supported,
      let inventory = signedInspection.validated.inventory
    else {
      throw InstallerPlanPreparationError.unsupportedDevice(
        host.identity.deviceIdentifier
      )
    }

    progress(AssetProgressUpdate(stage: .planning, rows: collector.rows()))

    // Existing installs and incomplete Omarchy remnants are never replaced or
    // joined: report them and let the session refuse with Remove Omarchy guidance.
    let existing = Self.existingInstalls(
      in: signedInspection.validated,
      recognition: effectiveRecognition,
      includeIncompleteRemnants: true
    )
    if !existing.isEmpty {
      return .existingInstallChoice(
        existing,
        removable: activeTopology.removalCanAcceptIncompleteLayout
      )
    }
    let noGuardFloors: [String: UInt64]
    do {
      noGuardFloors = try NativeInstallPlanner().perContainerNoGuardAdditionalFloors(
        for: activeTopology,
        inventory: inventory
      )
    } catch {
      if let notice = NativeInstallPlanner.engineFailureNotice(for: error) {
        throw EngineXPCSubmissionError.engineFailed(notice)
      }
      throw error
    }
    let recommendation = try InstallerAllocationRecommendation(
      inventory: inventory,
      targetBytes: omarchyBytes ?? InstallerAllocationRecommendation.balancedTargetBytes,
      reservedBytes: planningReserve,
      additionalMinimumContainerBytesBySource: noGuardFloors,
      snapshotConstraint: {
        APFSSnapshotInspector().constraint(in: activeTopology)
      }
    )
    let candidate = recommendation.candidate
    let requestedLengthBytes = recommendation.requestedLengthBytes

    let prepared =
      try await planCoordinator
      .prepareExecution(
        InstallerPlanPreparationRequest(
          host: freshHost,
          release: release,
          configuration: configuration,
          inspectionTranscript: signedInspection.transcript,
          candidate: candidate,
          requestedLengthBytes: requestedLengthBytes,
          validationTime: validationTime,
          previouslyAcceptedCatalog: previouslyAcceptedCatalog,
          scratchDirectory: workspace.scratch
        )
      )

    lock.withLock {
      storageTopology = activeTopology
      storageInstallRecognition = effectiveRecognition
      preparedPlan = prepared
      planReview = prepared.review
      releaseConfiguration = configuration
    }

    return .plan(
      Self.planDisplay(
        review: prepared.review, host: freshHost, recommendation: recommendation,
        reservedBytes: planningReserve
      ))
  }

  // MARK: Approval

  /// The confirmation is rebuilt field by field from the retained review — the
  /// same values the Exact plan panel rendered — and `approve(confirming:)`
  /// re-checks every one of them.
  func approve() throws {
    let review = lock.withLock { planReview }

    guard let review else {
      throw InstallerAppError.approvalUnavailable
    }
    let confirmation = InstallerOwnerPlanConfirmation(
      bindingDigest: review.identity.bindingDigest,
      planDigest: review.plan.planDigest,
      deviceIdentifier: review.plan.deviceIdentifier,
      storeIdentifier: review.plan.storeIdentifier,
      sourceIdentifier: review.plan.sourceIdentifier,
      offsetBytes: review.plan.offsetBytes,
      lengthBytes: review.plan.lengthBytes,
      requiredHumanSteps: review.plan.requiredHumanSteps
    )
    do {
      let approval = try review.approve(confirming: confirmation)
      lock.withLock { planApproval = approval }
    } catch {
      lock.withLock { planApproval = nil }
      throw error
    }
  }

  func discardApproval() {
    lock.withLock { planApproval = nil }
  }

  // MARK: Helper

  func refreshHelperStatus() -> HelperDisplay {
    helperStatus
  }

  func probeHelperStatus() async -> HelperDisplay {
    let observation = await StartupHelperWorkProbe(
      submitter: InstallerHelperSetup.submitter
    ).observeDetailed()
    if let passive = StartupHelperWorkProbe.passiveHelperStatus(
      observation: observation,
      canInstall: InstallerHelperSetup.canInstall
    ) {
      return HelperDisplay(status: passive, canInstall: InstallerHelperSetup.canInstall)
    }
    return await InstallerHelperSetup.probeDisplay()
  }

  func ensureHelper(
    _ authorization: MachineOwnerAuthorization, reenablingSwitchedOff: Bool
  ) async throws {
    try await InstallerHelperSetup.ensure(
      authorization, reenablingSwitchedOff: reenablingSwitchedOff)
  }

  // MARK: Shutdown

  /// The graceful route: the same Apple Event the Apple menu sends. Apps with
  /// unsaved work can still object, and nothing here needs the privileged
  /// helper.
  func requestShutdown() -> Bool {
    let target = NSAppleEventDescriptor(
      bundleIdentifier: "com.apple.loginwindow"
    )
    let event = NSAppleEventDescriptor(
      eventClass: AEEventClass(kCoreEventClass),
      eventID: AEEventID(kAEShutDown),
      targetDescriptor: target,
      returnID: AEReturnID(kAutoGenerateReturnID),
      transactionID: AETransactionID(kAnyTransactionID)
    )
    do {
      _ = try event.sendEvent(options: [.noReply], timeout: 3)
      return true
    } catch {
      return false
    }
  }

  func cancelPayloadPrefetch() {
    lock.withLock { plannedPayload = nil }
    prefetch.cancel()
  }

  func restartPayloadPrefetch() {
    guard let payload = lock.withLock({ plannedPayload }) else { return }
    // A failed or cancelled download of the same digest starts afresh; a
    // running one is left alone.
    prefetch.begin(payload: payload)
  }

  func prefetchPayload(
    progress: @escaping @Sendable (PayloadPrefetchState) -> Void
  ) async throws {
    try await prefetch.waitUntilVerified(progress: progress)
  }

  func waitUntilPayloadVerified() async throws {
    try await prefetch.waitUntilVerified(progress: { _ in })
  }

  private func beginPayloadPrefetch(_ payload: StagedInstallerArtifact) {
    lock.withLock { plannedPayload = payload }
    prefetch.begin(payload: payload)
  }

  private func recordInstallConf(
    configuration: InstallerReleaseConfiguration,
    plan: ValidatedEnginePlan,
    authorization: MachineOwnerAuthorization,
    encrypt: Bool
  ) async -> InstallConfHandoff {
    let lane = lock.withLock { selectedLane }
    guard let conf = try? InstallConf(encrypt: encrypt, lane: lane) else {
      return .notRecorded
    }
    do {
      let submitter = try AuthenticatedEngineXPCSubmitter(
        machServiceName: configuration.helperMachServiceName,
        helperCodeSigningRequirement: configuration.helperCodeSigningRequirement
      )
      let helper = AuthorizedInstallConfESPHelper(
        submitter: submitter,
        authorization: authorization
      )
      return await InstallConfESPWriter(helper: helper).record(
        conf,
        storeIdentifier: plan.storeIdentifier,
        offsetBytes: plan.offsetBytes,
        lengthBytes: plan.lengthBytes
      )
    } catch {
      return .notRecorded
    }
  }

  // MARK: Execution

  func execute(
    operation: InstallOperationKind,
    authorization: MachineOwnerAuthorization,
    encryptLinuxDisk: Bool,
    journal: @escaping @Sendable (Data) -> Void
  ) async throws -> CompletionDisplay {
    try await runExecution(
      operation: operation,
      authorization: authorization,
      encryptLinuxDisk: encryptLinuxDisk,
      onChunk: { chunk, _ in journal(chunk) }
    )
  }

  func execute(
    operation: InstallOperationKind,
    authorization: MachineOwnerAuthorization,
    encryptLinuxDisk: Bool,
    journalUpdate: @escaping @Sendable (LiveInstallJournalUpdate) -> Void
  ) async throws -> CompletionDisplay {
    try await runExecution(
      operation: operation,
      authorization: authorization,
      encryptLinuxDisk: encryptLinuxDisk,
      onChunk: { _, update in journalUpdate(update) }
    )
  }

  private func runExecution(
    operation: InstallOperationKind,
    authorization: MachineOwnerAuthorization,
    encryptLinuxDisk: Bool,
    onChunk: @escaping @Sendable (Data, LiveInstallJournalUpdate) -> Void
  ) async throws -> CompletionDisplay {
    guard buildProfile.allowsEncryption || !encryptLinuxDisk else {
      throw InstallerPreSubmissionFailure(
        NSError(
          domain: "OmarchyPrivateTest", code: 1,
          userInfo: [
            NSLocalizedDescriptionKey: "This private M3 test supports plain installation only."
          ]
        ))
    }
    let executionStarted = ProcessInfo.processInfo.systemUptime
    let (prepared, approval, configuration, host) = lock.withLock {
      (preparedPlan, planApproval, releaseConfiguration, hostInspection)
    }

    guard let prepared, let approval, let configuration, let host else {
      throw InstallerPreSubmissionFailure(InstallerAppError.approvalUnavailable)
    }

    // Re-inspection identity match: the Mac that is about to be written to
    // must still be the Mac the plan was bound to.
    let handoffDirectory: URL
    do {
      let currentHost = try AppleSiliconHostInspector().inspect()
      guard currentHost.identity.deviceIdentifier == host.identity.deviceIdentifier else {
        throw InstallerAppError.hostChanged
      }
      handoffDirectory = try installerWorkspace().handoff
    } catch {
      throw InstallerPreSubmissionFailure(error)
    }

    // Verify OpenDirectory credentials AND live APFS VolumeOwner + Preboot
    // `AdminUserRecoveryInfo.plist` authorization before sending the handoff
    // to the privileged helper, preserving Apple's distinction between local
    // `admin` membership and APFS volume ownership.
    try await Task.detached(priority: .userInitiated) {
      try Self.authorizeMachineOwner(authorization, operation: operation)
    }.value

    let coordinator = InstallerExecutionCoordinator()
    let journalStream = LiveInstallJournalStream()
    let trackedJournal: @Sendable (Data) -> Void = { chunk in
      let update = journalStream.consume(chunk)
      onChunk(chunk, update)
    }
    let trackedTypedProgress: @Sendable (TypedHelperProgressEvent) -> Void = { _ in
      // Strictly advisory typed progress events (helper lifecycle phases,
      // journal resets, and error notices). Durable root-owned journals and
      // the authoritative XPC reply remain the sole source of truth.
    }
    let progress: InstallerExecutionProgress
    do {
      switch operation {
      case .install:
        progress = try await coordinator.execute(
          prepared,
          approval: approval,
          configuration: configuration,
          handoffDirectory: handoffDirectory,
          machineOwnerAuthorization: authorization,
          journalProgress: trackedJournal,
          typedProgress: trackedTypedProgress
        )
      case .retryRecoveryAuthorization:
        progress = try await coordinator.retryRecoveryAuthorization(
          prepared,
          approval: approval,
          configuration: configuration,
          handoffDirectory: handoffDirectory,
          machineOwnerAuthorization: authorization,
          journalProgress: trackedJournal,
          typedProgress: trackedTypedProgress
        )
      }
    } catch let EngineXPCSubmissionError.engineFailed(notice) {
      EngineFailureUserLog.write(notice, operation: String(describing: operation))
      throw EngineXPCSubmissionError.engineFailed(notice)
    }
    var installConf: InstallConfHandoff = .recorded
    let handoffOperation: EngineHandoffOperation =
      operation == .retryRecoveryAuthorization ? .retryRecoveryAuthorization : .install
    if InstallConfRecordPolicy.shouldRecord(
      operation: handoffOperation, nextAction: progress.nextAction)
    {
      installConf = await recordInstallConf(
        configuration: configuration,
        plan: prepared.review.plan,
        authorization: authorization,
        encrypt: encryptLinuxDisk
      )
      if operation == .install {
        let elapsed = ProcessInfo.processInfo.systemUptime - executionStarted
        let nonShrinkSeconds = max(0, elapsed - journalStream.totalShrinkSeconds)
        InstallationTimingHistory.recordCompleted(seconds: nonShrinkSeconds)
      }
    }
    let volumeName = lock.withLock { plannedVolumeName ?? "Omarchy" }
    return Self.completionDisplay(
      progress,
      installConf: installConf,
      volumeName: volumeName
    )
  }

  static func authorizeMachineOwner(
    _ authorization: MachineOwnerAuthorization,
    operation: InstallOperationKind,
    authorizer: OwnerIdentityAuthorizer = OwnerIdentityAuthorizer()
  ) throws {
    let identityOperation: OwnerIdentityOperation =
      operation == .retryRecoveryAuthorization
      ? .liveRecoveryBootstrap()
      : .liveInstallExecution()
    do {
      _ = try authorizer.authorize(authorization, for: identityOperation)
    } catch let error as OwnerIdentityError {
      switch error {
      case .credentialsRejected, .invalidUsername, .absentFromPrebootAdminMetadata,
        .notAPFSVolumeOwner:
        throw EngineXPCSubmissionError.machineOwnerCredentialsRejected
      default:
        throw InstallerPreSubmissionFailure(error)
      }
    } catch {
      throw InstallerPreSubmissionFailure(error)
    }
  }

  // MARK: Display mapping

  static func display(
    host: AppleSiliconHostInspection,
    topology: StorageTopology?,
    recognition: StorageInstallRecognition?,
    engine: ValidatedEngineTranscript?,
    engineFailure: String?,
    unsupportedModel: UnsupportedModelDisplay?
  ) -> HostDisplay {
    let blocked: Bool
    if case .blocked = host.eligibility {
      blocked = true
    } else {
      blocked = false
    }

    let effectiveRecognition = recognition ?? topology?.recognizeForInstall()
    let removalCanAccept = topology?.removalCanAcceptIncompleteLayout
    let existing = Self.existingInstalls(in: engine, recognition: effectiveRecognition)
    let incompleteReason =
      existing.isEmpty
      ? Self.incompleteInstallBlockingReason(
        for: effectiveRecognition,
        removalCanAcceptLayout: removalCanAccept
      )
      : nil
    let space =
      existing.isEmpty && incompleteReason == nil
      ? Self.spaceCheck(engine: engine, host: host, topology: topology) : nil
    let chipAndFreeSpace =
      "\(host.identity.chip) · \(PlainLanguage.bytes(host.storage.containerFreeBytes)) free"
    var chipAndSpace = chipAndFreeSpace
    if case .fits(let maximumBytes) = space {
      chipAndSpace += " · up to \(PlainLanguage.bytes(maximumBytes)) for Omarchy"
    }
    let metricsBlockingReason: String?
    if case .metricsInvalid(let detail) = space {
      metricsBlockingReason = detail
    } else {
      metricsBlockingReason = nil
    }

    return HostDisplay(
      chipAndSpace: chipAndSpace,
      chipAndFreeSpace: chipAndFreeSpace,
      supported: !blocked && incompleteReason == nil && metricsBlockingReason == nil
        && engine?.support == .supported,
      blockingReason: blockingReason(
        host: host,
        engineFailure: incompleteReason ?? engineFailure ?? metricsBlockingReason
      ),
      existingInstalls: existing,
      existingInstallRemovable: removalCanAccept ?? true,
      spaceShortfall: space?.shortfall,
      unsupportedModel: unsupportedModel,
      powerButtonGuide: MacPowerButtonGuide(
        deviceIdentifier: host.identity.deviceIdentifier, modelIdentifier: host.identity.model)
    )
  }

  enum SpaceCheck: Equatable {
    case fits(maximumBytes: UInt64)
    case shortfall(InstallerAllocationRecommendationError)
    case metricsInvalid(String)

    var shortfall: InstallerAllocationRecommendationError? {
      if case .shortfall(let error) = self { error } else { nil }
    }
  }

  /// Runs the allocation recommendation on the bundled engine's inventory, so
  /// a disk that cannot hold Omarchy is reported before the catalog is fetched
  /// or the release downloaded. Applies per-container `MinimumSizeNoGuard`
  /// floors when `topology` is available. The handoff reserve is not known yet,
  /// so this can only be more generous than the check after the download.
  static func spaceCheck(
    engine: ValidatedEngineTranscript?,
    host: AppleSiliconHostInspection,
    topology: StorageTopology?
  ) -> SpaceCheck? {
    guard engine?.support == .supported, let inventory = engine?.inventory else {
      return nil
    }
    do {
      let noGuardFloors =
        try topology.map {
          try NativeInstallPlanner().perContainerNoGuardAdditionalFloors(
            for: $0,
            inventory: inventory
          )
        } ?? [:]
      let recommendation = try InstallerAllocationRecommendation(
        inventory: inventory,
        additionalMinimumContainerBytesBySource: noGuardFloors,
        snapshotConstraint: {
          if let topology {
            return APFSSnapshotInspector().constraint(in: topology)
          }
          return APFSSnapshotInspector().constraint(in: host.storage)
        }
      )
      return .fits(maximumBytes: recommendation.maximumBytes)
    } catch let error as InstallerAllocationRecommendationError {
      return .shortfall(error)
    } catch let error as NativePlanningError {
      if case .inconsistentResizeMetrics(let detail) = error {
        return .metricsInvalid("macOS storage resize metrics couldn’t be verified (\(detail)).")
      }
      return nil
    } catch {
      return nil
    }
  }

  /// Refuses the bundled-metadata Python fallback when ANY inventory-affecting
  /// staged metadata field (`stubSize` across compiled-staged, enriched-staged,
  /// and compiled-bundled, `minimumOSBytes`, `recommendedOSBytes`,
  /// `isExpandable`, `defaultOSName`) or firmware eligibility differs,
  /// preventing `layout_digest` or candidate-eligibility drift between
  /// unprivileged Python `inspect` and root `install`.
  static func validatePythonFallbackMetadataParity(
    firmware: HostFirmwareProfile,
    stagedMetadata: InstallerPayloadMetadata,
    firmwareCatalog: FirmwareCatalog = .current,
    signedHardwareProfile: ResolvedBoardHardwareProfile? = nil
  ) throws {
    try stagedMetadata.validateDeviceQualification(deviceClass: firmware.deviceClass)
    guard FirmwareCatalog.current.isSupported(host: firmware) else {
      throw NativePlanningError.metadataDriftOnFallback(
        detail: "deviceClass \(firmware.deviceClass) is not in compiled engine firmware catalog"
      )
    }
    let (compiledMinver, compiledAvailable) = try FirmwareCatalog.current.availableIPSWs(
      host: firmware,
      supportedFirmware: stagedMetadata.supportedFirmware,
      expert: false
    )
    try FirmwareCatalog.current.requireAvailable(
      host: firmware,
      minver: compiledMinver,
      available: compiledAvailable
    )
    try firmwareCatalog.validateSignedHardwareProfileCompatibility(
      host: firmware,
      supportedFirmware: stagedMetadata.supportedFirmware,
      signedHardwareProfile: signedHardwareProfile,
      compiledAvailable: compiledAvailable
    )

    let tightenedCatalog = firmwareCatalog.applying(signedHardwareProfile)
    let bundled = InstallerPayloadMetadata.bundledDefault
    let compiledStagedStubSize = FirmwareCatalog.current.stubSizeBytes(
      host: firmware,
      supportedFirmware: stagedMetadata.supportedFirmware
    )
    let enrichedStagedStubSize = tightenedCatalog.stubSizeBytes(
      host: firmware,
      supportedFirmware: stagedMetadata.supportedFirmware
    )
    let compiledBundledStubSize = FirmwareCatalog.current.stubSizeBytes(
      host: firmware,
      supportedFirmware: bundled.supportedFirmware
    )
    if compiledStagedStubSize != enrichedStagedStubSize {
      throw NativePlanningError.signedProfileStubSizeDivergence(
        compiledBytes: compiledStagedStubSize,
        profileBytes: enrichedStagedStubSize
      )
    }
    var drifts = [String]()
    if compiledStagedStubSize != compiledBundledStubSize {
      drifts.append("stubSize \(compiledStagedStubSize)B != \(compiledBundledStubSize)B")
    }
    if stagedMetadata.minimumOSBytes != bundled.minimumOSBytes {
      drifts.append(
        "minimumOSBytes \(stagedMetadata.minimumOSBytes)B != \(bundled.minimumOSBytes)B")
    }
    if stagedMetadata.recommendedOSBytes != bundled.recommendedOSBytes {
      drifts.append(
        "recommendedOSBytes \(stagedMetadata.recommendedOSBytes)B != \(bundled.recommendedOSBytes)B"
      )
    }
    if stagedMetadata.isExpandable != bundled.isExpandable {
      drifts.append("isExpandable \(stagedMetadata.isExpandable) != \(bundled.isExpandable)")
    }
    if stagedMetadata.defaultOSName != bundled.defaultOSName {
      drifts.append("defaultOSName differs")
    }
    guard drifts.isEmpty else {
      throw NativePlanningError.metadataDriftOnFallback(detail: drifts.joined(separator: ", "))
    }
  }

  /// Existing complete Omarchy installs reported either as engine `replace`
  /// candidates or via `StorageInstallRecognition.completeInstalls` (which also
  /// catches complete 4-partition installs smaller than the macOS 26 6 GB stub
  /// replacement floor). When `includeIncompleteRemnants` is true (used in
  /// `preparePlan`), bare stubs and partial remnants also map into actionable
  /// existing-install refusal so Screen A2 directs the owner to Remove Omarchy.
  static func existingInstalls(
    in engine: ValidatedEngineTranscript?,
    recognition: StorageInstallRecognition? = nil,
    includeIncompleteRemnants: Bool = false
  ) -> [ExistingInstallDisplay] {
    var result = [ExistingInstallDisplay]()
    var seenSources = Set<String>()
    if let inventory = engine?.inventory {
      for existing in inventory.candidates where existing.kind == "replace" {
        if seenSources.insert(existing.sourceIdentifier).inserted {
          result.append(
            ExistingInstallDisplay(
              sourceIdentifier: existing.sourceIdentifier,
              sizeDescription: PlainLanguage.bytes(existing.lengthBytes)
            )
          )
        }
      }
    }
    switch recognition {
    case .completeInstalls(let installs):
      for install in installs {
        let source = install.stubPartition.identifier
        guard seenSources.insert(source).inserted else { continue }
        let span =
          install.absorbedEndOffsetBytes >= install.absorbedStartOffsetBytes
          ? install.absorbedEndOffsetBytes - install.absorbedStartOffsetBytes
          : install.stubPartition.sizeBytes
        result.append(
          ExistingInstallDisplay(
            sourceIdentifier: source,
            sizeDescription: PlainLanguage.bytes(span)
          )
        )
      }
    case .bareStub(let partition, _) where includeIncompleteRemnants:
      if seenSources.insert(partition.identifier).inserted {
        result.append(
          ExistingInstallDisplay(
            sourceIdentifier: partition.identifier,
            sizeDescription: PlainLanguage.bytes(partition.sizeBytes)
          )
        )
      }
    case .partialInstall(let partitions) where includeIncompleteRemnants:
      let identifiers = partitions.map(\.identifier).joined(separator: ", ")
      if !identifiers.isEmpty, seenSources.insert(identifiers).inserted {
        let total = partitions.reduce(UInt64(0)) { sum, part in
          let (next, overflow) = sum.addingReportingOverflow(part.sizeBytes)
          return overflow ? UInt64.max : next
        }
        result.append(
          ExistingInstallDisplay(
            sourceIdentifier: identifiers,
            sizeDescription: PlainLanguage.bytes(total)
          )
        )
      }
    default:
      break
    }
    return result
  }

  /// Distinct Welcome-screen blocking copy for bare stubs and partial Omarchy
  /// remnants recognized by `StorageInstallRecognition`. Directs the owner to
  /// `Installation → Remove Omarchy…` only when `RemovalLayout.recognize`
  /// accepts the layout; otherwise asks the owner to review it in Disk Utility.
  static func incompleteInstallBlockingReason(
    for recognition: StorageInstallRecognition?,
    removalCanAcceptLayout: Bool? = nil
  ) -> String? {
    switch recognition {
    case .bareStub(let partition, let volumeName):
      if removalCanAcceptLayout == false {
        return
          "An unfinished “\(volumeName)” startup container (\(partition.identifier), \(PlainLanguage.bytes(partition.sizeBytes))) was found on this Mac, but Remove Omarchy can’t clean up this layout automatically. Review the partition in Disk Utility before starting a new installation."
      }
      return
        "An unfinished “\(volumeName)” startup container (\(partition.identifier), \(PlainLanguage.bytes(partition.sizeBytes))) was found on this Mac. Choose Installation → Remove Omarchy… from the menu bar to clean it up before starting a new installation."
    case .partialInstall(let partitions):
      let identifiers = partitions.map(\.identifier).joined(separator: ", ")
      let canRemove = removalCanAcceptLayout ?? Self.partialLayoutShapeLooksRemovable(partitions)
      if !canRemove {
        if partitions.count == 1, partitions[0].contentType == "Apple_APFS" {
          return
            "An unfinished Omarchy startup container (\(identifiers)) was found on this Mac without an EFI partition. Remove Omarchy can’t clean up this partial layout yet; review the partition in Disk Utility before starting a new installation."
        }
        return
          "An incomplete Omarchy layout (\(identifiers)) was found on this Mac, but Remove Omarchy can’t clean up this partition layout automatically. Review those partitions in Disk Utility before starting a new installation."
      }
      return
        "An incomplete Omarchy installation (\(identifiers)) was found on this Mac. Choose Installation → Remove Omarchy… from the menu bar to inspect and clean it up before starting a new installation."
    case .clean, .trappedContainer, .completeInstalls, nil:
      return nil
    }
  }

  /// Conservative structural fallback used only when no `StorageTopology` was
  /// supplied to evaluate `RemovalLayout.recognize`: Remove only accepts
  /// `stub + EFI` with 0–2 trailing Linux partitions.
  private static func partialLayoutShapeLooksRemovable(_ partitions: [StoragePartition]) -> Bool {
    guard partitions.count >= 2, partitions.count <= 4,
      partitions[0].contentType == "Apple_APFS",
      partitions[1].contentType == "EFI"
    else {
      return false
    }
    return partitions.dropFirst(2).allSatisfy {
      $0.contentType == StorageTopology.linuxFilesystemType
    }
  }

  private static func blockingReason(
    host: AppleSiliconHostInspection,
    engineFailure: String?
  ) -> String? {
    if case .blocked(let reason) = host.eligibility {
      return reason
    }
    return engineFailure
  }

  static func planDisplay(
    review: InstallerPlanReview,
    host: AppleSiliconHostInspection,
    recommendation: InstallerAllocationRecommendation,
    reservedBytes: UInt64 = 0
  ) -> PlanDisplay {
    let length = review.plan.lengthBytes
    let total =
      review.plan.candidateKind == "free"
      ? host.storage.containerSizeBytes + recommendation.candidate.lengthBytes
      : max(host.storage.containerSizeBytes, length)

    return PlanDisplay(
      diskTotalBytes: total,
      omarchyBytes: length,
      bindingDigest: review.identity.bindingDigest,
      isResizable: review.plan.candidateKind != "replace",
      minimumBytes: recommendation.minimumBytes,
      maximumBytes: recommendation.maximumBytes,
      fixedMacOSBytes: review.plan.candidateKind == "free" ? host.storage.containerSizeBytes : nil,
      macOSFreeBeforeAllocationBytes:
        review.plan.candidateKind == "resize"
        && recommendation.candidate.sourceIdentifier == host.storage.physicalStoreIdentifier
        ? host.storage.containerFreeBytes - min(host.storage.containerFreeBytes, reservedBytes)
        : nil,
      recommendedOmarchyBytes: recommendation.candidate.recommendedInstallBytes
    )
  }

  static func completionDisplay(
    _ progress: InstallerExecutionProgress,
    installConf: InstallConfHandoff = .recorded,
    volumeName: String = "Omarchy"
  ) -> CompletionDisplay {
    completionDisplay(
      nextAction: progress.nextAction,
      requiredHumanSteps: progress.requiredHumanSteps,
      installConf: installConf,
      volumeName: volumeName
    )
  }

  static func completionDisplay(
    nextAction: InstallerNextAction,
    requiredHumanSteps: [String],
    installConf: InstallConfHandoff = .recorded,
    volumeName: String = "Omarchy"
  ) -> CompletionDisplay {
    let handoff: HandoffDisplay?
    let warning = PlainLanguage.installConfWarning(installConf)
    switch nextAction {
    case .enterRecovery:
      handoff = HandoffDisplay(
        headline: PlainLanguage.recoveryHeadline,
        steps: PlainLanguage.recoverySteps(
          for: requiredHumanSteps,
          volumeName: volumeName
        ),
        warning: warning
      )
    case .attachInstallationMedia:
      handoff = HandoffDisplay(
        headline: PlainLanguage.mediaHeadline,
        steps: PlainLanguage.recoverySteps(
          for: requiredHumanSteps,
          volumeName: volumeName
        ),
        warning: warning
      )
    default:
      handoff = nil
    }

    return CompletionDisplay(
      nextAction: nextAction,
      headline: nextAction == .verifyInstalledSystem
        ? PlainLanguage.doneHeadline : PlainLanguage.recoveryHeadline,
      subheadline: PlainLanguage.nextActionMessage(
        nextAction, installConf: installConf),
      verified: PlainLanguage.doneVerifiedRows,
      handoff: handoff
    )
  }

  // MARK: Workspace

  private func installerWorkspace() throws
    -> (staging: URL, scratch: URL, state: URL, handoff: URL)
  {
    guard
      let applicationSupport = FileManager.default.urls(
        for: .applicationSupportDirectory,
        in: .userDomainMask
      ).first
    else {
      throw InstallerAppError.workspaceUnavailable
    }
    let base = applicationSupport.appendingPathComponent(
      buildProfile.workspaceName,
      isDirectory: true
    )
    let staging = base.appendingPathComponent("staging", isDirectory: true)
    let scratch = base.appendingPathComponent("scratch", isDirectory: true)
    let state = base.appendingPathComponent("state", isDirectory: true)
    let handoff = base.appendingPathComponent("handoff", isDirectory: true)
    try createPrivateDirectoryIfMissing(base)
    try createPrivateDirectoryIfMissing(staging)
    try createPrivateDirectoryIfMissing(scratch)
    try createPrivateDirectoryIfMissing(state)
    try createPrivateDirectoryIfMissing(handoff)
    return (staging, scratch, state, handoff)
  }

  private func createPrivateDirectoryIfMissing(_ directory: URL) throws {
    guard !FileManager.default.fileExists(atPath: directory.path) else {
      return
    }
    try FileManager.default.createDirectory(
      at: directory,
      withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700]
    )
  }
}

/// Collects `ArtifactStagingProgress` events by role and republishes them as
/// preparing-screen rows.
private final class StagingProgressCollector: @unchecked Sendable {
  private let lock = NSLock()
  private var latest = [String: ArtifactStagingProgress]()
  private let publish: @Sendable (AssetProgressUpdate) -> Void

  init(publish: @escaping @Sendable (AssetProgressUpdate) -> Void) {
    self.publish = publish
  }

  func record(_ event: ArtifactStagingProgress) {
    let snapshot = lock.withLock { () -> [AssetProgressRow] in
      latest[event.role] = event
      return AssetProgressRow.rows(from: latest)
    }
    publish(AssetProgressUpdate(stage: .downloading, rows: snapshot))
  }

  func rows() -> [AssetProgressRow] {
    lock.withLock { AssetProgressRow.rows(from: latest) }
  }
}
