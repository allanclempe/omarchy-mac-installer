#if os(macOS)
  import Darwin
  import Foundation
  import XCTest

  @testable import OmarchyAppleInstallerTrustCore

  final class InstallerHelperProvisionerTests: XCTestCase {
    // MARK: Status

    func testRegistrationStatusFollowsTheJobFileAlone() {
      XCTAssertEqual(provisioner(FakeProbe(registered: false)).registrationStatus, .missing)
      // Registered counts as current without asking the helper.
      let unanswering = FakeProbe(registered: true, answering: false)
      XCTAssertEqual(provisioner(unanswering).registrationStatus, .current)
      XCTAssertEqual(unanswering.pings, 0)
    }

    func testProbeStatusClassifiesTheInstalledHelper() async {
      let cases: [(FakeProbe, String?, InstallerHelperStatus)] = [
        (FakeProbe(registered: false), "28", .missing),
        (FakeProbe(registered: true, answering: false), "28", .disabled),
        (FakeProbe(registered: true, answering: false, loaded: true), "28", .outdated),
        (FakeProbe(registered: true, answering: false, slow: true), "28", .busy),
        (FakeProbe(registered: true, version: "28"), "28", .current),
        (FakeProbe(registered: true, version: "27"), "28", .outdated),
        (FakeProbe(registered: true, version: nil), "28", .outdated),
        (FakeProbe(registered: true, version: nil), nil, .current),
      ]
      for (probe, bundled, expected) in cases {
        let status = await provisioner(probe, bundled: bundled).probeStatus()
        XCTAssertEqual(status, expected, "bundled \(bundled ?? "nil")")
      }
    }

    // MARK: ensureCurrent

    func testCurrentHelperNeedsNothing() async {
      let blesser = FakeBlesser()
      let outcome = await provisioner(
        FakeProbe(registered: true, version: "28"), blesser: blesser
      ).ensureCurrent(owner)
      XCTAssertEqual(outcome, .alreadyCurrent)
      XCTAssertEqual(blesser.calls, [])
    }

    func testMissingHelperIsInstalledSilently() async {
      let probe = FakeProbe(registered: false, installsVersion: "28")
      let blesser = FakeBlesser(silent: .blessed, installing: probe)
      let outcome = await provisioner(probe, blesser: blesser).ensureCurrent(owner)
      XCTAssertEqual(outcome, .installedSilently)
      XCTAssertEqual(blesser.calls, [.silent("owner")])
    }

    func testOutdatedHelperIsReplacedSilently() async {
      let probe = FakeProbe(registered: true, version: nil, installsVersion: "28")
      let blesser = FakeBlesser(silent: .blessed, installing: probe)
      let outcome = await provisioner(probe, blesser: blesser).ensureCurrent(owner)
      XCTAssertEqual(outcome, .installedSilently)
      XCTAssertEqual(blesser.calls, [.silent("owner")])
    }

    func testRefusedSilentRouteFallsBackToTheDialog() async {
      let probe = FakeProbe(registered: false, installsVersion: "28")
      let blesser = FakeBlesser(silent: .refused, dialog: .blessed, installing: probe)
      let outcome = await provisioner(probe, blesser: blesser).ensureCurrent(owner)
      XCTAssertEqual(outcome, .installedWithDialog)
      XCTAssertEqual(blesser.calls, [.silent("owner"), .dialog])
    }

    func testCancelledOrRefusedDialogIsReportedAsCancelled() async {
      for dialog in [InstallerHelperBlessResult.cancelled, .refused] {
        let blesser = FakeBlesser(silent: .refused, dialog: dialog)
        let outcome = await provisioner(FakeProbe(registered: false), blesser: blesser)
          .ensureCurrent(owner)
        XCTAssertEqual(outcome, .cancelled, "\(dialog)")
      }
    }

    func testWrongPasswordIsRejectedBeforeAnyInstallation() async {
      let probe = FakeProbe(registered: false)
      let blesser = FakeBlesser(silent: .blessed)
      let outcome = await provisioner(
        probe, blesser: blesser, validator: FakeValidator(accepts: false)
      ).ensureCurrent(owner)
      XCTAssertEqual(outcome, .credentialsRejected)
      XCTAssertEqual(blesser.calls, [])
      XCTAssertEqual(probe.pings, 0)
    }

    func testSwitchedOffHelperIsLeftAlone() async {
      let blesser = FakeBlesser(silent: .blessed)
      let outcome = await provisioner(
        FakeProbe(registered: true, answering: false), blesser: blesser
      ).ensureCurrent(owner)
      XCTAssertEqual(outcome, .disabled)
      XCTAssertEqual(blesser.calls, [])
    }

    func testALoadedHelperThatRefusesThisAppIsReplacedNotReportedAsSwitchedOff() async {
      // Seen on the M3 Air: an earlier installer's helper stays loaded but only
      // accepts its own app.
      let probe = FakeProbe(
        registered: true, answering: false, loaded: true, installsVersion: "28")
      let blesser = FakeBlesser(silent: .blessed, installing: probe)
      let outcome = await provisioner(probe, blesser: blesser).ensureCurrent(owner)
      XCTAssertEqual(outcome, .installedSilently)
      XCTAssertEqual(blesser.calls, [.silent("owner")])
    }

    func testABusyHelperIsNeverReplacedMidJob() async {
      // Marcelo's review: a helper verifying a large payload answers late; a
      // re-bless would end its job.
      let blesser = FakeBlesser(silent: .blessed)
      for reenabling in [false, true] {
        let outcome = await provisioner(
          FakeProbe(registered: true, answering: false, slow: true), blesser: blesser
        ).ensureCurrent(owner, reenablingSwitchedOff: reenabling)
        XCTAssertEqual(outcome, .busy)
      }
      XCTAssertEqual(blesser.calls, [])
    }

    func testAStandardAccountCanUseAHelperThatIsAlreadyCurrent() async {
      let outcome = await provisioner(
        FakeProbe(registered: true, version: "28"), administrator: false
      ).ensureCurrent(owner)
      XCTAssertEqual(outcome, .alreadyCurrent)
    }

    func testAStandardAccountIsToldAnAdministratorIsNeededToInstall() async {
      let blesser = FakeBlesser(silent: .blessed)
      let outcome = await provisioner(
        FakeProbe(registered: false), blesser: blesser, administrator: false
      ).ensureCurrent(owner)
      XCTAssertEqual(outcome, .notAdministrator)
      XCTAssertEqual(blesser.calls, [])
    }

    func testAWorkingHelperOfAnotherBuildIsNotReplaced() async {
      // Second review: it answers instantly while its engine works; replacing
      // it would end the engine mid-operation.
      let blesser = FakeBlesser(silent: .blessed)
      let outcome = await provisioner(
        FakeProbe(registered: true, version: "27", replacement: false), blesser: blesser
      ).ensureCurrent(owner)
      XCTAssertEqual(outcome, .busy)
      XCTAssertEqual(blesser.calls, [])
    }

    func testAHelperThatAgreedIsReplacedAndNotReleased() async {
      let probe = FakeProbe(
        registered: true, version: "27", installsVersion: "28", replacement: true)
      let outcome = await provisioner(
        probe, blesser: FakeBlesser(silent: .blessed, installing: probe)
      ).ensureCurrent(owner)
      XCTAssertEqual(outcome, .installedSilently)
      XCTAssertEqual(probe.cancels, 0)
    }

    func testAHelperThatAgreedIsReleasedWhenTheReplacementDoesNotHappen() async {
      let probe = FakeProbe(registered: true, version: "27", replacement: true)
      let outcome = await provisioner(
        probe, blesser: FakeBlesser(silent: .refused, dialog: .cancelled)
      ).ensureCurrent(owner)
      XCTAssertEqual(outcome, .cancelled)
      XCTAssertEqual(probe.cancels, 1, "it takes work again")
    }

    func testAHelperThatCannotBeAskedIsNotReplacedWhileItsEngineRuns() async {
      // Third review: no answer is not proof of idleness.
      let blesser = FakeBlesser(silent: .blessed)
      let outcome = await provisioner(
        FakeProbe(registered: true, version: nil, replacement: nil, work: .working),
        blesser: blesser
      ).ensureCurrent(owner)
      XCTAssertEqual(outcome, .busy)
      XCTAssertEqual(blesser.calls, [])
    }

    func testAnotherInstallerIsAnyOtherProcessOfTheAppEvenFromTheSameBundle() {
      typealias Process = PackageInstalledAppRetirement.RunningProcess
      let app =
        "/Applications/\(InstallerProductIdentity.appName).app/Contents/MacOS/OmarchyAppleInstallerApp"
      let us: pid_t = 100
      let ours = Process(pid: us, path: app, name: "")
      func open(_ others: [Process]?) -> Bool? {
        SystemInstallerHelperProbe.anotherInstallerIsOpen(
          processes: others.map { [ours] + $0 }, own: us)
      }
      // Another user's copy of the very same bundle is another installer.
      XCTAssertEqual(open([Process(pid: 200, path: app, name: "")]), true)
      XCTAssertEqual(open([Process(pid: 300, path: "/usr/bin/true", name: "")]), false)
      // A live installer whose bundle was deleted or updated in place has no
      // readable path; its kernel name (16 characters) still gives it away.
      XCTAssertEqual(open([Process(pid: 400, path: nil, name: "OmarchyAppleInst")]), true)
      XCTAssertEqual(open([Process(pid: 500, path: nil, name: "node")]), false)
      // An unverified process list proves nothing.
      XCTAssertNil(open(nil))
    }

    func testLiveProcessesWithoutPathsThatAreNotInstallersDoNotBlock() {
      // As measured on a typical Mac: live node and codex processes whose
      // executables were replaced on disk have no readable path. Injected, so
      // the result doesn't depend on what else is open while tests run.
      typealias Process = PackageInstalledAppRetirement.RunningProcess
      let processes = [
        Process(pid: 100, path: "/usr/bin/true", name: ""),
        Process(pid: 200, path: nil, name: "node"),
        Process(pid: 300, path: nil, name: "codex"),
      ]
      XCTAssertEqual(
        SystemInstallerHelperProbe.anotherInstallerIsOpen(processes: processes, own: 100), false)
    }

    func testTheProcessListReadsHereAndIncludesThisProcess() throws {
      let processes = try XCTUnwrap(PackageInstalledAppRetirement.runningProcesses())
      XCTAssertTrue(processes.contains { $0.pid == getpid() })
    }

    func testAHelperWhoseWorkCannotBeSeenIsNotReplaced() async {
      // Fourth review: a failed inspection is not proof of idleness.
      let blesser = FakeBlesser(silent: .blessed)
      let outcome = await provisioner(
        FakeProbe(registered: true, version: nil, replacement: nil, work: .unknown),
        blesser: blesser
      ).ensureCurrent(owner)
      XCTAssertEqual(outcome, .busy)
      XCTAssertEqual(blesser.calls, [])
    }

    func testNothingIsReplacedIfTheHelperIsNoLongerClearAtTheLastCheck() async {
      // Third review: a hold must still be valid when the bless happens, after
      // however long the authorization took.
      let probe = FakeProbe(
        registered: true, version: "27", installsVersion: "28", replacement: true,
        laterReplacement: false)
      let blesser = FakeBlesser(silent: .blessed, installing: probe)
      let outcome = await provisioner(probe, blesser: blesser).ensureCurrent(owner)
      XCTAssertEqual(outcome, .busy)
      XCTAssertEqual(blesser.calls, [.silent("owner"), .declined])
      XCTAssertEqual(probe.cancels, 1)
    }

    func testCancelledTaskNeverRegistersTheHelper() async {
      let probe = FakeProbe(registered: false, installsVersion: "28")
      let blesser = FakeBlesser(silent: .blessed, installing: probe)
      let service = provisioner(probe, blesser: blesser)
      let authorization = owner
      let task = Task<InstallerHelperProvisioningOutcome, Never> {
        withUnsafeCurrentTask { $0?.cancel() }
        return await service.ensureCurrent(authorization)
      }
      let outcome = await task.value
      XCTAssertEqual(outcome, .cancelled)
      XCTAssertEqual(blesser.calls, [])
    }

    func testCancellationDuringFinalHoldCheckDeclinesRegistrationAndReleasesHold() async {
      let enteredSecondCheck = DispatchSemaphore(value: 0)
      let releaseSecondCheck = DispatchSemaphore(value: 0)
      let probe = FakeProbe(
        registered: true, version: "27", installsVersion: "28", replacement: true,
        laterReplacement: true,
        onLaterReplacement: {
          enteredSecondCheck.signal()
          _ = releaseSecondCheck.wait(timeout: .now() + 5)
        })
      let blesser = FakeBlesser(silent: .blessed, installing: probe)
      let service = provisioner(probe, blesser: blesser)
      let authorization = owner
      let task = Task<InstallerHelperProvisioningOutcome, Never> {
        await service.ensureCurrent(authorization)
      }
      XCTAssertEqual(enteredSecondCheck.wait(timeout: .now() + 5), .success)
      task.cancel()
      releaseSecondCheck.signal()
      let outcome = await task.value
      XCTAssertEqual(outcome, .cancelled)
      XCTAssertEqual(blesser.calls, [.silent("owner"), .declined])
      XCTAssertEqual(probe.cancels, 1)
    }

    func testAHoldWhoseReplyWasLostIsReleased() async {
      // Fourth review: the helper may have granted the hold before its reply
      // was lost; releasing by token keeps it from refusing work meanwhile.
      let probe = FakeProbe(registered: true, version: nil, replacement: nil, work: .working)
      let outcome = await provisioner(probe).ensureCurrent(owner)
      XCTAssertEqual(outcome, .busy)
      XCTAssertEqual(probe.cancels, 1)
    }

    func testAnOlderHelperThatCannotBeAskedIsStillReplaced() async {
      let probe = FakeProbe(registered: true, version: nil, installsVersion: "28", replacement: nil)
      let outcome = await provisioner(
        probe, blesser: FakeBlesser(silent: .blessed, installing: probe)
      ).ensureCurrent(owner)
      XCTAssertEqual(outcome, .installedSilently)
    }

    func testSwitchedOffHelperIsTurnedBackOnWhenThePersonChoseTo() async {
      let probe = FakeProbe(registered: true, answering: false, installsVersion: "28")
      let blesser = FakeBlesser(silent: .blessed, installing: probe)
      let outcome = await provisioner(probe, blesser: blesser)
        .ensureCurrent(owner, reenablingSwitchedOff: true)
      XCTAssertEqual(outcome, .installedSilently)
      XCTAssertEqual(blesser.calls, [.silent("owner")])
    }

    func testChoosingToTurnItBackOnStillChecksThePasswordFirst() async {
      let blesser = FakeBlesser(silent: .blessed)
      let outcome = await provisioner(
        FakeProbe(registered: true, answering: false), blesser: blesser,
        validator: FakeValidator(accepts: false)
      ).ensureCurrent(owner, reenablingSwitchedOff: true)
      XCTAssertEqual(outcome, .credentialsRejected)
      XCTAssertEqual(blesser.calls, [])
    }

    func testInstalledHelperThatDoesNotAnswerFails() async {
      let blesser = FakeBlesser(silent: .blessed)
      let outcome = await provisioner(FakeProbe(registered: false), blesser: blesser)
        .ensureCurrent(owner)
      guard case .failed = outcome else {
        return XCTFail("expected failure, got \(outcome)")
      }
    }

    func testBuildWithoutABlesserReportsUnavailable() async {
      let outcome = await provisioner(
        FakeProbe(registered: false), blesser: UnavailableInstallerHelperBlesser()
      ).ensureCurrent(owner)
      XCTAssertEqual(outcome, .unavailable)
    }

    func testFailedSilentInstallationIsNotRetriedWithTheDialog() async {
      let blesser = FakeBlesser(silent: .failed("launchd"))
      let outcome = await provisioner(FakeProbe(registered: false), blesser: blesser)
        .ensureCurrent(owner)
      XCTAssertEqual(outcome, .failed("launchd"))
      XCTAssertEqual(blesser.calls, [.silent("owner")])
    }

    func testHelperReportingAnotherBuildIsReplaced() async {
      let probe = FakeProbe(registered: true, version: "27", installsVersion: "28")
      let blesser = FakeBlesser(silent: .blessed, installing: probe)
      let outcome = await provisioner(probe, blesser: blesser, bundled: "28").ensureCurrent(owner)
      XCTAssertEqual(outcome, .installedSilently)
      XCTAssertEqual(blesser.calls, [.silent("owner")])
      let status = await provisioner(probe, bundled: "28").probeStatus()
      XCTAssertEqual(status, .current)
    }

    func testReplacementThatLeavesTheOldBuildAnsweringFails() async {
      let probe = FakeProbe(registered: true, version: nil, installsVersion: "27")
      let blesser = FakeBlesser(silent: .blessed, installing: probe)
      let outcome = await provisioner(probe, blesser: blesser, bundled: "28").ensureCurrent(owner)
      XCTAssertEqual(outcome, .failed("SMJobBless succeeded but another build still answers."))
    }

    // MARK: Housekeeping

    func testHousekeepingRunsOnceAfterAnInstall() async {
      let probe = FakeProbe(registered: true, version: nil, installsVersion: "28")
      let housekeeping = FakeHousekeeping()
      let outcome = await provisioner(
        probe, blesser: FakeBlesser(silent: .blessed, installing: probe), housekeeping: housekeeping
      ).ensureCurrent(owner)

      XCTAssertEqual(outcome, .installedSilently)
      await housekeeping.waitForCall()
      XCTAssertEqual(housekeeping.calls, 1)
    }

    func testHousekeepingDoesNotRunWhenNothingWasInstalled() async throws {
      let housekeeping = FakeHousekeeping()
      let current = await provisioner(
        FakeProbe(registered: true, version: "28"), housekeeping: housekeeping
      ).ensureCurrent(owner)
      let failed = await provisioner(
        FakeProbe(registered: false), blesser: FakeBlesser(silent: .failed("x")),
        housekeeping: housekeeping
      ).ensureCurrent(owner)

      XCTAssertEqual(current, .alreadyCurrent)
      XCTAssertEqual(failed, .failed("x"))
      try await Task.sleep(for: .milliseconds(100))
      XCTAssertEqual(housekeeping.calls, 0)
    }

    func testSlowHousekeepingNeverHoldsUpSetup() async {
      let probe = FakeProbe(registered: false, installsVersion: "28")
      let housekeeping = FakeHousekeeping(hangs: true)
      let started = Date()
      let outcome = await provisioner(
        probe, blesser: FakeBlesser(silent: .blessed, installing: probe), housekeeping: housekeeping
      ).ensureCurrent(owner)

      XCTAssertEqual(outcome, .installedSilently)
      XCTAssertLessThan(Date().timeIntervalSince(started), 1)
      housekeeping.release()
    }

    // MARK: Bundled version

    func testBundledVersionComesFromTheHelpersEmbeddedInfoPlist() throws {
      // A macOS tool that carries a linked Info.plist stands in for the helper.
      let donor = URL(fileURLWithPath: "/usr/bin/automator")
      guard
        let expected = (CFBundleCopyInfoDictionaryForURL(donor as CFURL) as? [String: Any])?[
          "CFBundleVersion"] as? String
      else {
        throw XCTSkip("no system tool with an embedded Info.plist")
      }
      let app = try makeAppBundle()
      defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
      try FileManager.default.copyItem(at: donor, to: helperURL(in: app))

      XCTAssertEqual(
        InstallerHelperProvisioner.bundledHelperVersion(in: try XCTUnwrap(Bundle(url: app))),
        expected)
    }

    func testBundledVersionIsNilWithoutAHelperOrItsVersion() throws {
      let app = try makeAppBundle()
      defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
      let bundle = try XCTUnwrap(Bundle(url: app))
      XCTAssertNil(InstallerHelperProvisioner.bundledHelperVersion(in: bundle))

      let script = helperURL(in: app)
      try Data("#!/bin/sh\n".utf8).write(to: script)
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
      XCTAssertNil(InstallerHelperProvisioner.bundledHelperVersion(in: bundle))
    }

    private func makeAppBundle() throws -> URL {
      let root = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
      let app = root.appendingPathComponent("Probe.app", isDirectory: true)
      let services = app.appendingPathComponent(
        "Contents/Library/LaunchServices", isDirectory: true)
      try FileManager.default.createDirectory(at: services, withIntermediateDirectories: true)
      let info = try PropertyListSerialization.data(
        fromPropertyList: ["CFBundleIdentifier": "probe.app", "CFBundlePackageType": "APPL"],
        format: .xml, options: 0)
      try info.write(to: app.appendingPathComponent("Contents/Info.plist"))
      return app
    }

    private func helperURL(in app: URL) -> URL {
      app.appendingPathComponent("Contents/Library/LaunchServices", isDirectory: true)
        .appendingPathComponent(InstallerProductIdentity.helperIdentifier, isDirectory: false)
    }

    // MARK: Shipping pieces

    func testSystemProbeChecksTheCanonicalSystemLaunchDaemonPath() {
      XCTAssertEqual(
        InstallerProductIdentity.systemLaunchDaemonPath,
        "/Library/LaunchDaemons/\(InstallerProductIdentity.helperIdentifier).plist"
      )
    }

    func testSystemProbeTreatsAnUnreachableHelperAsNotAnswering() async {
      let probe = SystemInstallerHelperProbe {
        try AuthenticatedEngineXPCSubmitter(
          machServiceName: "com.omarchy.apple-installer.test.absent",
          helperCodeSigningRequirement: #"identifier "com.omarchy.apple-installer.helper""#
        )
      }
      // Refused, not timed out: nothing is listening, so it is not "busy".
      let pinged = await probe.ping()
      let version = await probe.reportedVersion()
      XCTAssertEqual(pinged, .refused)
      XCTAssertNil(version)
    }

    func testSystemProbeTreatsAMissingConfigurationAsNotAnswering() async {
      struct NoConfiguration: Error {}
      let probe = SystemInstallerHelperProbe { throw NoConfiguration() }
      // Refused, not timed out: nothing is listening, so it is not "busy".
      let pinged = await probe.ping()
      let version = await probe.reportedVersion()
      XCTAssertEqual(pinged, .refused)
      XCTAssertNil(version)
    }

    // MARK: Durable active-job marker & mixed-version replacement / downgrade

    func testUnreachableHelperPerformingInProcessMutationWithNoChildIsDetectedViaDurableMarker()
      async throws
    {
      let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("helper-marker-test-\(UUID().uuidString)", isDirectory: true)
      let workDir = root.appendingPathComponent("state", isDirectory: true)
      try FileManager.default.createDirectory(
        at: workDir,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      defer { try? FileManager.default.removeItem(at: root) }

      let bootUUID = "11111111-2222-4333-8444-555555555555"
      let helperPID: pid_t = 4242
      let workState = HelperWorkState(
        workingDirectory: workDir,
        currentBootSessionUUID: { bootUUID },
        currentPID: { helperPID }
      )
      try workState.beginJob()

      // Helper is running (pid 4242) with ZERO child processes (future in-process mutation!).
      let whileWorking = SystemInstallerHelperProbe.observeWorkSnapshot(
        workingDirectory: workDir,
        expectedMarkerOwner: geteuid(),
        anotherInstallerIsOpen: { false },
        runLaunchctl: { _ in (0, "state = running\npid = \(helperPID)\n") },
        runPS: { (0, "1\n100\n") },
        currentBootSessionUUID: { bootUUID },
        isHelperProcessAlive: { _, _ in true }
      )
      XCTAssertEqual(whileWorking, .working)

      // Provisioner must refuse replacement when unreachable helper is observed working.
      let blesser = FakeBlesser(silent: .blessed)
      let busyOutcome = await provisioner(
        FakeProbe(
          registered: true, answering: false, loaded: true, installsVersion: "28",
          replacement: nil, work: whileWorking),
        blesser: blesser,
        bundled: "28"
      ).ensureCurrent(owner)
      XCTAssertEqual(busyOutcome, .busy)
      XCTAssertEqual(blesser.calls, [])

      // Once endJob() clears the durable marker, the idle helper may be replaced safely.
      workState.endJob()
      let whenIdle = SystemInstallerHelperProbe.observeWorkSnapshot(
        workingDirectory: workDir,
        expectedMarkerOwner: geteuid(),
        anotherInstallerIsOpen: { false },
        runLaunchctl: { _ in (0, "state = running\npid = \(helperPID)\n") },
        runPS: { (0, "1\n100\n") },
        currentBootSessionUUID: { bootUUID },
        isHelperProcessAlive: { _, _ in false }
      )
      XCTAssertEqual(whenIdle, .idle)

      let probe = FakeProbe(
        registered: true, answering: false, loaded: true, installsVersion: "28",
        replacement: nil, work: whenIdle)
      let replacedOutcome = await provisioner(
        probe,
        blesser: FakeBlesser(silent: .blessed, installing: probe),
        bundled: "28"
      ).ensureCurrent(owner)
      XCTAssertEqual(replacedOutcome, .installedSilently)
    }

    func testUnprivilegedFallbackReadsMirrorAndFailsClosedOnTampering()
      throws
    {
      let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("helper-mirror-test-\(UUID().uuidString)", isDirectory: true)
      let workDir = root.appendingPathComponent("state", isDirectory: true)
      try FileManager.default.createDirectory(
        at: workDir,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      defer {
        _ = Darwin.chmod(workDir.path, 0o700)
        try? FileManager.default.removeItem(at: root)
      }

      let bootUUID = "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE"
      let helperPID: pid_t = 5150
      try HelperActiveJobMarker.write(
        HelperActiveJobMarker(
          pid: helperPID,
          bootSessionUUID: bootUUID,
          startedAtUnixSeconds: Date().timeIntervalSince1970
        ),
        in: workDir
      )
      let mirrorURL = try XCTUnwrap(HelperActiveJobMarker.readableMirrorURL(for: workDir))

      // Simulate unprivileged app encountering root-only 0700 workingDirectory (EACCES).
      XCTAssertEqual(Darwin.chmod(workDir.path, 0o000), 0)
      let viaMirror = SystemInstallerHelperProbe.observeWorkSnapshot(
        workingDirectory: workDir,
        expectedMarkerOwner: geteuid(),
        anotherInstallerIsOpen: { false },
        runLaunchctl: { _ in (0, "state = running\npid = \(helperPID)\n") },
        runPS: { (0, "1\n") },
        currentBootSessionUUID: { bootUUID },
        isHelperProcessAlive: { _, _ in true }
      )
      XCTAssertEqual(viaMirror, .working)

      // World-writable mirror must fail closed as .unknown.
      XCTAssertEqual(Darwin.chmod(mirrorURL.path, 0o666), 0)
      let writableMirror = SystemInstallerHelperProbe.observeWorkSnapshot(
        workingDirectory: workDir,
        expectedMarkerOwner: geteuid(),
        anotherInstallerIsOpen: { false },
        runLaunchctl: { _ in (0, "state = running\npid = \(helperPID)\n") },
        runPS: { (0, "1\n") },
        currentBootSessionUUID: { bootUUID },
        isHelperProcessAlive: { _, _ in true }
      )
      XCTAssertEqual(writableMirror, .unknown)

      // Symlinked mirror must also fail closed as .unknown.
      let decoy = root.appendingPathComponent("decoy.json")
      try Data("{}".utf8).write(to: decoy)
      try FileManager.default.removeItem(at: mirrorURL)
      try FileManager.default.createSymbolicLink(at: mirrorURL, withDestinationURL: decoy)
      let symlinkMirror = SystemInstallerHelperProbe.observeWorkSnapshot(
        workingDirectory: workDir,
        expectedMarkerOwner: geteuid(),
        anotherInstallerIsOpen: { false },
        runLaunchctl: { _ in (0, "state = running\npid = \(helperPID)\n") },
        runPS: { (0, "1\n") },
        currentBootSessionUUID: { bootUUID },
        isHelperProcessAlive: { _, _ in true }
      )
      XCTAssertEqual(symlinkMirror, .unknown)
    }

    func testDurableMarkerHandlesPriorBootStaleCrashOrphanedHelperAndCorruptFiles() throws {
      let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("helper-stale-test-\(UUID().uuidString)", isDirectory: true)
      let workDir = root.appendingPathComponent("state", isDirectory: true)
      try FileManager.default.createDirectory(
        at: workDir,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      defer { try? FileManager.default.removeItem(at: root) }

      let priorBoot = "11111111-1111-4111-8111-111111111111"
      let currentBoot = "22222222-2222-4222-8222-222222222222"

      // 1. Stale marker from prior boot session -> .idle.
      try HelperActiveJobMarker.write(
        HelperActiveJobMarker(
          pid: 7777,
          bootSessionUUID: priorBoot,
          startedAtUnixSeconds: Date().timeIntervalSince1970 - 3600
        ),
        in: workDir
      )
      XCTAssertEqual(
        SystemInstallerHelperProbe.observeWorkSnapshot(
          workingDirectory: workDir,
          expectedMarkerOwner: geteuid(),
          anotherInstallerIsOpen: { false },
          runLaunchctl: { _ in (0, "state = running\npid = 7777\n") },
          runPS: { (0, "1\n") },
          currentBootSessionUUID: { currentBoot },
          isHelperProcessAlive: { _, _ in true }
        ),
        .idle
      )

      // 2. Same-boot crashed helper (marker PID != live PID and marker PID is dead) -> .idle.
      try HelperActiveJobMarker.write(
        HelperActiveJobMarker(
          pid: 8888,
          bootSessionUUID: currentBoot,
          startedAtUnixSeconds: Date().timeIntervalSince1970 - 60
        ),
        in: workDir
      )
      XCTAssertEqual(
        SystemInstallerHelperProbe.observeWorkSnapshot(
          workingDirectory: workDir,
          expectedMarkerOwner: geteuid(),
          anotherInstallerIsOpen: { false },
          runLaunchctl: { _ in (0, "state = running\npid = 9999\n") },
          runPS: { (0, "1\n") },
          currentBootSessionUUID: { currentBoot },
          isHelperProcessAlive: { _, _ in false }
        ),
        .idle
      )

      // 3. Same-boot live orphan helper PID even while launchd reports job unloaded (113) -> .working.
      XCTAssertEqual(
        SystemInstallerHelperProbe.observeWorkSnapshot(
          workingDirectory: workDir,
          expectedMarkerOwner: geteuid(),
          anotherInstallerIsOpen: { false },
          runLaunchctl: { _ in (113, "") },
          runPS: { (0, "1\n") },
          currentBootSessionUUID: { currentBoot },
          isHelperProcessAlive: { _, _ in true }
        ),
        .working
      )

      // 4. Corrupt primary marker -> fails closed as .unknown.
      let primary = HelperActiveJobMarker.markerURL(in: workDir)
      try Data("not-valid-json".utf8).write(to: primary)
      XCTAssertEqual(
        SystemInstallerHelperProbe.observeWorkSnapshot(
          workingDirectory: workDir,
          expectedMarkerOwner: geteuid(),
          anotherInstallerIsOpen: { false },
          runLaunchctl: { _ in (0, "state = running\npid = 9999\n") },
          runPS: { (0, "1\n") },
          currentBootSessionUUID: { currentBoot },
          isHelperProcessAlive: { _, _ in false }
        ),
        .unknown
      )
    }

    func testMixedVersionOldAppAndNewHelperReplacementAndDowngradeScenarios() async {
      // 1. Old app (build 27) attempting to downgrade a newer reachable WORKING helper (build 28)
      //    is refused via replacement hold (.busy) without invoking SMJobBless.
      do {
        let blesser = FakeBlesser(silent: .blessed)
        let outcome = await provisioner(
          FakeProbe(registered: true, version: "28", installsVersion: "28", replacement: false),
          blesser: blesser,
          bundled: "27"
        ).ensureCurrent(owner)
        XCTAssertEqual(outcome, .busy)
        XCTAssertEqual(blesser.calls, [])
      }

      // 2. Old app (build 27) attempting to downgrade a newer reachable IDLE helper (build 28):
      //    SMJobBless succeeds without replacing a higher CFBundleVersion, and confirmCurrent
      //    explicitly rejects the mismatch instead of treating build 28 as build 27.
      do {
        let probe = FakeProbe(
          registered: true, version: "28", installsVersion: "28", replacement: true)
        let blesser = FakeBlesser(silent: .blessed, installing: probe)
        let outcome = await provisioner(
          probe,
          blesser: blesser,
          bundled: "27"
        ).ensureCurrent(owner)
        XCTAssertEqual(outcome, .failed("SMJobBless succeeded but another build still answers."))
        XCTAssertEqual(blesser.calls, [.silent("owner")])
        XCTAssertEqual(probe.cancels, 1, "Failed downgrade must release its replacement hold")
      }

      // 3. New app (build 28) upgrading an unreachable legacy v2.4.2 helper (no active-job marker,
      //    no child processes, no other installer open) succeeds cleanly.
      do {
        let root = FileManager.default.temporaryDirectory
          .appendingPathComponent("legacy-v242-upgrade-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(
          at: root,
          withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let work = SystemInstallerHelperProbe.observeWorkSnapshot(
          workingDirectory: root,
          expectedMarkerOwner: geteuid(),
          anotherInstallerIsOpen: { false },
          runLaunchctl: { _ in (0, "state = running\npid = 31337\n") },
          runPS: { (0, "1\n100\n") }
        )
        XCTAssertEqual(work, .idle)

        let probe = FakeProbe(
          registered: true, answering: false, loaded: true, installsVersion: "28",
          replacement: nil, work: work)
        let outcome = await provisioner(
          probe,
          blesser: FakeBlesser(silent: .blessed, installing: probe),
          bundled: "28"
        ).ensureCurrent(owner)
        XCTAssertEqual(outcome, .installedSilently)
      }

      // 4. New app (build 28) encountering an unreachable legacy v2.4.2 helper whose Python child
      //    engine is still running refuses replacement (.busy).
      do {
        let root = FileManager.default.temporaryDirectory
          .appendingPathComponent("legacy-v242-child-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(
          at: root,
          withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let work = SystemInstallerHelperProbe.observeWorkSnapshot(
          workingDirectory: root,
          expectedMarkerOwner: geteuid(),
          anotherInstallerIsOpen: { false },
          runLaunchctl: { _ in (0, "state = running\npid = 31337\n") },
          runPS: { (0, "1\n31337\n") }
        )
        XCTAssertEqual(work, .working)

        let blesser = FakeBlesser(silent: .blessed)
        let outcome = await provisioner(
          FakeProbe(
            registered: true, answering: false, loaded: true, installsVersion: "28",
            replacement: nil, work: work),
          blesser: blesser,
          bundled: "28"
        ).ensureCurrent(owner)
        XCTAssertEqual(outcome, .busy)
        XCTAssertEqual(blesser.calls, [])
      }
      // 5. Incompatible client signing requirement (e.g. leftover dev .pkg cdhash plist):
      //    never wakes the stopped daemon over XPC before blessing, replaces cleanly when
      //    SMJobBless installs a matching build, and fails distinctly without waking the
      //    daemon if SMJobBless leaves the incompatible plist in place (e.g. downgrade).
      do {
        let upgradeProbe = FakeProbe(
          registered: true, answering: false, loaded: true, installsVersion: "28",
          work: .idle, clientRequirementMatches: false, installsMatchingClientRequirement: true)
        let statusBefore = await provisioner(upgradeProbe, bundled: "28").probeStatus()
        XCTAssertEqual(statusBefore, .outdated)
        XCTAssertEqual(upgradeProbe.pings, 0)

        let upgradeBlesser = FakeBlesser(silent: .blessed, installing: upgradeProbe)
        let upgraded = await provisioner(
          upgradeProbe,
          blesser: upgradeBlesser,
          bundled: "28"
        ).ensureCurrent(owner)
        XCTAssertEqual(upgraded, .installedSilently)
        XCTAssertEqual(upgradeBlesser.calls, [.silent("owner")])
        XCTAssertEqual(upgradeProbe.replacementCallCount, 0)
        XCTAssertEqual(upgradeProbe.cancels, 0)
        XCTAssertEqual(upgradeProbe.pings, 1, "Only confirmCurrent after bless may ping")

        let downgradeProbe = FakeProbe(
          registered: true, answering: false, loaded: true, installsVersion: nil,
          work: .idle, clientRequirementMatches: false, installsMatchingClientRequirement: false)
        let downgradeBlesser = FakeBlesser(silent: .blessed, installing: downgradeProbe)
        let downgraded = await provisioner(
          downgradeProbe,
          blesser: downgradeBlesser,
          bundled: "27"
        ).ensureCurrent(owner)
        XCTAssertEqual(downgraded, .incompatibleInstalledHelper)
        XCTAssertEqual(downgradeBlesser.calls, [.silent("owner")])
        XCTAssertEqual(downgradeProbe.pings, 0)
        XCTAssertEqual(downgradeProbe.replacementCallCount, 0)
        XCTAssertEqual(downgradeProbe.cancels, 0)

        let busyProbe = FakeProbe(
          registered: true, answering: false, loaded: true, installsVersion: "28",
          work: .working, clientRequirementMatches: false, installsMatchingClientRequirement: true)
        let busyBlesser = FakeBlesser(silent: .blessed, installing: busyProbe)
        let busyOutcome = await provisioner(
          busyProbe,
          blesser: busyBlesser,
          bundled: "28"
        ).ensureCurrent(owner)
        XCTAssertEqual(busyOutcome, .busy)
        XCTAssertEqual(busyBlesser.calls, [])
        XCTAssertEqual(busyProbe.pings, 0)
        XCTAssertEqual(busyProbe.replacementCallCount, 0)

        // If another installer replaces the incompatible plist with a matching
        // one before `confirm` runs, `stillClear()` acquires a replacement hold
        // and must release it when `observeWork()` declines the bless.
        let flippedProbe = FakeProbe(
          registered: true, answering: false, loaded: true, installsVersion: "28",
          replacement: true, work: .idle, laterWork: .working,
          clientRequirementMatches: false, installsMatchingClientRequirement: true)
        let flippedBlesser = FakeBlesser(
          silent: .blessed,
          installing: flippedProbe,
          beforeConfirm: { flippedProbe.setClientRequirementMatches(true) }
        )
        let flippedOutcome = await provisioner(
          flippedProbe,
          blesser: flippedBlesser,
          bundled: "28"
        ).ensureCurrent(owner)
        XCTAssertEqual(flippedOutcome, .busy)
        XCTAssertEqual(flippedProbe.replacementCallCount, 1)
        XCTAssertEqual(flippedProbe.cancels, 1)

        // Conversely, if a matching helper granted a replacement hold and
        // another build replaces the plist with an incompatible one before
        // blessing is cancelled, ensureCurrent must still release the hold
        // it acquired so the original helper does not refuse work for 2 min.
        let heldThenIncompatibleProbe = FakeProbe(
          registered: true, version: "27", installsVersion: "28",
          replacement: true, clientRequirementMatches: true)
        let heldThenIncompatibleBlesser = FakeBlesser(
          silent: .cancelled,
          installing: heldThenIncompatibleProbe,
          beforeConfirm: { heldThenIncompatibleProbe.setClientRequirementMatches(false) }
        )
        let heldThenIncompatibleOutcome = await provisioner(
          heldThenIncompatibleProbe,
          blesser: heldThenIncompatibleBlesser,
          bundled: "28"
        ).ensureCurrent(owner)
        XCTAssertEqual(heldThenIncompatibleOutcome, .cancelled)
        XCTAssertEqual(heldThenIncompatibleProbe.replacementCallCount, 1)
        XCTAssertEqual(heldThenIncompatibleProbe.cancels, 1)
      }
    }

    func testMissingOrUnregisteredHelperChecksObserveWorkBeforeAndDuringBless() async {
      // 1. Unregistered helper with active orphaned work (.working) refuses blessing immediately.
      do {
        let blesser = FakeBlesser(silent: .blessed)
        let outcome = await provisioner(
          FakeProbe(registered: false, installsVersion: "28", work: .working),
          blesser: blesser,
          bundled: "28"
        ).ensureCurrent(owner)
        XCTAssertEqual(outcome, .busy)
        XCTAssertEqual(blesser.calls, [])
      }

      // 2. Unregistered helper with unverifiable work (.unknown) fails closed as .busy.
      do {
        let blesser = FakeBlesser(silent: .blessed)
        let outcome = await provisioner(
          FakeProbe(registered: false, installsVersion: "28", work: .unknown),
          blesser: blesser,
          bundled: "28"
        ).ensureCurrent(owner)
        XCTAssertEqual(outcome, .busy)
        XCTAssertEqual(blesser.calls, [])
      }

      // 3. Unregistered helper that becomes busy between initial check and confirm declines bless.
      do {
        let probe = FakeProbe(
          registered: false, installsVersion: "28", work: .idle, laterWork: .working)
        let blesser = FakeBlesser(silent: .blessed, installing: probe)
        let outcome = await provisioner(
          probe,
          blesser: blesser,
          bundled: "28"
        ).ensureCurrent(owner)
        XCTAssertEqual(outcome, .busy)
        XCTAssertEqual(blesser.calls, [.silent("owner"), .declined])
      }

      // 4. Disabled/reappearing helper whose prepareForReplacement returns true while an
      //    orphaned active helper holds work (.working) must still decline blessing (.busy).
      do {
        let probe = FakeProbe(
          registered: true, answering: false, loaded: false, installsVersion: "28",
          replacement: true, work: .idle, laterWork: .working)
        let blesser = FakeBlesser(silent: .blessed, installing: probe)
        let outcome = await provisioner(
          probe,
          blesser: blesser,
          bundled: "28"
        ).ensureCurrent(owner, reenablingSwitchedOff: true)
        XCTAssertEqual(outcome, .busy)
        XCTAssertEqual(blesser.calls, [.silent("owner"), .declined])
      }
    }

    func testEmptyOrMalformedPSOutputFailsClosedAsUnknown() throws {
      let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("helper-ps-failclosed-\(UUID().uuidString)", isDirectory: true)
      let workDir = root.appendingPathComponent("state", isDirectory: true)
      try FileManager.default.createDirectory(
        at: workDir,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      defer { try? FileManager.default.removeItem(at: root) }

      // Empty `ps -axo ppid=` with status 0 must fail closed (.unknown), never .idle.
      XCTAssertEqual(
        SystemInstallerHelperProbe.observeWorkSnapshot(
          workingDirectory: workDir,
          expectedMarkerOwner: geteuid(),
          anotherInstallerIsOpen: { false },
          runLaunchctl: { _ in (0, "state = running\npid = 4242\n") },
          runPS: { (0, "") }
        ),
        .unknown
      )

      // Non-numeric / malformed `ps` output with status 0 must fail closed (.unknown).
      XCTAssertEqual(
        SystemInstallerHelperProbe.observeWorkSnapshot(
          workingDirectory: workDir,
          expectedMarkerOwner: geteuid(),
          anotherInstallerIsOpen: { false },
          runLaunchctl: { _ in (0, "state = running\npid = 4242\n") },
          runPS: { (0, "1\nnot-a-pid\n") }
        ),
        .unknown
      )
    }

    func testMirrorParentPermissionsPrimaryDirectoryPrivacyAndProcessIdentityFailClosed() throws {
      let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("helper-dir-privacy-\(UUID().uuidString)", isDirectory: true)
      let workDir = root.appendingPathComponent("state", isDirectory: true)
      try FileManager.default.createDirectory(
        at: workDir,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      defer {
        _ = Darwin.chmod(root.path, 0o700)
        _ = Darwin.chmod(workDir.path, 0o700)
        try? FileManager.default.removeItem(at: root)
      }

      let bootUUID = "33333333-4444-4555-8666-777777777777"
      try HelperActiveJobMarker.write(
        HelperActiveJobMarker(
          pid: 6161,
          bootSessionUUID: bootUUID,
          startedAtUnixSeconds: Date().timeIntervalSince1970
        ),
        in: workDir
      )

      // 1. Primary working directory with 0755 permissions must fail closed under strict read.
      XCTAssertEqual(Darwin.chmod(workDir.path, 0o755), 0)
      XCTAssertEqual(
        SystemInstallerHelperProbe.observeWorkSnapshot(
          workingDirectory: workDir,
          expectedMarkerOwner: geteuid(),
          anotherInstallerIsOpen: { false },
          runLaunchctl: { _ in (0, "state = running\npid = 6161\n") },
          runPS: { (0, "1\n") },
          currentBootSessionUUID: { bootUUID },
          isHelperProcessAlive: { _, _ in true }
        ),
        .unknown
      )

      // 2. Group-writable mirror parent directory (0775) fails closed even when primary is EACCES.
      XCTAssertEqual(Darwin.chmod(workDir.path, 0o000), 0)
      XCTAssertEqual(Darwin.chmod(root.path, 0o775), 0)
      XCTAssertEqual(
        HelperActiveJobMarker.read(in: workDir, expectedOwner: geteuid()),
        .unreadable
      )
      XCTAssertEqual(
        SystemInstallerHelperProbe.observeWorkSnapshot(
          workingDirectory: workDir,
          expectedMarkerOwner: geteuid(),
          anotherInstallerIsOpen: { false },
          runLaunchctl: { _ in (0, "state = running\npid = 6161\n") },
          runPS: { (0, "1\n") },
          currentBootSessionUUID: { bootUUID },
          isHelperProcessAlive: { _, _ in true }
        ),
        .unknown
      )

      // 3. PID reuse by an unrelated process (the current test process) does not match the helper.
      let selfMarker = HelperActiveJobMarker(
        pid: getpid(),
        bootSessionUUID: bootUUID,
        startedAtUnixSeconds: Date().timeIntervalSince1970
      )
      XCTAssertEqual(
        HelperActiveJobMarker.isHelperProcessAlive(
          selfMarker,
          liveHelperPID: nil,
          expectedOwner: geteuid()
        ),
        false
      )

      // 4. Parenthesized / truncated kernel comm name `(OmarchyAppleInst)`:
      //    - Without matching start time -> nil (.unknown, fail closed — NEVER false/.idle).
      //    - With matching (pid, uid, p_starttime) -> true (.working).
      //    - With mismatched p_starttime (PID reuse) -> false (.idle).
      let startA = HelperActiveJobMarker.ProcessStartTime(seconds: 1_750_000_000, microseconds: 123)
      let startB = HelperActiveJobMarker.ProcessStartTime(seconds: 1_750_000_050, microseconds: 456)
      let liveKernelInfo = HelperActiveJobMarker.KernelProcessInfo(
        uid: 0,
        startTime: startA,
        kernelComm: "OmarchyAppleInst"
      )
      let markerWithoutStart = HelperActiveJobMarker(
        pid: 4242,
        bootSessionUUID: bootUUID,
        startedAtUnixSeconds: Date().timeIntervalSince1970
      )
      XCTAssertNil(
        HelperActiveJobMarker.isHelperProcessAlive(
          markerWithoutStart,
          liveHelperPID: nil,
          expectedOwner: 0,
          kernelLookup: { _ in .live(liveKernelInfo) },
          pidPathLookup: { _ in nil },
          psCommLookup: { _ in "(OmarchyAppleInst)\n" }
        )
      )

      let markerWithMatchingStart = HelperActiveJobMarker(
        pid: 4242,
        bootSessionUUID: bootUUID,
        startedAtUnixSeconds: Date().timeIntervalSince1970,
        processStartTime: startA
      )
      XCTAssertEqual(
        HelperActiveJobMarker.isHelperProcessAlive(
          markerWithMatchingStart,
          liveHelperPID: nil,
          expectedOwner: 0,
          kernelLookup: { _ in .live(liveKernelInfo) },
          pidPathLookup: { _ in nil },
          psCommLookup: { _ in "(OmarchyAppleInst)\n" }
        ),
        true
      )

      let markerWithStaleStart = HelperActiveJobMarker(
        pid: 4242,
        bootSessionUUID: bootUUID,
        startedAtUnixSeconds: Date().timeIntervalSince1970,
        processStartTime: startB
      )
      XCTAssertEqual(
        HelperActiveJobMarker.isHelperProcessAlive(
          markerWithStaleStart,
          liveHelperPID: 4242,
          expectedOwner: 0,
          kernelLookup: { _ in .live(liveKernelInfo) },
          pidPathLookup: { _ in nil },
          psCommLookup: { _ in
            "/Library/PrivilegedHelperTools/\(InstallerProductIdentity.helperIdentifier)\n"
          }
        ),
        false
      )
    }

    func testReverseCompatibilityOldAppCannotReplaceHigherVersionOrOverwriteLiveHelperMarker()
      async throws
    {
      // Reverse boundary modeling v2.4.2's exact marker-blind fallback (which inspects only
      // open installer apps + helper child processes and therefore sees `.idle` on an
      // unreachable childless newer helper):
      // 1. SMJobBless refuses to downgrade a higher CFBundleVersion, so confirmCurrent
      //    detects build 28 still answering and declines silently running build 27.
      // 2. Even if two helper processes overlapped, HelperWorkState's cross-process flock
      //    and durable marker refuse to let a second helper begin a job or clear the active
      //    holder's marker. (Live SMJobBless downgrade qualification against a childless
      //    newer helper still gates Phase 4's in-process mutation cutover.)
      let v242MarkerBlindWork: InstallerHelperWorkObservation = .idle
      let probe = FakeProbe(
        registered: true, answering: false, loaded: true, installsVersion: "28",
        replacement: nil, work: v242MarkerBlindWork)
      let blesser = FakeBlesser(silent: .blessed, installing: probe)
      let outcome = await provisioner(
        probe,
        blesser: blesser,
        bundled: "27"
      ).ensureCurrent(owner)
      XCTAssertEqual(outcome, .failed("SMJobBless succeeded but another build still answers."))

      let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("helper-overlap-\(UUID().uuidString)", isDirectory: true)
      let workDir = root.appendingPathComponent("state", isDirectory: true)
      try FileManager.default.createDirectory(
        at: workDir,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      defer { try? FileManager.default.removeItem(at: root) }

      let bootUUID = "88888888-7777-4666-8555-444444444444"
      let newerHelper = HelperWorkState(
        workingDirectory: workDir,
        currentBootSessionUUID: { bootUUID },
        currentPID: { 9001 }
      )
      try newerHelper.beginJob()

      let competingHelper = HelperWorkState(
        workingDirectory: workDir,
        currentBootSessionUUID: { bootUUID },
        currentPID: { 9002 },
        isOtherHelperProcessAlive: { marker in marker.pid == 9001 }
      )
      XCTAssertThrowsError(try competingHelper.beginJob()) { error in
        XCTAssertEqual(error as? ClosedEngineHelperError, .busy)
      }
      if case .present(let marker) = HelperActiveJobMarker.read(
        in: workDir, expectedOwner: geteuid())
      {
        XCTAssertEqual(marker.pid, 9001)
      } else {
        XCTFail("Active marker for live helper PID 9001 must remain intact")
      }
      newerHelper.endJob()
    }

    // MARK: Fixtures

    private let owner = try! MachineOwnerAuthorization(
      username: "owner", password: Data("secret".utf8))

    private func provisioner(
      _ probe: FakeProbe,
      blesser: any InstallerHelperBlessing = FakeBlesser(),
      validator: FakeValidator = FakeValidator(accepts: true),
      administrator: Bool = true,
      bundled: String? = "28",
      housekeeping: any InstallerHelperHousekeeping = NoInstallerHelperHousekeeping()
    ) -> InstallerHelperProvisioner {
      InstallerHelperProvisioner(
        probe: probe,
        blesser: blesser,
        credentialValidator: validator,
        administrators: FakeAdministrators(isAdministrator: administrator),
        bundledHelperVersion: bundled,
        housekeeping: housekeeping
      )
    }
  }

  private final class FakeProbe: InstallerHelperProbing, @unchecked Sendable {
    private let lock = NSLock()
    private var registered: Bool
    private var answering: Bool
    private let loaded: Bool
    private let slow: Bool
    private var clientRequirementMatches: Bool
    private let installsMatchingClientRequirement: Bool
    private var replacement: [Bool?]
    private var workObservations: [InstallerHelperWorkObservation]
    private var cancelled = 0
    private var version: String?
    private let installsVersion: String?
    private let onLaterReplacement: (@Sendable () -> Void)?
    private var replacementCalls = 0
    private var pingCount = 0

    /// - Parameter installsVersion: what a successful bless leaves running;
    ///   nil leaves a helper that never answers.
    /// - Parameter loaded: whether launchd has the job loaded while it does
    ///   not answer; false models a helper switched off in Login Items.
    /// - Parameter slow: a loaded helper that does not answer in time, as when
    ///   busy verifying a payload; otherwise a silent helper refuses at once.
    init(
      registered: Bool, answering: Bool = true, loaded: Bool = false, slow: Bool = false,
      version: String? = nil, installsVersion: String? = nil, replacement: Bool? = nil,
      laterReplacement: Bool?? = nil, work: InstallerHelperWorkObservation = .idle,
      laterWork: InstallerHelperWorkObservation? = nil,
      clientRequirementMatches: Bool = true,
      installsMatchingClientRequirement: Bool = true,
      onLaterReplacement: (@Sendable () -> Void)? = nil
    ) {
      // The first answer is for the request; the next, if given, for the
      // check immediately before installing.
      self.replacement = laterReplacement.map { [replacement, $0] } ?? [replacement]
      self.workObservations = laterWork.map { [work, $0] } ?? [work]
      self.registered = registered
      self.loaded = loaded || slow
      self.slow = slow
      self.clientRequirementMatches = clientRequirementMatches
      self.installsMatchingClientRequirement = installsMatchingClientRequirement
      self.answering = answering && registered
      self.version = version
      self.installsVersion = installsVersion
      self.onLaterReplacement = onLaterReplacement
    }

    var pings: Int { lock.withLock { pingCount } }
    var replacementCallCount: Int { lock.withLock { replacementCalls } }

    var isRegistered: Bool { lock.withLock { registered } }
    var installedClientRequirementMatchesApp: Bool {
      lock.withLock { !registered || clientRequirementMatches }
    }

    func ping() async -> AuthenticatedEngineXPCSubmitter.PingResult {
      lock.withLock {
        pingCount += 1
        if answering { return .answered }
        return slow ? .noAnswer : .refused
      }
    }

    var cancels: Int { lock.withLock { cancelled } }

    func prepareForReplacement(token: String) async -> Bool? {
      let (callIndex, answer) = lock.withLock { () -> (Int, Bool?) in
        replacementCalls += 1
        let value = replacement.count > 1 ? replacement.removeFirst() : replacement[0]
        return (replacementCalls, value)
      }
      if callIndex >= 2, let hook = onLaterReplacement {
        await Task.detached { hook() }.value
      }
      return answer
    }

    func cancelReplacement(token: String) async {
      lock.withLock { cancelled += 1 }
    }

    func observeWork() async -> InstallerHelperWorkObservation {
      lock.withLock {
        workObservations.count > 1 ? workObservations.removeFirst() : workObservations[0]
      }
    }

    func isLoaded() async -> Bool {
      lock.withLock { answering || loaded }
    }

    func reportedVersion() async -> String? {
      lock.withLock { answering ? version : nil }
    }

    func setClientRequirementMatches(_ matches: Bool) {
      lock.withLock { clientRequirementMatches = matches }
    }

    func installBundledHelper() {
      lock.withLock {
        registered = true
        clientRequirementMatches = installsMatchingClientRequirement
        answering = installsVersion != nil && installsMatchingClientRequirement
        version = installsVersion
      }
    }
  }

  private final class FakeBlesser: InstallerHelperBlessing, @unchecked Sendable {
    enum Call: Equatable {
      case silent(String)
      case dialog
      case declined
    }

    private let lock = NSLock()
    private let silent: InstallerHelperBlessResult
    private let dialog: InstallerHelperBlessResult
    private weak var installing: FakeProbe?
    private let beforeConfirm: (@Sendable () -> Void)?
    private var recorded: [Call] = []

    init(
      silent: InstallerHelperBlessResult = .failed("unexpected"),
      dialog: InstallerHelperBlessResult = .failed("unexpected"),
      installing: FakeProbe? = nil,
      beforeConfirm: (@Sendable () -> Void)? = nil
    ) {
      self.silent = silent
      self.dialog = dialog
      self.installing = installing
      self.beforeConfirm = beforeConfirm
    }

    var calls: [Call] { lock.withLock { recorded } }

    /// Like the real blesser: once authorized, the check runs immediately
    /// before installing, and a no installs nothing.
    func blessSilently(
      with authorization: MachineOwnerAuthorization,
      confirm: @escaping @Sendable () async -> Bool
    ) async -> InstallerHelperBlessResult {
      lock.withLock { recorded.append(.silent(authorization.username)) }
      return await finish(silent, confirm)
    }

    func blessWithDialog(
      confirm: @escaping @Sendable () async -> Bool
    ) async -> InstallerHelperBlessResult {
      lock.withLock { recorded.append(.dialog) }
      return await finish(dialog, confirm)
    }

    private func finish(
      _ result: InstallerHelperBlessResult, _ confirm: @Sendable () async -> Bool
    ) async -> InstallerHelperBlessResult {
      beforeConfirm?()
      guard result == .blessed else { return result }
      guard await confirm() else {
        lock.withLock { recorded.append(.declined) }
        return .declined
      }
      installing?.installBundledHelper()
      return .blessed
    }
  }

  private final class FakeHousekeeping: InstallerHelperHousekeeping, @unchecked Sendable {
    private let lock = NSLock()
    private let hangs: Bool
    private var count = 0
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(hangs: Bool = false) {
      self.hangs = hangs
    }

    var calls: Int { lock.withLock { count } }

    func afterInstall() async {
      let waiting = lock.withLock {
        count += 1
        let waiting = waiters
        waiters = []
        return waiting
      }
      for waiter in waiting {
        waiter.resume()
      }
      while hangs && !lock.withLock({ released }) {
        try? await Task.sleep(for: .milliseconds(10))
      }
    }

    func release() {
      lock.withLock { released = true }
    }

    func waitForCall() async {
      await withCheckedContinuation { continuation in
        let done = lock.withLock {
          if count > 0 { return true }
          waiters.append(continuation)
          return false
        }
        if done { continuation.resume() }
      }
    }
  }

  private struct FakeAdministrators: HelperAdministratorChecking {
    let isAdministrator: Bool
    func isAdministrator(_ username: String) -> Bool { isAdministrator }
  }

  private struct FakeValidator: MachineOwnerCredentialValidating {
    let accepts: Bool

    func validate(_ authorization: MachineOwnerAuthorization) throws {
      guard accepts else { throw MachineOwnerCredentialValidationError.rejected }
    }
  }
#endif
