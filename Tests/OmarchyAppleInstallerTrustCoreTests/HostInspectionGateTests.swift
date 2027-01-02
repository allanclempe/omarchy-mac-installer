#if os(macOS)
  import Foundation
  import Security
  import XCTest

  @testable import OmarchyAppleInstallerTrustCore

  final class HostInspectionGateTests: XCTestCase {
    func testWorkingHelperShortCircuitsBeforeAnyDiskOrEngineInspection() async throws {
      let counts = CallCounter()
      let gate = HostInspectionGate(
        observeHelperWork: { .working },
        detectActiveResize: { .none },
        inspectHost: {
          counts.recordHost()
          return Self.sampleHost()
        },
        inspectTrappedTopology: { _ in .directToRecovery(trailingFreeBytes: 0) },
        inspectEngine: { _ in
          counts.recordEngine()
          return try Self.sampleEngineOutput()
        }
      )

      let outcome = try await gate.run(
        engineUnavailableMessage: "unavailable",
        engineIdentityMismatchMessage: "mismatch"
      )

      XCTAssertEqual(outcome, .activeWork(helperWorking: true, activeResize: nil))
      XCTAssertEqual(counts.hostCalls, 0)
      XCTAssertEqual(counts.engineCalls, 0)
    }

    func testReparentedResizeProcessBlocksInspectionEvenWhenHelperAppearsIdle() async throws {
      let counts = CallCounter()
      let startTime = Date(timeIntervalSince1970: 1_800_000_000)
      let resizeProcess = ActiveAPFSResizeProcess(
        pid: 4242,
        startTime: startTime,
        storeIdentifier: "disk0s2",
        targetBytes: 842_663_104_512,
        commandLine: "/usr/sbin/diskutil apfs resizeContainer disk0s2 842663104512"
      )
      let gate = HostInspectionGate(
        observeHelperWork: { .idle },
        detectActiveResize: { .active([resizeProcess]) },
        inspectHost: {
          counts.recordHost()
          return Self.sampleHost()
        },
        inspectTrappedTopology: { _ in .directToRecovery(trailingFreeBytes: 0) },
        inspectEngine: { _ in
          counts.recordEngine()
          return try Self.sampleEngineOutput()
        }
      )

      let outcome = try await gate.run(
        engineUnavailableMessage: "unavailable",
        engineIdentityMismatchMessage: "mismatch"
      )

      XCTAssertEqual(outcome, .activeWork(helperWorking: false, activeResize: resizeProcess))
      XCTAssertEqual(counts.hostCalls, 0)
      XCTAssertEqual(counts.engineCalls, 0)
    }

    func testIdleHelperWithoutActiveResizeRunsHostThenEngineInOrder() async throws {
      let counts = CallCounter()
      let host = Self.sampleHost()
      let engine = try Self.sampleEngineOutput()
      let gate = HostInspectionGate(
        observeHelperWork: { .idle },
        detectActiveResize: { .none },
        inspectHost: {
          counts.recordHost()
          return host
        },
        inspectTrappedTopology: { _ in .directToRecovery(trailingFreeBytes: 0) },
        inspectEngine: { _ in
          counts.recordEngine()
          return engine
        }
      )

      let outcome = try await gate.run(
        engineUnavailableMessage: "unavailable",
        engineIdentityMismatchMessage: "mismatch"
      )

      guard case .inspected(let inspectedHost, let inspectedEngine, _, let failure) = outcome else {
        return XCTFail("Expected .inspected, got \(outcome)")
      }
      XCTAssertEqual(inspectedHost, host)
      XCTAssertEqual(inspectedEngine?.deviceIdentifier, "apple,j314s")
      XCTAssertNil(failure)
      XCTAssertEqual(counts.order, ["host", "engine"])
    }

    func testUnknownWorkStateOrFailedProcessProbeFailsClosedAsRetryable() async throws {
      for (work, resize, expectedReason) in [
        (
          InstallerHelperWorkObservation.unknown, ActiveAPFSResizeDetectionResult.none,
          HostWorkUnknownReason.helperUnverifiable
        ),
        (
          InstallerHelperWorkObservation.unknown, ActiveAPFSResizeDetectionResult.probeFailed,
          HostWorkUnknownReason.resizeProbeFailed
        ),
        (
          InstallerHelperWorkObservation.idle, ActiveAPFSResizeDetectionResult.probeFailed,
          HostWorkUnknownReason.resizeProbeFailed
        ),
      ] {
        let counts = CallCounter()
        let gate = HostInspectionGate(
          observeHelperWork: { work },
          detectActiveResize: { resize },
          inspectHost: {
            counts.recordHost()
            return Self.sampleHost()
          },
          inspectTrappedTopology: { _ in .directToRecovery(trailingFreeBytes: 0) },
          inspectEngine: { _ in
            counts.recordEngine()
            return try Self.sampleEngineOutput()
          }
        )
        let outcome = try await gate.run(
          engineUnavailableMessage: "unavailable",
          engineIdentityMismatchMessage: "mismatch"
        )
        XCTAssertEqual(outcome, .helperWorkUnknown(reason: expectedReason))
        XCTAssertEqual(counts.hostCalls, 0)
        XCTAssertEqual(counts.engineCalls, 0)
      }
    }

    func testRetryingAfterWorkingTransitionsToIdleCompletesInspection() async throws {
      let state = MutableWorkState()
      let counts = CallCounter()
      let gate = HostInspectionGate(
        observeHelperWork: { state.current },
        detectActiveResize: { .none },
        inspectHost: {
          counts.recordHost()
          return Self.sampleHost()
        },
        inspectTrappedTopology: { _ in .directToRecovery(trailingFreeBytes: 0) },
        inspectEngine: { _ in
          counts.recordEngine()
          return try Self.sampleEngineOutput()
        }
      )

      let first = try await gate.run(
        engineUnavailableMessage: "unavailable",
        engineIdentityMismatchMessage: "mismatch"
      )
      XCTAssertEqual(first, .activeWork(helperWorking: true, activeResize: nil))
      XCTAssertEqual(counts.hostCalls, 0)

      state.current = .idle
      let second = try await gate.run(
        engineUnavailableMessage: "unavailable",
        engineIdentityMismatchMessage: "mismatch"
      )
      guard case .inspected = second else {
        return XCTFail("Expected .inspected after helper became idle, got \(second)")
      }
      XCTAssertEqual(counts.hostCalls, 1)
      XCTAssertEqual(counts.engineCalls, 1)
    }

    func testTrappedContainerSkipsEngineInspectionAndChecksMiddlePartitions() async throws {
      let trappedHost = Self.sampleHost(
        physicalStoreSize: 994_662_584_320,
        containerCeiling: 842_663_104_512
      )
      for topology in [
        MacOSTrappedTopology.directToRecovery(trailingFreeBytes: 0),
        .directToRecovery(trailingFreeBytes: 2 << 30),
        .middlePartitionsPresent,
        .unexpectedLayout,
        .unreadable,
      ] {
        let counts = CallCounter()
        let gate = HostInspectionGate(
          observeHelperWork: { .idle },
          detectActiveResize: { .none },
          inspectHost: {
            counts.recordHost()
            return trappedHost
          },
          inspectTrappedTopology: { _ in topology },
          inspectEngine: { _ in
            counts.recordEngine()
            return try Self.sampleEngineOutput()
          }
        )

        let outcome = try await gate.run(
          engineUnavailableMessage: "unavailable",
          engineIdentityMismatchMessage: "mismatch"
        )

        guard
          case .trappedContainer(
            let host, let observedTopology, let notch, let canRecoverViaRemoval) = outcome
        else {
          return XCTFail("Expected .trappedContainer, got \(outcome)")
        }
        XCTAssertEqual(host, trappedHost)
        XCTAssertEqual(observedTopology, topology)
        XCTAssertEqual(notch, ((994_662_584_320 - (2 << 30)) / (1 << 20)) * (1 << 20))
        if case .directToRecovery = topology {
          XCTAssertTrue(canRecoverViaRemoval)
        } else {
          XCTAssertFalse(canRecoverViaRemoval)
        }
        XCTAssertEqual(counts.hostCalls, 1)
        XCTAssertEqual(counts.engineCalls, 0)
      }
    }

    func testSubThresholdTrappedContainerSkipsEngineWithNilNotchAndPreservesTrailingFreeTopology()
      async throws
    {
      let counts = CallCounter()
      let partitionSize: UInt64 = 500_000_000_000
      let ceiling = partitionSize - (16 * 1_048_576)
      let gate = HostInspectionGate(
        observeHelperWork: { .idle },
        detectActiveResize: { .none },
        inspectHost: {
          counts.recordHost()
          return Self.sampleHost(physicalStoreSize: partitionSize, containerCeiling: ceiling)
        },
        inspectTrappedTopology: { _ in .directToRecovery(trailingFreeBytes: 2 << 30) },
        inspectEngine: { _ in
          counts.recordEngine()
          return try Self.sampleEngineOutput()
        }
      )

      let outcome = try await gate.run(
        engineUnavailableMessage: "unavailable",
        engineIdentityMismatchMessage: "mismatch"
      )

      guard case .trappedContainer(_, let topology, let notch, let canRecoverViaRemoval) = outcome
      else {
        return XCTFail("Expected .trappedContainer, got \(outcome)")
      }
      XCTAssertEqual(topology, .directToRecovery(trailingFreeBytes: 2 << 30))
      XCTAssertNil(notch)
      XCTAssertTrue(canRecoverViaRemoval)
      XCTAssertEqual(counts.engineCalls, 0)
    }

    func testTightFreeSpaceTrappedContainerStepsDownNotchAndRefusesUltraLowFree() async throws {
      let partitionSize: UInt64 = 10_790_264_832
      let ceiling: UInt64 = 8_000_000_000
      let tightHost = AppleSiliconHostInspection(
        identity: AppleMacIdentity(
          model: "Mac14,6", chip: "Apple M2 Max", deviceIdentifier: "apple,j416c"),
        eligibility: .requiresSignedCatalog,
        macOSVersion: "27.2.1",
        powerSource: .ac,
        fileVaultEnabled: false,
        storage: APFSStorageInspection(
          containerIdentifier: "disk4",
          physicalStoreIdentifier: "disk0s2",
          isInternal: true,
          containerSizeBytes: ceiling,
          containerFreeBytes: 424_943_616,
          minimumPreferredSizeBytes: partitionSize,
          physicalStoreSizeBytes: partitionSize,
          containerCeilingBytes: ceiling
        )
      )
      let tightGate = HostInspectionGate(
        observeHelperWork: { .idle },
        detectActiveResize: { .none },
        inspectHost: { tightHost },
        inspectTrappedTopology: { _ in .directToRecovery(trailingFreeBytes: 0) },
        inspectEngine: { _ in
          XCTFail("Engine must not run")
          return try Self.sampleEngineOutput()
        }
      )
      let tightOutcome = try await tightGate.run(
        engineUnavailableMessage: "unavailable",
        engineIdentityMismatchMessage: "mismatch"
      )
      guard case .trappedContainer(_, _, let tightNotch, let tightCanRecover) = tightOutcome else {
        return XCTFail("Expected .trappedContainer, got \(tightOutcome)")
      }
      XCTAssertEqual(tightNotch, ((partitionSize - (256 << 20)) / (1 << 20)) * (1 << 20))
      XCTAssertTrue(tightCanRecover)

      let ultraLowHost = AppleSiliconHostInspection(
        identity: tightHost.identity,
        eligibility: .requiresSignedCatalog,
        macOSVersion: "27.2.1",
        powerSource: .ac,
        fileVaultEnabled: false,
        storage: APFSStorageInspection(
          containerIdentifier: "disk4",
          physicalStoreIdentifier: "disk0s2",
          isInternal: true,
          containerSizeBytes: ceiling,
          containerFreeBytes: 40 << 20,
          minimumPreferredSizeBytes: partitionSize,
          physicalStoreSizeBytes: partitionSize,
          containerCeilingBytes: ceiling
        )
      )
      let ultraLowGate = HostInspectionGate(
        observeHelperWork: { .idle },
        detectActiveResize: { .none },
        inspectHost: { ultraLowHost },
        inspectTrappedTopology: { _ in .directToRecovery(trailingFreeBytes: 0) },
        inspectEngine: { _ in
          XCTFail("Engine must not run")
          return try Self.sampleEngineOutput()
        }
      )
      let ultraLowOutcome = try await ultraLowGate.run(
        engineUnavailableMessage: "unavailable",
        engineIdentityMismatchMessage: "mismatch"
      )
      guard
        case .trappedContainer(_, _, let ultraLowNotch, let ultraLowCanRecover) = ultraLowOutcome
      else {
        return XCTFail("Expected .trappedContainer, got \(ultraLowOutcome)")
      }
      XCTAssertNil(ultraLowNotch)
      XCTAssertFalse(ultraLowCanRecover)
      XCTAssertTrue(
        HostInspectionGate.trappedNotchBlockedByLowFreeSpace(
          partitionSize: partitionSize,
          containerCeiling: ceiling,
          containerFreeBytes: 40 << 20
        )
      )

      // Alignment boundary: MiB-aligned partition with 32.5 MiB trapped and
      // 40 MiB free fits a 32 MiB notch geometrically once free space rises ->
      // startup and Remove Omarchy MUST both report low free space (not small gap).
      let alignedP: UInt64 = 500 * (1 << 30)
      let boundaryC: UInt64 = alignedP - (32 << 20) - (512 << 10)
      XCTAssertTrue(
        HostInspectionGate.trappedNotchBlockedByLowFreeSpace(
          partitionSize: alignedP,
          containerCeiling: boundaryC,
          containerFreeBytes: 40 << 20
        )
      )
      // Sub-32 MiB trapped (16 MiB) with 40 MiB free -> genuinely small gap (false).
      XCTAssertFalse(
        HostInspectionGate.trappedNotchBlockedByLowFreeSpace(
          partitionSize: alignedP,
          containerCeiling: alignedP - (16 << 20),
          containerFreeBytes: 40 << 20
        )
      )
    }

    func testActiveAPFSResizeDetectorParsesMutatingAndIgnoresReadOnlyLines() {
      let psOutput = """
          101 Thu Dec 10 11:30:00 2026 /usr/sbin/diskutil apfs resizeContainer disk0s2 842663104512
          102 Thu Dec 10 11:31:00 2026 diskutil ap resizecontainer disk3 500g
          103 Thu Dec 10 11:32:00 2026 /usr/sbin/diskutil apfs resizeContainer /dev/disk0s2 0
          104 Thu Dec 10 11:33:00 2026 /usr/sbin/diskutil apfs resizeContainer disk3 limits -plist
          105 Thu Dec 10 11:34:00 2026 /usr/sbin/diskutil apfs list -plist
          106 Thu Dec 10 11:35:00 2026 /usr/bin/grep resizeContainer /tmp/log
          107 Thu Dec 10 11:36:00 2026 vim resizeContainer.swift
          108 Thu Dec 10 11:37:00 2026 /usr/sbin/diskutil quiet apfs resizeContainer disk0s2 800g
          109 Thu Dec 10 11:38:00 2026 /usr/sbin/diskutil quiet apfs resizeContainer disk0s2 limits -plist
          110 Thu Dec 10 11:39:00 2026 /usr/sbin/diskutil apfs resizeContainer disk0s2 500g JHFS+ limits 0
          111 Thu Dec 10 11:40:00 2026 (diskutil)
          112 Thu Dec 10 11:41:00 2026 /System/Volumes/Data/usr/sbin/diskutil apfs resizeContainer disk0s2 842663104512
          113 Thu Dec 10 11:42:00 2026 ./diskutil apfs resizeContainer disk0s2 500g
        """

      let detector = ActiveAPFSResizeDetector(runPS: { psOutput })
      guard case .active(let processes, let unreadablePIDs) = detector.detect() else {
        return XCTFail("Expected active resize processes")
      }
      XCTAssertEqual(unreadablePIDs, [111])
      XCTAssertEqual(processes.count, 7)
      XCTAssertEqual(processes[0].pid, 101)
      XCTAssertEqual(processes[0].storeIdentifier, "disk0s2")
      XCTAssertEqual(processes[0].targetBytes, 842_663_104_512)
      XCTAssertNotNil(processes[0].startTime)

      XCTAssertEqual(processes[1].pid, 102)
      XCTAssertEqual(processes[1].storeIdentifier, "disk3")
      XCTAssertNil(processes[1].targetBytes)

      XCTAssertEqual(processes[2].pid, 103)
      XCTAssertEqual(processes[2].storeIdentifier, "disk0s2")
      XCTAssertNil(processes[2].targetBytes)

      XCTAssertEqual(processes[3].pid, 108)
      XCTAssertEqual(processes[3].storeIdentifier, "disk0s2")
      XCTAssertNil(processes[3].targetBytes)

      XCTAssertEqual(processes[4].pid, 110)
      XCTAssertEqual(processes[4].storeIdentifier, "disk0s2")

      XCTAssertEqual(processes[5].pid, 112)
      XCTAssertEqual(processes[5].storeIdentifier, "disk0s2")
      XCTAssertEqual(processes[5].targetBytes, 842_663_104_512)

      XCTAssertEqual(processes[6].pid, 113)
      XCTAssertEqual(processes[6].storeIdentifier, "disk0s2")
      XCTAssertNil(processes[6].targetBytes)

      // Unreadable `(diskutil)` alone fails closed as `.probeFailed` (retryable
      // unknown work rather than misreporting an active resize on `disk0`).
      let unreadableDiskutil = ActiveAPFSResizeDetector(runPS: {
        """
          1 Thu Dec 10 11:00:00 2026 /sbin/launchd
        111 Thu Dec 10 11:40:00 2026 (diskutil)
        """
      })
      XCTAssertEqual(unreadableDiskutil.detect(), .probeFailed)
      XCTAssertTrue(unreadableDiskutil.hasActiveResizeProcess())

      // Unreadable `(diskutil)` alongside another readable resize preserves
      // the unreadable PID so active watchers don't falsely mark it finished.
      let mixedDetector = ActiveAPFSResizeDetector(runPS: {
        """
        501 Thu Dec 10 11:40:00 2026 (diskutil)
        502 Thu Dec 10 11:41:00 2026 /usr/sbin/diskutil apfs resizeContainer disk5s2 100g
        """
      })
      guard case .active(let mixedProcesses, let mixedUnreadablePIDs) = mixedDetector.detect()
      else {
        return XCTFail("Expected .active with unreadablePIDs")
      }
      XCTAssertEqual(mixedProcesses.map(\.pid), [502])
      XCTAssertEqual(mixedUnreadablePIDs, [501])

      let failedDetector = ActiveAPFSResizeDetector(runPS: {
        throw BoundedProcessError.nonZeroExit(status: 1, stderrLastLine: "denied")
      })
      XCTAssertEqual(failedDetector.detect(), .probeFailed)
      XCTAssertTrue(failedDetector.hasActiveResizeProcess())

      // Empty or unparseable successful `ps` output also fails closed.
      let emptyDetector = ActiveAPFSResizeDetector(runPS: { "" })
      XCTAssertEqual(emptyDetector.detect(), .probeFailed)
      XCTAssertTrue(emptyDetector.hasActiveResizeProcess())

      let unparseableDetector = ActiveAPFSResizeDetector(runPS: { "malformed line\n" })
      XCTAssertEqual(unparseableDetector.detect(), .probeFailed)
      XCTAssertTrue(unparseableDetector.hasActiveResizeProcess())
    }

    func testStartupHelperWorkProbeFailsClosedOnMissingRPCAndRespectsBusyState() async {
      let aliveWithoutChild = StartupHelperWorkProbe.ProcessSnapshot(
        observation: .idle,
        helperAliveWithoutChild: true
      )
      let notRunning = StartupHelperWorkProbe.ProcessSnapshot(
        observation: .idle,
        helperAliveWithoutChild: false
      )
      let withChild = StartupHelperWorkProbe.ProcessSnapshot(
        observation: .working,
        helperAliveWithoutChild: false
      )

      // Missing RPC reply on ANY live childless helper MUST fail closed (.unknown)
      // so ordinary host disk inspection never runs without proven inactivity.
      let nilReply = StartupHelperWorkProbe(
        processObserver: { aliveWithoutChild },
        finalizationQuery: { nil }
      )
      let nilObs = await nilReply.observeWork()
      XCTAssertEqual(nilObs, .unknown)

      // Busy RPC reply on a live childless helper reports .working.
      let busyReply = StartupHelperWorkProbe(
        processObserver: { aliveWithoutChild },
        finalizationQuery: { .busy }
      )
      let busyObs = await busyReply.observeWork()
      XCTAssertEqual(busyObs, .working)

      // Non-busy RPC reply on a live childless helper reports .idle.
      let idleReply = StartupHelperWorkProbe(
        processObserver: { aliveWithoutChild },
        finalizationQuery: { .unknown }
      )
      let idleObs = await idleReply.observeWork()
      XCTAssertEqual(idleObs, .idle)

      // Not-running helper needs no RPC and reports .idle; child process reports .working.
      let stoppedObs = await StartupHelperWorkProbe(
        processObserver: { notRunning },
        finalizationQuery: { nil }
      ).observeWork()
      XCTAssertEqual(stoppedObs, .idle)

      let childObs = await StartupHelperWorkProbe(
        processObserver: { withChild },
        finalizationQuery: { .unknown }
      ).observeWork()
      XCTAssertEqual(childObs, .working)

      // A live childless helper whose LaunchDaemon plist mismatches this app
      // STILL gets queried over XPC (the daemon is already alive, and
      // PackageKit may have written a replacement plist before unloading the
      // running job): if it answers, report its live work state instead of a
      // mismatch; if XPC fails, report incompatibleClientRequirement only when
      // the helper actively refused the connection (not on a timeout).
      let mismatchedLiveIdle = await StartupHelperWorkProbe(
        processObserver: { aliveWithoutChild },
        finalizationQuery: { .unknown },
        clientRequirementMatchesApp: { false },
        helperRefusedConnection: {
          XCTFail("helperRefusedConnection must not run when finalizationQuery answered")
          return true
        },
        activeJobMarkerObserver: { _ in .idle }
      ).observeDetailed()
      XCTAssertEqual(
        mismatchedLiveIdle,
        StartupHelperWorkProbe.DetailedObservation(
          work: .idle,
          helperLoadedButStopped: false,
          incompatibleClientRequirement: false
        )
      )

      let mismatchedLiveBusy = await StartupHelperWorkProbe(
        processObserver: { aliveWithoutChild },
        finalizationQuery: { .busy },
        clientRequirementMatchesApp: { false },
        helperRefusedConnection: {
          XCTFail("helperRefusedConnection must not run when finalizationQuery answered")
          return true
        },
        activeJobMarkerObserver: { _ in .idle }
      ).observeDetailed()
      XCTAssertEqual(
        mismatchedLiveBusy,
        StartupHelperWorkProbe.DetailedObservation(
          work: .working,
          helperLoadedButStopped: false,
          incompatibleClientRequirement: false
        )
      )

      let mismatchedTimedOut = await StartupHelperWorkProbe(
        processObserver: { aliveWithoutChild },
        finalizationQuery: { nil },
        clientRequirementMatchesApp: { false },
        helperRefusedConnection: { false },
        activeJobMarkerObserver: { _ in .idle }
      ).observeDetailed()
      XCTAssertEqual(
        mismatchedTimedOut,
        StartupHelperWorkProbe.DetailedObservation(
          work: .unknown,
          helperLoadedButStopped: false,
          incompatibleClientRequirement: false
        )
      )

      let mismatchedDetailed = await StartupHelperWorkProbe(
        processObserver: { aliveWithoutChild },
        finalizationQuery: { nil },
        clientRequirementMatchesApp: { false },
        helperRefusedConnection: { true },
        activeJobMarkerObserver: { _ in .idle }
      ).observeDetailed()
      XCTAssertEqual(
        mismatchedDetailed,
        StartupHelperWorkProbe.DetailedObservation(
          work: .unknown,
          helperLoadedButStopped: false,
          incompatibleClientRequirement: true
        )
      )

      let busyMismatched = await StartupHelperWorkProbe(
        processObserver: { aliveWithoutChild },
        finalizationQuery: {
          XCTFail("finalizationQuery must not run when durable marker is .working")
          return nil
        },
        clientRequirementMatchesApp: { false },
        helperRefusedConnection: { true },
        activeJobMarkerObserver: { _ in .working }
      ).observeDetailed()
      XCTAssertEqual(
        busyMismatched,
        StartupHelperWorkProbe.DetailedObservation(
          work: .working,
          helperLoadedButStopped: false,
          incompatibleClientRequirement: false
        )
      )

      let unreadableMarkerMismatched = await StartupHelperWorkProbe(
        processObserver: { aliveWithoutChild },
        finalizationQuery: {
          XCTFail("finalizationQuery must not run when durable marker is unreadable")
          return nil
        },
        clientRequirementMatchesApp: { false },
        helperRefusedConnection: { true },
        activeJobMarkerObserver: { _ in .unknown }
      ).observeDetailed()
      XCTAssertEqual(
        unreadableMarkerMismatched,
        StartupHelperWorkProbe.DetailedObservation(
          work: .unknown,
          helperLoadedButStopped: false,
          incompatibleClientRequirement: false
        )
      )

      // An unreadable durable marker MUST fail closed even when the helper's
      // client requirement matches this app and XPC would answer non-busy.
      let unreadableMarkerMatching = await StartupHelperWorkProbe(
        processObserver: { aliveWithoutChild },
        finalizationQuery: {
          XCTFail("finalizationQuery must not override an unreadable durable marker")
          return .unknown
        },
        clientRequirementMatchesApp: { true },
        activeJobMarkerObserver: { _ in .unknown }
      ).observeDetailed()
      XCTAssertEqual(
        unreadableMarkerMatching,
        StartupHelperWorkProbe.DetailedObservation(
          work: .unknown,
          helperLoadedButStopped: false,
          incompatibleClientRequirement: false
        )
      )

      // HostInspectionGate surfaces incompatibleHelperService without touching diskutil.
      let counts = CallCounter()
      let mismatchGate = HostInspectionGate(
        observeHelperWorkDetailed: { mismatchedDetailed },
        detectActiveResize: { .none },
        inspectHost: {
          counts.recordHost()
          return Self.sampleHost()
        },
        inspectTrappedTopology: { _ in .directToRecovery(trailingFreeBytes: 0) },
        inspectEngine: { _ in throw ValidationEngineArtifactError.unavailable }
      )
      let mismatchOutcome = try? await mismatchGate.run(
        engineUnavailableMessage: "unavailable",
        engineIdentityMismatchMessage: "mismatch"
      )
      XCTAssertEqual(
        mismatchOutcome,
        .helperWorkUnknown(reason: .incompatibleHelperService)
      )
      XCTAssertEqual(counts.hostCalls, 0)

      // RemovalSheetStartGate routes incompatible client requirements distinctly.
      XCTAssertEqual(
        RemovalSheetStartGate.evaluate(
          helperObservation: mismatchedDetailed,
          resizeState: .none,
          canInstall: true,
          installedMatchesCurrentApp: { false }
        ),
        .incompatibleHelperService
      )
    }

    func testInstalledClientRequirementMatchChecksDaemonPlistPassively() throws {
      let tmp = FileManager.default.temporaryDirectory
        .appendingPathComponent("client-req-match-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: tmp) }
      let appURL = tmp.appendingPathComponent(
        "\(InstallerProductIdentity.appName).app",
        isDirectory: true
      )
      let plistURL = tmp.appendingPathComponent(InstallerProductIdentity.helperDaemonPlistName)

      // Missing plist returns nil.
      XCTAssertNil(
        StartupHelperWorkProbe.installedClientRequirementMatch(
          bundleURL: appURL,
          launchDaemonPath: plistURL.path
        )
      )

      // TOCTOU unlink between fileExists and Data(contentsOf:) returns nil
      // instead of falsely flagging a code-signing mismatch.
      XCTAssertNil(
        StartupHelperWorkProbe.installedClientRequirementMatch(
          bundleURL: appURL,
          launchDaemonPath: plistURL.path,
          fileExists: { _ in true }
        )
      )

      // Unparseable plist bytes and non-dictionary plists return nil so callers
      // fall back to XPC instead of falsely flagging a code-signing mismatch.
      try Data("not a valid plist <<<".utf8).write(to: plistURL)
      XCTAssertNil(
        StartupHelperWorkProbe.installedClientRequirementMatch(
          bundleURL: appURL,
          launchDaemonPath: plistURL.path,
          satisfiesClientRequirement: { _, _ in true }
        )
      )

      let arrayPlistData = try PropertyListSerialization.data(
        fromPropertyList: ["not-a-dictionary"],
        format: .xml,
        options: 0
      )
      try arrayPlistData.write(to: plistURL)
      XCTAssertNil(
        StartupHelperWorkProbe.installedClientRequirementMatch(
          bundleURL: appURL,
          launchDaemonPath: plistURL.path,
          satisfiesClientRequirement: { _, _ in true }
        )
      )

      // Plist without OMARCHY_CLIENT_CODE_SIGNING_REQUIREMENT returns false.
      let emptyData = try PropertyListSerialization.data(
        fromPropertyList: ["Label": InstallerProductIdentity.helperIdentifier],
        format: .xml,
        options: 0
      )
      try emptyData.write(to: plistURL)
      XCTAssertEqual(
        StartupHelperWorkProbe.installedClientRequirementMatch(
          bundleURL: appURL,
          launchDaemonPath: plistURL.path,
          satisfiesClientRequirement: { _, _ in true }
        ),
        false
      )

      // Uncompilable requirement syntax returns false (the helper itself cannot
      // start with an invalid requirement string).
      let invalidReqData = try PropertyListSerialization.data(
        fromPropertyList: [
          "Label": InstallerProductIdentity.helperIdentifier,
          "EnvironmentVariables": [
            InstallerProductIdentity.clientRequirementEnvironmentVariable:
              "not a valid requirement ((("
          ],
        ],
        format: .xml,
        options: 0
      )
      try invalidReqData.write(to: plistURL)
      XCTAssertEqual(
        StartupHelperWorkProbe.installedClientRequirementMatch(
          bundleURL: appURL,
          launchDaemonPath: plistURL.path
        ),
        false
      )

      // Plist with a client requirement delegates to satisfiesClientRequirement,
      // preserving tri-state (true / false / nil) outcomes.
      let reqData = try PropertyListSerialization.data(
        fromPropertyList: [
          "Label": InstallerProductIdentity.helperIdentifier,
          "EnvironmentVariables": [
            InstallerProductIdentity.clientRequirementEnvironmentVariable:
              "identifier \"\(InstallerProductIdentity.appIdentifier)\" and cdhash H\"deadbeef\""
          ],
        ],
        format: .xml,
        options: 0
      )
      try reqData.write(to: plistURL)
      XCTAssertEqual(
        StartupHelperWorkProbe.installedClientRequirementMatch(
          bundleURL: appURL,
          launchDaemonPath: plistURL.path,
          satisfiesClientRequirement: { _, _ in true }
        ),
        true
      )
      XCTAssertEqual(
        StartupHelperWorkProbe.installedClientRequirementMatch(
          bundleURL: appURL,
          launchDaemonPath: plistURL.path,
          satisfiesClientRequirement: { _, _ in false }
        ),
        false
      )
      XCTAssertNil(
        StartupHelperWorkProbe.installedClientRequirementMatch(
          bundleURL: appURL,
          launchDaemonPath: plistURL.path,
          satisfiesClientRequirement: { _, _ in nil }
        )
      )

      // Security status mapper returns true only for errSecSuccess, false only
      // for errSecCSReqFailed, and nil for any other signing/validity error.
      XCTAssertEqual(StartupHelperWorkProbe.requirementMatch(for: errSecSuccess), true)
      XCTAssertEqual(StartupHelperWorkProbe.requirementMatch(for: errSecCSReqFailed), false)
      XCTAssertNil(StartupHelperWorkProbe.requirementMatch(for: errSecCSUnsigned))
      XCTAssertNil(StartupHelperWorkProbe.requirementMatch(for: errSecCSStaticCodeChanged))
    }

    func testRemovalSheetStartGateBlocksUnverifiedLiveHelperAndAvoidsWakingStoppedOutdatedHelper()
      throws
    {
      let resize = ActiveAPFSResizeProcess(
        pid: 42, startTime: nil, storeIdentifier: "disk0s2", targetBytes: nil,
        commandLine: "/usr/sbin/diskutil apfs resizeContainer disk0s2 0"
      )
      // Live unqueryable helper MUST refuse (.helperWorkUnknown) at precheck.
      XCTAssertEqual(
        RemovalSheetStartGate.evaluate(
          helperObservation: .init(work: .unknown, helperLoadedButStopped: false),
          resizeState: .none,
          canInstall: true,
          installedMatchesCurrentApp: { false }
        ),
        .helperWorkUnknown
      )
      // Unreadable resize probe returns .resizeStatusUnknown (no restart advice) even if helper is unknown.
      XCTAssertEqual(
        RemovalSheetStartGate.evaluate(
          helperObservation: .init(work: .unknown, helperLoadedButStopped: false),
          resizeState: .probeFailed,
          canInstall: true,
          installedMatchesCurrentApp: { false }
        ),
        .resizeStatusUnknown
      )
      // Active resize or working helper returns .busy.
      XCTAssertEqual(
        RemovalSheetStartGate.evaluate(
          helperObservation: .init(work: .idle, helperLoadedButStopped: true),
          resizeState: .active([resize]),
          canInstall: true,
          installedMatchesCurrentApp: { false }
        ),
        .busy
      )
      XCTAssertEqual(
        RemovalSheetStartGate.evaluate(
          helperObservation: .init(work: .working, helperLoadedButStopped: false),
          resizeState: .none,
          canInstall: true,
          installedMatchesCurrentApp: { true }
        ),
        .busy
      )
      // Self-installing build (`canInstall: true`) with a stopped incompatible helper
      // (different build, different signing hash, or different pinned client CDHash)
      // routes straight to credentials without waking the helper via XPC ping.
      XCTAssertEqual(
        RemovalSheetStartGate.evaluate(
          helperObservation: .init(work: .idle, helperLoadedButStopped: true),
          resizeState: .none,
          canInstall: true,
          installedMatchesCurrentApp: { false }
        ),
        .stoppedOutdatedHelperNeedsCredentials
      )
      // Package-managed build (`canInstall: false`) preserves the existing scan
      // path even when the stopped helper binary differs.
      XCTAssertEqual(
        RemovalSheetStartGate.evaluate(
          helperObservation: .init(work: .idle, helperLoadedButStopped: true),
          resizeState: .none,
          canInstall: false,
          installedMatchesCurrentApp: { false }
        ),
        .proceedToProbe
      )
      // Stopped matching helper or live idle current helper proceeds to probe.
      XCTAssertEqual(
        RemovalSheetStartGate.evaluate(
          helperObservation: .init(work: .idle, helperLoadedButStopped: true),
          resizeState: .none,
          canInstall: true,
          installedMatchesCurrentApp: { true }
        ),
        .proceedToProbe
      )
      XCTAssertEqual(
        RemovalSheetStartGate.evaluate(
          helperObservation: .init(work: .idle, helperLoadedButStopped: false),
          resizeState: .none,
          canInstall: true,
          installedMatchesCurrentApp: { true }
        ),
        .proceedToProbe
      )

      // Passive startup status override prevents inspectRecoveryAccount() and
      // checkWhetherHelperIsSwitchedOff() from waking a stopped incompatible helper.
      XCTAssertEqual(
        StartupHelperWorkProbe.passiveHelperStatus(
          observation: .init(work: .idle, helperLoadedButStopped: true),
          canInstall: true,
          installedMatchesCurrentApp: { false }
        ),
        .outdated
      )
      XCTAssertNil(
        StartupHelperWorkProbe.passiveHelperStatus(
          observation: .init(work: .idle, helperLoadedButStopped: true),
          canInstall: true,
          installedMatchesCurrentApp: { true }
        )
      )
      XCTAssertNil(
        StartupHelperWorkProbe.passiveHelperStatus(
          observation: .init(work: .idle, helperLoadedButStopped: true),
          canInstall: false,
          installedMatchesCurrentApp: { false }
        )
      )
      XCTAssertEqual(
        StartupHelperWorkProbe.passiveHelperStatus(
          observation: .init(work: .unknown, helperLoadedButStopped: false),
          canInstall: true,
          installedMatchesCurrentApp: { true }
        ),
        .busy
      )

      // Optional startup recovery lookup MUST skip waking any stopped
      // incompatible helper even for package-managed builds (`canInstall == false`),
      // and must skip active/unknown helper states.
      XCTAssertTrue(
        StartupHelperWorkProbe.shouldSkipOptionalRecoveryLookup(
          observation: .init(work: .idle, helperLoadedButStopped: true),
          installedMatchesCurrentApp: { false }
        )
      )
      XCTAssertFalse(
        StartupHelperWorkProbe.shouldSkipOptionalRecoveryLookup(
          observation: .init(work: .idle, helperLoadedButStopped: true),
          installedMatchesCurrentApp: { true }
        )
      )
      XCTAssertTrue(
        StartupHelperWorkProbe.shouldSkipOptionalRecoveryLookup(
          observation: .init(work: .unknown, helperLoadedButStopped: false),
          installedMatchesCurrentApp: { true }
        )
      )

      // Removal RPC guard refuses sending removal() on self-installing builds
      // if installed helper identity still mismatches after ensureCurrent (e.g.
      // two same-team builds with equal CFBundleVersion).
      XCTAssertFalse(
        RemovalSheetStartGate.canSendRemovalRPC(
          canInstall: true,
          installedMatchesCurrentApp: { false }
        )
      )
      XCTAssertTrue(
        RemovalSheetStartGate.canSendRemovalRPC(
          canInstall: true,
          installedMatchesCurrentApp: { true }
        )
      )
      XCTAssertTrue(
        RemovalSheetStartGate.canSendRemovalRPC(
          canInstall: false,
          installedMatchesCurrentApp: { false }
        )
      )

      // File-level verification of installedHelperMatchesCurrentApp: compares
      // helper binary SHA-256 AND requires a nonempty LaunchDaemon clientRequirement.
      let tempRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("helper-match-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: tempRoot) }

      let label = "com.example.helper"
      let appBundle = tempRoot.appendingPathComponent("App.app", isDirectory: true)
      let launchServices = appBundle.appendingPathComponent(
        "Contents/Library/LaunchServices", isDirectory: true
      )
      try FileManager.default.createDirectory(at: launchServices, withIntermediateDirectories: true)
      let bundledBinary = launchServices.appendingPathComponent(label)
      let installedBinary = tempRoot.appendingPathComponent("installed-helper")
      let daemonPlist = tempRoot.appendingPathComponent("\(label).plist")

      try Data("helper-v1-sig-A".utf8).write(to: bundledBinary)
      try Data("helper-v1-sig-A".utf8).write(to: installedBinary)

      func writePlist(clientRequirement: String?) throws {
        var plist: [String: Any] = ["Program": installedBinary.path]
        if let clientRequirement {
          plist["EnvironmentVariables"] = [
            InstallerProductIdentity.clientRequirementEnvironmentVariable: clientRequirement
          ]
        }
        let data = try PropertyListSerialization.data(
          fromPropertyList: plist, format: .xml, options: 0
        )
        try data.write(to: daemonPlist)
      }

      // Missing or empty client requirement MUST return false (helper exits
      // before opening its XPC listener without a nonempty requirement).
      try writePlist(clientRequirement: nil)
      XCTAssertFalse(
        StartupHelperWorkProbe.installedHelperMatchesCurrentApp(
          bundleURL: appBundle,
          label: label,
          launchDaemonPath: daemonPlist.path,
          satisfiesClientRequirement: { _, _ in true }
        )
      )
      try writePlist(clientRequirement: "")
      XCTAssertFalse(
        StartupHelperWorkProbe.installedHelperMatchesCurrentApp(
          bundleURL: appBundle,
          label: label,
          launchDaemonPath: daemonPlist.path,
          satisfiesClientRequirement: { _, _ in true }
        )
      )

      // Different binary bytes (even with equal CFBundleVersion & valid req) -> mismatch!
      try Data("helper-v1-sig-B".utf8).write(to: installedBinary)
      try writePlist(clientRequirement: "identifier \"app\" and cdhash H\"deadbeef\"")
      XCTAssertFalse(
        StartupHelperWorkProbe.installedHelperMatchesCurrentApp(
          bundleURL: appBundle,
          label: label,
          launchDaemonPath: daemonPlist.path,
          satisfiesClientRequirement: { _, _ in true }
        )
      )

      // Identical binary + nonempty client requirement satisfied vs rejected.
      try Data("helper-v1-sig-A".utf8).write(to: installedBinary)
      XCTAssertTrue(
        StartupHelperWorkProbe.installedHelperMatchesCurrentApp(
          bundleURL: appBundle,
          label: label,
          launchDaemonPath: daemonPlist.path,
          satisfiesClientRequirement: { _, _ in true }
        )
      )
      XCTAssertFalse(
        StartupHelperWorkProbe.installedHelperMatchesCurrentApp(
          bundleURL: appBundle,
          label: label,
          launchDaemonPath: daemonPlist.path,
          satisfiesClientRequirement: { _, _ in false }
        )
      )

      // Live XPC peer cdhash pinning: wraps base requirement with the bundled
      // helper's exact cdhash, fails closed on missing/unsigned/malformed inputs,
      // and matches only the exact signed binary via Security framework.
      let pinnedSynthetic = StartupHelperWorkProbe.bundledHelperPinnedCodeSigningRequirement(
        baseRequirement: "identifier \"com.omarchy.apple-installer.helper\"",
        bundleURL: appBundle,
        label: label,
        codeHashResolver: { _ in "0123456789abcdef0123456789abcdef01234567" }
      )
      XCTAssertEqual(
        pinnedSynthetic,
        "(identifier \"com.omarchy.apple-installer.helper\") and cdhash H\"0123456789abcdef0123456789abcdef01234567\""
      )
      XCTAssertNil(
        StartupHelperWorkProbe.bundledHelperPinnedCodeSigningRequirement(
          baseRequirement: "",
          bundleURL: appBundle,
          label: label,
          codeHashResolver: { _ in "0123456789abcdef0123456789abcdef01234567" }
        )
      )
      XCTAssertNil(
        StartupHelperWorkProbe.bundledHelperPinnedCodeSigningRequirement(
          baseRequirement: "not valid syntax ((",
          bundleURL: appBundle,
          label: label,
          codeHashResolver: { _ in "0123456789abcdef0123456789abcdef01234567" }
        )
      )
      XCTAssertNil(
        StartupHelperWorkProbe.bundledHelperPinnedCodeSigningRequirement(
          baseRequirement: "identifier \"com.omarchy.apple-installer.helper\"",
          bundleURL: appBundle,
          label: label,
          codeHashResolver: { _ in nil }
        )
      )
      XCTAssertNil(
        StartupHelperWorkProbe.bundledHelperPinnedCodeSigningRequirement(
          baseRequirement: "identifier \"com.omarchy.apple-installer.helper\"",
          bundleURL: appBundle,
          label: label,
          codeHashResolver: { _ in "0123456789abcdef" }
        )
      )
      XCTAssertNil(
        StartupHelperWorkProbe.bundledHelperPinnedCodeSigningRequirement(
          baseRequirement: "identifier \"com.omarchy.apple-installer.helper\"",
          bundleURL: appBundle,
          label: label,
          codeHashResolver: { _ in "not-hex!" }
        )
      )

      // Real Security framework round-trip using Apple-signed /usr/bin/true vs /bin/ls:
      // real staticCodeHash pins strictly to /usr/bin/true's cdhash, passes
      // AuthenticatedEngineXPCSubmitter validation, and rejects /bin/ls.
      let trueCopyBundle = tempRoot.appendingPathComponent("RealSig.app", isDirectory: true)
      let trueLaunchServices = trueCopyBundle.appendingPathComponent(
        "Contents/Library/LaunchServices", isDirectory: true
      )
      try FileManager.default.createDirectory(
        at: trueLaunchServices, withIntermediateDirectories: true
      )
      let copiedTrue = trueLaunchServices.appendingPathComponent("com.apple.true")
      try FileManager.default.copyItem(
        at: URL(fileURLWithPath: "/usr/bin/true"), to: copiedTrue
      )
      let realPinned = try XCTUnwrap(
        StartupHelperWorkProbe.bundledHelperPinnedCodeSigningRequirement(
          baseRequirement: "anchor apple",
          bundleURL: trueCopyBundle,
          label: "com.apple.true"
        )
      )
      XCTAssertNoThrow(
        try AuthenticatedEngineXPCSubmitter(
          machServiceName: InstallerProductIdentity.helperIdentifier,
          helperCodeSigningRequirement: realPinned
        )
      )
      var parsedReq: SecRequirement?
      XCTAssertEqual(
        SecRequirementCreateWithString(realPinned as CFString, [], &parsedReq),
        errSecSuccess
      )
      var trueCode: SecStaticCode?
      XCTAssertEqual(
        SecStaticCodeCreateWithPath(copiedTrue as CFURL, [], &trueCode), errSecSuccess
      )
      XCTAssertEqual(SecStaticCodeCheckValidity(trueCode!, [], parsedReq), errSecSuccess)
      var lsCode: SecStaticCode?
      XCTAssertEqual(
        SecStaticCodeCreateWithPath(URL(fileURLWithPath: "/bin/ls") as CFURL, [], &lsCode),
        errSecSuccess
      )
      XCTAssertNotEqual(SecStaticCodeCheckValidity(lsCode!, [], parsedReq), errSecSuccess)
    }

    func testRemovalXPCDeliveryBoundaryDirectEndpointAndCodeSigningMismatch() async throws {
      let selfHash = try Self.currentProcessCodeHash()
      let flippedFirst = selfHash.first == "0" ? "1" : "0"
      let wrongHash = flippedFirst + selfHash.dropFirst()
      let matchingRequirement = "cdhash H\"\(selfHash)\""
      let mismatchedRequirement = "cdhash H\"\(wrongHash)\""
      let authorization = try MachineOwnerAuthorization(
        username: "admin", password: Data("test-secret".utf8)
      )
      let sampleTicket = OmarchyRemovalTicket(
        id: UUID(),
        kind: .freeSpace,
        reclaimBytes: 152_000_000_000,
        macOSBytesAfter: 994_000_000_000
      )

      // 1. Verified peer with direct anonymous endpoint: bootstrap only hands out
      // the anonymous endpoint, and ping + credentialed removal run on that direct
      // peer connection.
      do {
        let directService = FakeRemovalXPCService(replyMessage: "verified-direct")
        let directHost = TestXPCListenerHost(service: directService)
        defer { directHost.invalidate() }
        let bootstrapService = FakeRemovalXPCService(
          replyMessage: "bootstrap-must-not-run-removal",
          directEndpoint: directHost.endpoint
        )
        let bootstrapHost = TestXPCListenerHost(service: bootstrapService)
        defer { bootstrapHost.invalidate() }

        let factoryCalls = LockedInt()
        let submitter = try AuthenticatedEngineXPCSubmitter(
          machServiceName: InstallerProductIdentity.helperIdentifier,
          helperCodeSigningRequirement: matchingRequirement,
          requireDirectRemovalEndpoint: true,
          connectionFactory: {
            factoryCalls.increment()
            return NSXPCConnection(listenerEndpoint: bootstrapHost.endpoint)
          }
        )
        let reply = try await submitter.removal(
          ticket: sampleTicket,
          confirmation: sampleTicket.confirmation,
          authorization: authorization
        )
        XCTAssertEqual(reply.message, "verified-direct")
        XCTAssertEqual(factoryCalls.value, 1)
        XCTAssertEqual(bootstrapService.removalEndpointCalls, 1)
        XCTAssertEqual(bootstrapService.removalCalls, 0)
        XCTAssertEqual(directService.pingCalls, 1)
        XCTAssertEqual(directService.removalCalls, 1)
        XCTAssertEqual(directService.lastUsername, "admin")
      }

      // 2. Mismatched peer CDHash: macOS XPC rejects the removalEndpoint reply
      // with Cocoa error 4102 -> exact `.peerCodeSigningMismatch` and ZERO
      // removal RPC / credential delivery.
      do {
        let directService = FakeRemovalXPCService(replyMessage: "unreachable")
        let directHost = TestXPCListenerHost(service: directService)
        defer { directHost.invalidate() }
        let bootstrapService = FakeRemovalXPCService(
          replyMessage: "unreachable",
          directEndpoint: directHost.endpoint
        )
        let bootstrapHost = TestXPCListenerHost(service: bootstrapService)
        defer { bootstrapHost.invalidate() }

        let submitter = try AuthenticatedEngineXPCSubmitter(
          machServiceName: InstallerProductIdentity.helperIdentifier,
          helperCodeSigningRequirement: mismatchedRequirement,
          requireDirectRemovalEndpoint: true,
          connectionFactory: {
            NSXPCConnection(listenerEndpoint: bootstrapHost.endpoint)
          }
        )
        do {
          _ = try await submitter.removal(
            ticket: sampleTicket,
            confirmation: sampleTicket.confirmation,
            authorization: authorization
          )
          XCTFail("Expected .peerCodeSigningMismatch")
        } catch let error as EngineXPCSubmissionError {
          XCTAssertEqual(error, .peerCodeSigningMismatch)
        }
        XCTAssertEqual(bootstrapService.removalCalls, 0)
        XCTAssertEqual(directService.removalCalls, 0)
        XCTAssertNil(directService.lastUsername)
      }

      // 3. Verified peer exits / is replaced immediately after handing out its
      // anonymous endpoint: the direct endpoint dies permanently in the kernel,
      // throws `.notSubmitted` (never `.peerCodeSigningMismatch`), and NEVER
      // sends credentials to the replacement listener.
      do {
        let deadDirectService = FakeRemovalXPCService(replyMessage: "dead-peer")
        let deadDirectHost = TestXPCListenerHost(service: deadDirectService)
        let replacementService = FakeRemovalXPCService(replyMessage: "replacement-peer")
        let replacementHost = TestXPCListenerHost(service: replacementService)
        defer { replacementHost.invalidate() }
        let bootstrapService = FakeRemovalXPCService(
          replyMessage: "bootstrap",
          directEndpoint: deadDirectHost.endpoint,
          onRemovalEndpoint: {
            deadDirectHost.invalidate()
          }
        )
        let bootstrapHost = TestXPCListenerHost(service: bootstrapService)
        defer { bootstrapHost.invalidate() }

        let factoryCalls = LockedInt()
        let submitter = try AuthenticatedEngineXPCSubmitter(
          machServiceName: InstallerProductIdentity.helperIdentifier,
          helperCodeSigningRequirement: matchingRequirement,
          requireDirectRemovalEndpoint: true,
          connectionFactory: {
            let count = factoryCalls.incrementAndGet()
            let target = count == 1 ? bootstrapHost.endpoint : replacementHost.endpoint
            return NSXPCConnection(listenerEndpoint: target)
          }
        )
        do {
          _ = try await submitter.removal(
            ticket: sampleTicket,
            confirmation: sampleTicket.confirmation,
            authorization: authorization
          )
          XCTFail("Expected .notSubmitted when direct endpoint dies")
        } catch let error as EngineXPCSubmissionError {
          XCTAssertEqual(error, .notSubmitted)
        }
        XCTAssertEqual(factoryCalls.value, 1)
        XCTAssertEqual(deadDirectService.removalCalls, 0)
        XCTAssertEqual(replacementService.removalCalls, 0)
        XCTAssertNil(replacementService.lastUsername)
      }

      // 4. Fallback (`requireDirectRemovalEndpoint: false`): reuses ONE single
      // connection for `ping` + `removal` (factory called once), and still
      // maps code-signing failure on `ping` to `.peerCodeSigningMismatch`.
      do {
        let fallbackService = FakeRemovalXPCService(replyMessage: "single-conn-ok")
        let fallbackHost = TestXPCListenerHost(service: fallbackService)
        defer { fallbackHost.invalidate() }

        let factoryCalls = LockedInt()
        let matchingSubmitter = try AuthenticatedEngineXPCSubmitter(
          machServiceName: InstallerProductIdentity.helperIdentifier,
          helperCodeSigningRequirement: matchingRequirement,
          requireDirectRemovalEndpoint: false,
          connectionFactory: {
            factoryCalls.increment()
            return NSXPCConnection(listenerEndpoint: fallbackHost.endpoint)
          }
        )
        let reply = try await matchingSubmitter.removal(
          ticket: sampleTicket,
          confirmation: sampleTicket.confirmation,
          authorization: authorization
        )
        XCTAssertEqual(reply.message, "single-conn-ok")
        XCTAssertEqual(factoryCalls.value, 1)
        XCTAssertEqual(fallbackService.pingCalls, 1)
        XCTAssertEqual(fallbackService.removalCalls, 1)

        let mismatchedSubmitter = try AuthenticatedEngineXPCSubmitter(
          machServiceName: InstallerProductIdentity.helperIdentifier,
          helperCodeSigningRequirement: mismatchedRequirement,
          requireDirectRemovalEndpoint: false,
          connectionFactory: {
            NSXPCConnection(listenerEndpoint: fallbackHost.endpoint)
          }
        )
        do {
          _ = try await mismatchedSubmitter.removal(
            ticket: sampleTicket,
            confirmation: sampleTicket.confirmation,
            authorization: authorization
          )
          XCTFail("Expected .peerCodeSigningMismatch on fallback ping")
        } catch let error as EngineXPCSubmissionError {
          XCTAssertEqual(error, .peerCodeSigningMismatch)
        }
        XCTAssertEqual(fallbackService.removalCalls, 1)
      }

      // 5. Real `AuthenticatedEngineXPCListenerDelegate` end-to-end: exercises
      // its process-scoped anonymous `directListener` (with server-side client
      // code-signing requirement) + `AuthenticatedEngineXPCSubmitter` (with
      // client-side peer CDHash requirement) for both review and confirmation.
      do {
        let root = FileManager.default.temporaryDirectory
          .appendingPathComponent(
            "omarchy-real-xpc-delegate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
          at: root,
          withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = FakeRemovalDisk(
          RemovalFixtures.converged(), install: RemovalFixtures.convergedInstall)
        let server = ClosedEngineHelperServer(
          workingDirectory: root,
          executor: UnusedXPCTestExecutor(),
          credentialValidator: AcceptingXPCTestCredentials(),
          removalDisks: disk,
          removalAdminValidator: { _ in }
        )
        let delegate = try AuthenticatedEngineXPCListenerDelegate(
          clientCodeSigningRequirement: matchingRequirement,
          server: server,
          helperVersion: "99"
        )
        let bootstrapListener = NSXPCListener.anonymous()
        bootstrapListener.setConnectionCodeSigningRequirement(matchingRequirement)
        bootstrapListener.delegate = delegate
        bootstrapListener.activate()
        defer { bootstrapListener.invalidate() }

        let bootstrapEndpoint = bootstrapListener.endpoint
        let submitter = try AuthenticatedEngineXPCSubmitter(
          machServiceName: InstallerProductIdentity.helperIdentifier,
          helperCodeSigningRequirement: matchingRequirement,
          requireDirectRemovalEndpoint: true,
          connectionFactory: {
            NSXPCConnection(listenerEndpoint: bootstrapEndpoint)
          }
        )
        let review = try await submitter.removal()
        let issuedTicket = try XCTUnwrap(review.ticket)
        let confirmed = try await submitter.removal(
          ticket: issuedTicket,
          confirmation: issuedTicket.confirmation,
          authorization: authorization
        )
        XCTAssertTrue(confirmed.completed)
        XCTAssertFalse(confirmed.requiresReview)
      }

      // 6. Mid-removal disconnect after helper receives `removal(...)`: the
      //    direct anonymous connection drops without replying; `removal` throws
      //    `.connectionFailed` promptly (never hanging), and the app can still
      //    probe `removalFinalization(ticket:)` over a fresh connection.
      do {
        final class DropBox: @unchecked Sendable {
          private let lock = NSLock()
          private var action: (@Sendable () -> Void)?
          func set(_ fn: @escaping @Sendable () -> Void) { lock.withLock { action = fn } }
          func fire() {
            let fn = lock.withLock { action }
            fn?()
          }
        }
        let dropBox = DropBox()
        let disconnectingDirectService = FakeRemovalXPCService(
          replyMessage: "never-replied",
          onRemoval: {
            dropBox.fire()
            return false
          },
          finalizationStatus: .finalized
        )
        let disconnectingDirectHost = TestXPCListenerHost(service: disconnectingDirectService)
        defer { disconnectingDirectHost.invalidate() }
        dropBox.set { [weak disconnectingDirectHost] in
          disconnectingDirectHost?.dropLatestConnection()
        }

        let bootstrapService = FakeRemovalXPCService(
          replyMessage: "bootstrap-should-not-run-removal",
          directEndpoint: disconnectingDirectHost.endpoint,
          finalizationStatus: .finalized
        )
        let bootstrapHost = TestXPCListenerHost(service: bootstrapService)
        defer { bootstrapHost.invalidate() }

        let bootstrapEndpoint = bootstrapHost.endpoint
        let submitter = try AuthenticatedEngineXPCSubmitter(
          machServiceName: InstallerProductIdentity.helperIdentifier,
          helperCodeSigningRequirement: matchingRequirement,
          requireDirectRemovalEndpoint: true,
          connectionFactory: {
            NSXPCConnection(listenerEndpoint: bootstrapEndpoint)
          }
        )
        let ticket = OmarchyRemovalTicket(
          id: UUID(), kind: .freeSpace, reclaimBytes: 10 << 30, macOSBytesAfter: 500 << 30)
        do {
          _ = try await submitter.removal(
            ticket: ticket,
            confirmation: ticket.confirmation,
            authorization: authorization
          )
          XCTFail("Expected .connectionFailed when peer disconnects mid-removal")
        } catch EngineXPCSubmissionError.connectionFailed {
          // Expected: interruption/invalidation resumed the pending removal promptly.
        }
        XCTAssertEqual(disconnectingDirectService.removalCalls, 1)
        XCTAssertEqual(bootstrapService.removalCalls, 0)
        let outcome = await submitter.removalFinalization(ticket: ticket.id)
        XCTAssertEqual(outcome, .finalized)
      }

      // 7. Task cancellation before dispatch (during pre-dispatch `ping`):
      //    returns `.notSubmitted` immediately (well before the 8s ping timeout),
      //    even when the peer subsequently releases a `true` ping reply, and
      //    sends ZERO removal RPC or credentials.
      do {
        let pingEntered = DispatchSemaphore(value: 0)
        let releasePing = DispatchSemaphore(value: 0)
        let stalledDirectService = FakeRemovalXPCService(
          replyMessage: "must-not-run",
          onPing: {
            pingEntered.signal()
            _ = releasePing.wait(timeout: .now() + 5)
            return true
          }
        )
        let stalledDirectHost = TestXPCListenerHost(service: stalledDirectService)
        defer { stalledDirectHost.invalidate() }
        let bootstrapService = FakeRemovalXPCService(
          replyMessage: "bootstrap",
          directEndpoint: stalledDirectHost.endpoint
        )
        let bootstrapHost = TestXPCListenerHost(service: bootstrapService)
        defer { bootstrapHost.invalidate() }

        let submitter = try AuthenticatedEngineXPCSubmitter(
          machServiceName: InstallerProductIdentity.helperIdentifier,
          helperCodeSigningRequirement: matchingRequirement,
          requireDirectRemovalEndpoint: true,
          connectionFactory: {
            NSXPCConnection(listenerEndpoint: bootstrapHost.endpoint)
          }
        )
        let started = Date()
        let task = Task<Void, any Error> {
          _ = try await submitter.removal(
            ticket: sampleTicket,
            confirmation: sampleTicket.confirmation,
            authorization: authorization
          )
        }
        XCTAssertEqual(pingEntered.wait(timeout: .now() + 5), .success)
        task.cancel()
        releasePing.signal()
        do {
          try await task.value
          XCTFail("Expected .notSubmitted when cancelled before dispatch")
        } catch let error as EngineXPCSubmissionError {
          XCTAssertEqual(error, .notSubmitted)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.0)
        XCTAssertEqual(stalledDirectService.pingCalls, 1)
        XCTAssertEqual(stalledDirectService.removalCalls, 0)
        XCTAssertNil(stalledDirectService.lastUsername)
      }
    }

    private static func currentProcessCodeHash() throws -> String {
      var selfCode: SecCode?
      XCTAssertEqual(SecCodeCopySelf([], &selfCode), errSecSuccess)
      let code = try XCTUnwrap(selfCode)
      var staticCode: SecStaticCode?
      XCTAssertEqual(SecCodeCopyStaticCode(code, [], &staticCode), errSecSuccess)
      let resolvedStatic = try XCTUnwrap(staticCode)
      var info: CFDictionary?
      XCTAssertEqual(
        SecCodeCopySigningInformation(
          resolvedStatic, SecCSFlags(rawValue: kSecCSSigningInformation), &info
        ),
        errSecSuccess
      )
      let dict = try XCTUnwrap(info as? [String: Any])
      let digest = try XCTUnwrap(dict[kSecCodeInfoUnique as String] as? Data)
      XCTAssertFalse(digest.isEmpty)
      return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func sampleHost(
      physicalStoreSize: UInt64 = 994_662_584_320,
      containerCeiling: UInt64 = 994_662_584_320
    ) -> AppleSiliconHostInspection {
      AppleSiliconHostInspection(
        identity: AppleMacIdentity(
          model: "MacBookPro18,3",
          chip: "Apple M1 Pro",
          deviceIdentifier: "apple,j314s"
        ),
        eligibility: .requiresSignedCatalog,
        macOSVersion: "Version 26.2",
        powerSource: .ac,
        fileVaultEnabled: true,
        storage: APFSStorageInspection(
          containerIdentifier: "disk3",
          physicalStoreIdentifier: "disk0s2",
          isInternal: true,
          containerSizeBytes: containerCeiling,
          containerFreeBytes: 400_000_000_000,
          minimumPreferredSizeBytes: 300_000_000_000,
          physicalStoreSizeBytes: physicalStoreSize,
          containerCeilingBytes: containerCeiling
        )
      )
    }

    private static func sampleEngineOutput() throws -> HostInspectionGate.EngineInspectionOutput {
      let transcript =
        Data(
          """
          {"schema_version":1,"sequence":1,"type":"inspection","payload":{"device_identifier":"apple,j314s","support":"supported"}}
          """.utf8
        ) + Data([10])
      let validated = try AppleInstallerTrustCore().validateEngineTranscript(transcript)
      return HostInspectionGate.EngineInspectionOutput(validated: validated, transcript: transcript)
    }
  }

  private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = [String]()
    func recordHost() { lock.withLock { calls.append("host") } }
    func recordEngine() { lock.withLock { calls.append("engine") } }
    var hostCalls: Int { lock.withLock { calls.filter { $0 == "host" }.count } }
    var engineCalls: Int { lock.withLock { calls.filter { $0 == "engine" }.count } }
    var order: [String] { lock.withLock { calls } }
  }

  private final class MutableWorkState: @unchecked Sendable {
    private let lock = NSLock()
    private var state: InstallerHelperWorkObservation = .working
    var current: InstallerHelperWorkObservation {
      get { lock.withLock { state } }
      set { lock.withLock { state = newValue } }
    }
  }

  private final class LockedInt: @unchecked Sendable {
    private let lock = NSLock()
    private var raw = 0
    var value: Int { lock.withLock { raw } }
    func increment() { lock.withLock { raw += 1 } }
    func incrementAndGet() -> Int {
      lock.withLock {
        raw += 1
        return raw
      }
    }
  }

  private struct AcceptingXPCTestCredentials: MachineOwnerCredentialValidating {
    func validate(_ authorization: MachineOwnerAuthorization) throws {}
  }

  private struct UnusedXPCTestExecutor: ImportedEngineHandoffExecuting {
    func execute(
      _ package: ImportedEngineHandoffPackage,
      authorization: MachineOwnerAuthorization,
      operation: EngineHandoffOperation
    ) async throws -> Data {
      XCTFail("Unexpected install execution in removal XPC test")
      return Data()
    }
  }

  private final class TestXPCListenerHost: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let listener: NSXPCListener
    private let service: FakeRemovalXPCService
    private var latestConnection: NSXPCConnection?
    var endpoint: NSXPCListenerEndpoint { listener.endpoint }

    init(service: FakeRemovalXPCService) {
      self.listener = NSXPCListener.anonymous()
      self.service = service
      super.init()
      listener.delegate = self
      listener.activate()
    }

    func invalidate() {
      dropLatestConnection()
      listener.invalidate()
    }

    func dropLatestConnection() {
      let connection = lock.withLock { () -> NSXPCConnection? in
        let candidate = latestConnection
        latestConnection = nil
        return candidate
      }
      connection?.invalidate()
    }

    func listener(
      _ listener: NSXPCListener,
      shouldAcceptNewConnection newConnection: NSXPCConnection
    ) -> Bool {
      lock.withLock { latestConnection = newConnection }
      newConnection.exportedInterface = NSXPCInterface(with: ClosedEngineXPCService.self)
      newConnection.exportedObject = service
      newConnection.activate()
      return true
    }
  }

  private final class FakeRemovalXPCService: NSObject, ClosedEngineXPCService, @unchecked Sendable {
    private let lock = NSLock()
    private let replyMessage: String
    private let directEndpoint: NSXPCListenerEndpoint?
    private let onPing: (@Sendable () -> Bool)?
    private let onRemovalEndpoint: (@Sendable () -> Void)?
    private let onRemoval: (@Sendable () -> Bool)?
    private let finalizationStatus: RemovalFinalization
    private var _pingCalls = 0
    private var _removalEndpointCalls = 0
    private var _removalCalls = 0
    private var _lastUsername: String?

    var pingCalls: Int { lock.withLock { _pingCalls } }
    var removalEndpointCalls: Int { lock.withLock { _removalEndpointCalls } }
    var removalCalls: Int { lock.withLock { _removalCalls } }
    var lastUsername: String? { lock.withLock { _lastUsername } }

    init(
      replyMessage: String,
      directEndpoint: NSXPCListenerEndpoint? = nil,
      onPing: (@Sendable () -> Bool)? = nil,
      onRemovalEndpoint: (@Sendable () -> Void)? = nil,
      onRemoval: (@Sendable () -> Bool)? = nil,
      finalizationStatus: RemovalFinalization = .unknown
    ) {
      self.replyMessage = replyMessage
      self.directEndpoint = directEndpoint
      self.onPing = onPing
      self.onRemovalEndpoint = onRemovalEndpoint
      self.onRemoval = onRemoval
      self.finalizationStatus = finalizationStatus
    }

    func ping(reply: @escaping @Sendable (Bool) -> Void) {
      lock.withLock { _pingCalls += 1 }
      if let onPing, !onPing() {
        return
      }
      reply(true)
    }

    func helperVersion(reply: @escaping @Sendable (String) -> Void) {
      reply("1")
    }

    func recoveryAccount(
      action: String, ticket: String, username: String, password: Data,
      reply: @escaping @Sendable (Data?, NSError?) -> Void
    ) {
      reply(nil, nil)
    }

    func retirePackageInstalledApps(reply: @escaping @Sendable (String) -> Void) {
      reply("")
    }

    func prepareForReplacement(token: String, reply: @escaping @Sendable (Bool) -> Void) {
      reply(true)
    }

    func cancelReplacement(token: String, reply: @escaping @Sendable () -> Void) {
      reply()
    }

    func removalEndpoint(reply: @escaping @Sendable (NSXPCListenerEndpoint?) -> Void) {
      lock.withLock { _removalEndpointCalls += 1 }
      onRemovalEndpoint?()
      reply(directEndpoint)
    }

    func removal(
      ticket: String, confirmation: String, machineOwner: String, password: Data,
      reply: @escaping @Sendable (Data?, NSError?) -> Void
    ) {
      lock.withLock {
        _removalCalls += 1
        _lastUsername = machineOwner
      }
      if let onRemoval, !onRemoval() {
        return
      }
      let data = try? JSONEncoder().encode(OmarchyRemovalReply(message: replyMessage))
      reply(data, nil)
    }

    func removalFinalization(ticket: String, reply: @escaping @Sendable (String) -> Void) {
      reply(finalizationStatus.rawValue)
    }

    func submit(
      packageDirectory: FileHandle,
      operation: String,
      machineOwner: String,
      password: Data,
      reply: @escaping @Sendable (Data?, NSError?) -> Void
    ) {
      reply(nil, nil)
    }

    func writeInstallConf(
      document: Data,
      storeIdentifier: String,
      offsetBytes: UInt64,
      lengthBytes: UInt64,
      machineOwner: String,
      password: Data,
      reply: @escaping @Sendable (Data?, NSError?) -> Void
    ) {
      reply(nil, nil)
    }
  }
#endif
