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

    func testSub1GiBTrappedContainerSkipsEngineWithNilNotchAndPreservesTrailingFreeTopology()
      async throws
    {
      let counts = CallCounter()
      let partitionSize: UInt64 = 500_000_000_000
      let ceiling = partitionSize - (500 * 1_048_576)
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
#endif
