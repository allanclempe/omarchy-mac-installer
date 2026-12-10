#if os(macOS)
  import Foundation
  import OmarchyAppleInstallerTrustCore
  import XCTest

  @testable import OmarchyAppleInstallerApp

  final class RemovalOutcomeProbeTests: XCTestCase {
    func testAKeptHelperIsAskedAgainOnlyWhileBusy() async {
      for (answers, expected, asked) in [
        ([RemovalFinalization.busy, .busy, .finalized], RemovalFinalization.finalized, 3),
        ([.unfinished], .unfinished, 1),
        ([.busy, .installRecordUncleared], .installRecordUncleared, 2),
        // A dropped connection or an older helper answers nothing.
        ([nil, .finalized], nil, 1),
        // Still busy at the end confirms nothing.
        ([.busy, .busy, .busy, .finalized], .busy, 3),
      ] as [([RemovalFinalization?], RemovalFinalization?, Int)] {
        let script = Script(answers)
        let answer = await RemovalOutcomeProbe.finalization(attempts: 3, pause: .zero) {
          script.next()
        }
        XCTAssertEqual(answer, expected, "\(answers)")
        XCTAssertEqual(script.asked, asked, "\(answers)")
      }
    }

    func testNoNewQuestionAfterTheDeadline() async {
      let script = Script([.busy, .finalized])
      let answer = await RemovalOutcomeProbe.finalization(
        attempts: 10, pause: .milliseconds(20), deadline: .milliseconds(10)
      ) { script.next() }
      XCTAssertEqual(answer, .busy)
      XCTAssertEqual(script.asked, 1)
    }

    func testResizeActivityMonitorParsesDevicesAndTracksWatchedProcessLifecycle() {
      XCTAssertEqual(ResizeActivityMonitor.containerDisk(fromMountDevice: "/dev/disk4s5"), "disk4")
      XCTAssertEqual(
        ResizeActivityMonitor.containerDisk(fromMountDevice: "/dev/disk3s5s1"), "disk3")
      XCTAssertEqual(ResizeActivityMonitor.containerDisk(fromMountDevice: "disk12s1"), "disk12")
      XCTAssertNil(ResizeActivityMonitor.containerDisk(fromMountDevice: "/dev/disk0"))
      XCTAssertNil(ResizeActivityMonitor.containerDisk(fromMountDevice: "notadisk"))
      XCTAssertEqual(ResizeActivityMonitor.normalizeBSDName("/dev/disk5s2"), "disk5s2")
      XCTAssertEqual(ResizeActivityMonitor.normalizeBSDName("disk0s2"), "disk0s2")
      XCTAssertNil(ResizeActivityMonitor.normalizeBSDName("disk0;rm"))
      XCTAssertNil(ResizeActivityMonitor.blockStorageTotalBytes(forBSDName: nil))
      XCTAssertFalse(ResizeActivityMonitor.storeTargetsBootContainer(nil))
      XCTAssertFalse(ResizeActivityMonitor.storeTargetsBootContainer("disk99s2"))

      let running = ActiveAPFSResizeDetectionResult.active([
        ActiveAPFSResizeProcess(
          pid: 4242,
          startTime: Date(timeIntervalSince1970: 1_800_000_000),
          storeIdentifier: "disk0s2",
          targetBytes: 842_663_104_512,
          commandLine: "/usr/sbin/diskutil apfs resizeContainer disk0s2 842663104512"
        )
      ])
      XCTAssertEqual(
        ResizeActivityMonitor.pollWatchedResizeState(
          pid: 4242, storeIdentifier: "disk0s2", detect: { running }),
        .running
      )
      // Once PID 4242 exits (or only another PID/store is present), state becomes .finished.
      XCTAssertEqual(
        ResizeActivityMonitor.pollWatchedResizeState(
          pid: 9999, storeIdentifier: "disk0s2", detect: { running }),
        .finished
      )
      XCTAssertEqual(
        ResizeActivityMonitor.pollWatchedResizeState(
          pid: 4242, storeIdentifier: "disk5s2", detect: { running }),
        .finished
      )
      XCTAssertEqual(
        ResizeActivityMonitor.pollWatchedResizeState(
          pid: 4242, storeIdentifier: "disk0s2", detect: { .none }),
        .finished
      )
      XCTAssertEqual(
        ResizeActivityMonitor.pollWatchedResizeState(
          pid: 4242, storeIdentifier: "disk0s2", detect: { .probeFailed }),
        .unverifiable
      )
      // If watched PID's argv became unreadable (`(diskutil)`) while another
      // readable resize is running, state MUST be .unverifiable (never .finished).
      let unreadableWatchedPID = ActiveAPFSResizeDetectionResult.active(
        [
          ActiveAPFSResizeProcess(
            pid: 9999,
            startTime: Date(timeIntervalSince1970: 1_800_000_000),
            storeIdentifier: "disk5s2",
            targetBytes: nil,
            commandLine: "/usr/sbin/diskutil apfs resizeContainer disk5s2 100g"
          )
        ],
        unreadablePIDs: [4242]
      )
      XCTAssertEqual(
        ResizeActivityMonitor.pollWatchedResizeState(
          pid: 4242, storeIdentifier: "disk0s2", detect: { unreadableWatchedPID }),
        .unverifiable
      )
    }

    @MainActor
    func testApplicationTerminationVetoRequiresLiveBootResizeDuringExtendedWait() {
      // Not executing and not removing -> allowed.
      XCTAssertFalse(
        InstallerApplicationDelegate.shouldBlockTermination(
          removalInProgress: false,
          isExecutionInProgress: false,
          isExtendedResizeWait: false,
          hasLiveBootContainerResize: { false }
        )
      )
      // Removal in progress -> always blocked.
      XCTAssertTrue(
        InstallerApplicationDelegate.shouldBlockTermination(
          removalInProgress: true,
          isExecutionInProgress: false,
          isExtendedResizeWait: true,
          hasLiveBootContainerResize: { true }
        )
      )
      // Extended wait + live boot-container resizeContainer -> unblocked for Apple menu Restart.
      XCTAssertFalse(
        InstallerApplicationDelegate.shouldBlockTermination(
          removalInProgress: false,
          isExecutionInProgress: true,
          isExtendedResizeWait: true,
          hasLiveBootContainerResize: { true }
        )
      )
      // Extended wait banner still up, but resizeContainer already exited into
      // addPartition (or lost checkpoint) -> MUST stay blocked!
      XCTAssertTrue(
        InstallerApplicationDelegate.shouldBlockTermination(
          removalInProgress: false,
          isExecutionInProgress: true,
          isExtendedResizeWait: true,
          hasLiveBootContainerResize: { false }
        )
      )
      // Below 30 min threshold -> blocked even when live boot resize is running.
      XCTAssertTrue(
        InstallerApplicationDelegate.shouldBlockTermination(
          removalInProgress: false,
          isExecutionInProgress: true,
          isExtendedResizeWait: false,
          hasLiveBootContainerResize: { true }
        )
      )
    }

    private final class Script: @unchecked Sendable {
      private let lock = NSLock()
      private var answers: [RemovalFinalization?]
      private var count = 0
      init(_ answers: [RemovalFinalization?]) { self.answers = answers }
      var asked: Int { lock.withLock { count } }
      func next() -> RemovalFinalization? {
        lock.withLock {
          count += 1
          return answers.isEmpty ? nil : answers.removeFirst()
        }
      }
    }
  }
#endif
