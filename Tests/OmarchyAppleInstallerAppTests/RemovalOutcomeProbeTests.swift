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

    func testResizeActivityMonitorParsesSynthesizedBootContainerDisksAccurately() {
      XCTAssertEqual(ResizeActivityMonitor.containerDisk(fromMountDevice: "/dev/disk4s5"), "disk4")
      XCTAssertEqual(
        ResizeActivityMonitor.containerDisk(fromMountDevice: "/dev/disk3s5s1"), "disk3")
      XCTAssertEqual(ResizeActivityMonitor.containerDisk(fromMountDevice: "disk12s1"), "disk12")
      XCTAssertNil(ResizeActivityMonitor.containerDisk(fromMountDevice: "/dev/disk0"))
      XCTAssertNil(ResizeActivityMonitor.containerDisk(fromMountDevice: "notadisk"))

      XCTAssertTrue(
        ResizeActivityMonitor.targetsBootStorage(
          "disk4", bootContainerDisk: "disk4", bootPhysicalStore: "disk0s2"))
      XCTAssertTrue(
        ResizeActivityMonitor.targetsBootStorage(
          "disk0s2", bootContainerDisk: "disk4", bootPhysicalStore: "disk0s2"))
      // Sibling APFS container on disk0 (e.g. Omarchy stub disk0s6) MUST NOT match!
      XCTAssertFalse(
        ResizeActivityMonitor.targetsBootStorage(
          "disk0s6", bootContainerDisk: "disk4", bootPhysicalStore: "disk0s2"))
      XCTAssertFalse(
        ResizeActivityMonitor.targetsBootStorage(
          "disk0", bootContainerDisk: "disk4", bootPhysicalStore: "disk0s2"))
      XCTAssertFalse(
        ResizeActivityMonitor.targetsBootStorage(
          "disk4s5", bootContainerDisk: "disk4", bootPhysicalStore: "disk0s2"))
      XCTAssertFalse(
        ResizeActivityMonitor.targetsBootStorage(
          "disk5s2", bootContainerDisk: "disk4", bootPhysicalStore: "disk0s2"))
      XCTAssertFalse(
        ResizeActivityMonitor.targetsBootStorage(
          "disk5", bootContainerDisk: "disk4", bootPhysicalStore: "disk0s2"))

      // Selection ignores sibling containers and never borrows another PID's target.
      let entries = [
        ObservedProcessEntry(
          pid: 101,
          startTime: nil,
          arguments: "/usr/sbin/diskutil apfs resizeContainer disk0s6 5000000000"
        ),
        ObservedProcessEntry(
          pid: 202,
          startTime: nil,
          arguments: "/usr/sbin/diskutil apfs resizeContainer disk0s2 0"
        ),
      ]
      let selected = ResizeActivityMonitor.selectResizeProcess(
        from: entries,
        bootContainerDisk: "disk4",
        bootPhysicalStore: "disk0s2",
        fallbackDiskutilPID: 100,
        fallbackDiskutilStartTime: nil
      )
      XCTAssertEqual(selected?.pid, 202)
      XCTAssertNil(selected?.targetBytes)

      let siblingOnly = ResizeActivityMonitor.selectResizeProcess(
        from: [entries[0]],
        bootContainerDisk: "disk4",
        bootPhysicalStore: "disk0s2",
        fallbackDiskutilPID: nil,
        fallbackDiskutilStartTime: nil
      )
      XCTAssertNil(siblingOnly)
    }

    func testLiveBootStorageIdentityResolvesDistinctPhysicalStoreWhenAccessible() {
      guard let identity = ResizeActivityMonitor.bootStorageIdentity() else {
        return
      }
      XCTAssertTrue(identity.containerDisk.hasPrefix("disk"), "\(identity.containerDisk)")
      if let physicalStore = identity.physicalStore {
        XCTAssertNotEqual(physicalStore, identity.containerDisk)
        XCTAssertTrue(physicalStore.hasPrefix("disk"), "\(physicalStore)")
        XCTAssertTrue(physicalStore.contains("s"), "\(physicalStore)")
        if let sizeBytes = identity.physicalStoreBytes {
          XCTAssertGreaterThan(sizeBytes, 0)
        }
      }
      XCTAssertNil(ResizeActivityMonitor.blockStorageTotalBytes(bootContainerDisk: nil))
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
