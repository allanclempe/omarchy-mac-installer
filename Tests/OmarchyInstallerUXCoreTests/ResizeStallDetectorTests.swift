#if os(macOS)
  import Foundation
  import XCTest

  @testable import OmarchyInstallerUXCore

  final class ResizeStallDetectorTests: XCTestCase {
    private let baseTime = Date(timeIntervalSince1970: 1_800_000_000)
    private let targetBytes: UInt64 = 842_663_104_512
    private let originalBytes: UInt64 = 994_662_584_320

    func testOnDemandStoragekitdStartupWhileEvictingNeverTriggersFalseStall() {
      var detector = ResizeStallDetector(mode: .live)
      // diskutil starts at t=0; storagekitd launches on-demand at t=3s while volume
      // is still above targetBytes.
      let s0 = detector.ingest(
        ResizeStallSample(
          timestamp: baseTime,
          diskutilPID: 500,
          diskutilStartTime: baseTime,
          storagekitdPID: nil,
          storagekitdStartTime: nil,
          ioTotalBytes: 1_000,
          volumeTotalBytes: originalBytes,
          targetContainerBytes: targetBytes
        )
      )
      guard case .active = s0 else { return XCTFail("Expected .active") }

      let s1 = detector.ingest(
        ResizeStallSample(
          timestamp: baseTime.addingTimeInterval(3),
          diskutilPID: 500,
          diskutilStartTime: baseTime,
          storagekitdPID: 700,
          storagekitdStartTime: baseTime.addingTimeInterval(3),
          ioTotalBytes: 1_000,
          volumeTotalBytes: originalBytes,
          targetContainerBytes: targetBytes
        )
      )
      guard case .active = s1 else { return XCTFail("Expected .active on on-demand anchor") }
      XCTAssertEqual(detector.anchorStoragekitdPID, 700)
      XCTAssertFalse(detector.anchorStoragekitdLostOrReplaced)

      // Even 10 minutes later with 0 I/O, while volume > targetBytes, stays .active.
      let s2 = detector.ingest(
        ResizeStallSample(
          timestamp: baseTime.addingTimeInterval(603),
          diskutilPID: 500,
          diskutilStartTime: baseTime,
          storagekitdPID: 700,
          storagekitdStartTime: baseTime.addingTimeInterval(3),
          ioTotalBytes: 1_000,
          volumeTotalBytes: originalBytes,
          targetContainerBytes: targetBytes
        )
      )
      guard case .active = s2 else {
        return XCTFail("Volume still above target must remain .active, got \(s2)")
      }
    }

    func testActiveDiskIOResetsIdleTimerEvenWhenRespawnedAndAtTarget() {
      var detector = ResizeStallDetector(mode: .live)
      _ = detector.ingest(
        ResizeStallSample(
          timestamp: baseTime,
          diskutilPID: 500,
          diskutilStartTime: baseTime,
          storagekitdPID: 700,
          storagekitdStartTime: baseTime,
          ioTotalBytes: 0,
          volumeTotalBytes: targetBytes,
          targetContainerBytes: targetBytes
        )
      )
      // storagekitd respawns (700 -> 701), low I/O for 4 minutes.
      _ = detector.ingest(
        ResizeStallSample(
          timestamp: baseTime.addingTimeInterval(240),
          diskutilPID: 500,
          diskutilStartTime: baseTime,
          storagekitdPID: 701,
          storagekitdStartTime: baseTime.addingTimeInterval(200),
          ioTotalBytes: 100_000,
          volumeTotalBytes: targetBytes,
          targetContainerBytes: targetBytes
        )
      )
      // Burst of 10 MB/s (100 MB over 10s) resets idle timer.
      let afterBurst = detector.ingest(
        ResizeStallSample(
          timestamp: baseTime.addingTimeInterval(250),
          diskutilPID: 500,
          diskutilStartTime: baseTime,
          storagekitdPID: 701,
          storagekitdStartTime: baseTime.addingTimeInterval(200),
          ioTotalBytes: 100_100_000,
          volumeTotalBytes: targetBytes,
          targetContainerBytes: targetBytes
        )
      )
      guard case .active = afterBurst else {
        return XCTFail("Active disk I/O must reset idle timer")
      }
      // 4 more minutes of quiet I/O is still below the 5-minute threshold.
      let fourMinLater = detector.ingest(
        ResizeStallSample(
          timestamp: baseTime.addingTimeInterval(490),
          diskutilPID: 500,
          diskutilStartTime: baseTime,
          storagekitdPID: 701,
          storagekitdStartTime: baseTime.addingTimeInterval(200),
          ioTotalBytes: 100_200_000,
          volumeTotalBytes: targetBytes,
          targetContainerBytes: targetBytes
        )
      )
      guard case .active = fourMinLater else {
        return XCTFail("Idle under 5 minutes must stay .active, got \(fourMinLater)")
      }
    }

    func testLiveModeTriggersLikelyStalledOnlyAfterAllThreeConditionsAndDebounce() {
      var detector = ResizeStallDetector(mode: .live)
      _ = detector.ingest(
        ResizeStallSample(
          timestamp: baseTime,
          diskutilPID: 500,
          diskutilStartTime: baseTime,
          storagekitdPID: 700,
          storagekitdStartTime: baseTime,
          ioTotalBytes: 10_000_000,
          volumeTotalBytes: originalBytes,
          physicalStoreBytes: originalBytes,
          targetContainerBytes: targetBytes
        )
      )
      // Eviction completes (volume reaches target within 1 MiB alignment), storagekitd
      // exits (nil), and background I/O stays <= 1 MB/s across periodic 30s samples.
      var ioBytes: UInt64 = 10_000_000
      for step in 1...4 {
        ioBytes += 15_000_000  // 0.5 MB/s over 30s
        let mid = detector.ingest(
          ResizeStallSample(
            timestamp: baseTime.addingTimeInterval(Double(step * 30)),
            diskutilPID: 500,
            diskutilStartTime: baseTime,
            storagekitdPID: nil,
            storagekitdStartTime: nil,
            ioTotalBytes: ioBytes,
            volumeTotalBytes: targetBytes + 1_048_576,
            physicalStoreBytes: originalBytes,
            targetContainerBytes: targetBytes
          )
        )
        guard case .active = mid else {
          return XCTFail("Under 5 minutes idle must stay .active, got \(mid)")
        }
      }

      // Continue periodic 30s samples until 300s (5 minutes continuous <= 1 MB/s).
      var finalState: ResizeStallState = .active(throughputBytesPerSecond: nil)
      for step in 5...10 {
        ioBytes += 15_000_000  // 0.5 MB/s over 30s
        finalState = detector.ingest(
          ResizeStallSample(
            timestamp: baseTime.addingTimeInterval(Double(step * 30)),
            diskutilPID: 500,
            diskutilStartTime: baseTime,
            storagekitdPID: nil,
            storagekitdStartTime: nil,
            ioTotalBytes: ioBytes,
            volumeTotalBytes: targetBytes + 1_048_576,
            physicalStoreBytes: originalBytes,
            targetContainerBytes: targetBytes
          )
        )
      }
      guard case .likelyStalled(let idle) = finalState else {
        return XCTFail("Expected .likelyStalled after 5 min idle, got \(finalState)")
      }
      XCTAssertGreaterThanOrEqual(idle, 300)
    }

    func testRelaunchModeHandlesAbsentOrDelayedRespawnStoragekitdWithoutFalsePositives() {
      // Case 1: Relaunch sees storagekitd started only 30s after diskutil (normal on-demand) -> stays .active.
      var normalRelaunch = ResizeStallDetector(mode: .relaunch)
      for step in 0...11 {
        let state = normalRelaunch.ingest(
          ResizeStallSample(
            timestamp: baseTime.addingTimeInterval(600 + Double(step * 30)),
            diskutilPID: 500,
            diskutilStartTime: baseTime,
            storagekitdPID: 700,
            storagekitdStartTime: baseTime.addingTimeInterval(30),
            ioTotalBytes: UInt64(1_000 + step * 100),
            volumeTotalBytes: targetBytes,
            targetContainerBytes: targetBytes
          )
        )
        guard case .active = state else {
          return XCTFail("Normal on-demand storagekitd on relaunch must stay .active")
        }
      }

      // Case 2: Relaunch sees storagekitd absent (w00z4) -> triggers after 5 min periodic idle.
      var absentRelaunch = ResizeStallDetector(mode: .relaunch)
      var absentState: ResizeStallState = .active(throughputBytesPerSecond: nil)
      for step in 0...10 {
        absentState = absentRelaunch.ingest(
          ResizeStallSample(
            timestamp: baseTime.addingTimeInterval(600 + Double(step * 30)),
            diskutilPID: 500,
            diskutilStartTime: baseTime,
            storagekitdPID: nil,
            storagekitdStartTime: nil,
            ioTotalBytes: 1_000,
            volumeTotalBytes: targetBytes,
            physicalStoreBytes: originalBytes,
            targetContainerBytes: targetBytes
          )
        )
      }
      guard case .likelyStalled = absentState else {
        return XCTFail("Absent storagekitd on relaunch should trigger .likelyStalled")
      }

      // When the resize process exits on a subsequent successful probe, clears immediately.
      let afterExit = absentRelaunch.ingest(
        ResizeStallSample(
          timestamp: baseTime.addingTimeInterval(930),
          processProbeSucceeded: true,
          diskutilPID: nil,
          diskutilStartTime: nil,
          storagekitdPID: nil,
          storagekitdStartTime: nil,
          ioTotalBytes: 1_000,
          volumeTotalBytes: targetBytes,
          physicalStoreBytes: originalBytes,
          targetContainerBytes: targetBytes
        )
      )
      guard case .active = afterExit else {
        return XCTFail("Exited resize must clear .likelyStalled, got \(afterExit)")
      }

      // Case 3: Relaunch sees storagekitd respawned >= 5 min after diskutil -> triggers after 5 min idle.
      var respawnedRelaunch = ResizeStallDetector(mode: .relaunch)
      var respawnedState: ResizeStallState = .active(throughputBytesPerSecond: nil)
      for step in 0...10 {
        respawnedState = respawnedRelaunch.ingest(
          ResizeStallSample(
            timestamp: baseTime.addingTimeInterval(2400 + Double(step * 30)),
            diskutilPID: 500,
            diskutilStartTime: baseTime,
            storagekitdPID: 999,
            storagekitdStartTime: baseTime.addingTimeInterval(2100),
            ioTotalBytes: 1_000,
            volumeTotalBytes: targetBytes,
            physicalStoreBytes: originalBytes,
            targetContainerBytes: targetBytes
          )
        )
      }
      guard case .likelyStalled = respawnedState else {
        return XCTFail("Delayed respawn storagekitd on relaunch should trigger .likelyStalled")
      }
    }

    func testFailedProcessProbeSamplingGapAndResetNeverManufactureStall() {
      // 1. Two samples separated by 6 minutes (sleep/clock jump > maximumSampleGap)
      //    must reset idleSince and NEVER trigger .likelyStalled.
      var gapDetector = ResizeStallDetector(mode: .relaunch)
      _ = gapDetector.ingest(
        ResizeStallSample(
          timestamp: baseTime,
          diskutilPID: 500,
          diskutilStartTime: baseTime.addingTimeInterval(-600),
          storagekitdPID: nil,
          storagekitdStartTime: nil,
          ioTotalBytes: 1_000,
          volumeTotalBytes: targetBytes,
          physicalStoreBytes: originalBytes,
          targetContainerBytes: targetBytes
        )
      )
      let afterSleep = gapDetector.ingest(
        ResizeStallSample(
          timestamp: baseTime.addingTimeInterval(360),
          diskutilPID: 500,
          diskutilStartTime: baseTime.addingTimeInterval(-600),
          storagekitdPID: nil,
          storagekitdStartTime: nil,
          ioTotalBytes: 1_000,
          volumeTotalBytes: targetBytes,
          physicalStoreBytes: originalBytes,
          targetContainerBytes: targetBytes
        )
      )
      guard case .active = afterSleep else {
        return XCTFail("Sampling gap across sleep must not manufacture stall, got \(afterSleep)")
      }

      // 2. Failed process probe (processProbeSucceeded == false) must NEVER latch
      //    storagekitd PID loss or trigger .likelyStalled.
      var probeDetector = ResizeStallDetector(mode: .live)
      _ = probeDetector.ingest(
        ResizeStallSample(
          timestamp: baseTime,
          processProbeSucceeded: true,
          diskutilPID: 500,
          diskutilStartTime: baseTime,
          storagekitdPID: 700,
          storagekitdStartTime: baseTime,
          ioTotalBytes: 1_000,
          volumeTotalBytes: targetBytes,
          physicalStoreBytes: originalBytes,
          targetContainerBytes: targetBytes
        )
      )
      for step in 1...12 {
        let failed = probeDetector.ingest(
          ResizeStallSample(
            timestamp: baseTime.addingTimeInterval(Double(step * 30)),
            processProbeSucceeded: false,
            diskutilPID: nil,
            diskutilStartTime: nil,
            storagekitdPID: nil,
            storagekitdStartTime: nil,
            ioTotalBytes: 1_000,
            volumeTotalBytes: targetBytes,
            physicalStoreBytes: originalBytes,
            targetContainerBytes: targetBytes
          )
        )
        guard case .active = failed else {
          return XCTFail("Failed ps probe must remain .active, got \(failed)")
        }
      }
      XCTAssertFalse(
        probeDetector.anchorStoragekitdLostOrReplaced,
        "Failed ps probe must not latch storagekitd anchor loss"
      )

      // 3. Live mode clears .likelyStalled as soon as diskutil exits (e.g.
      //    moving from resizeContainer to addPartition).
      var liveExitDetector = ResizeStallDetector(mode: .live)
      _ = liveExitDetector.ingest(
        ResizeStallSample(
          timestamp: baseTime,
          diskutilPID: 500,
          diskutilStartTime: baseTime,
          storagekitdPID: 700,
          storagekitdStartTime: baseTime,
          ioTotalBytes: 1_000,
          volumeTotalBytes: targetBytes,
          physicalStoreBytes: originalBytes,
          targetContainerBytes: targetBytes
        )
      )
      var stalledLive: ResizeStallState = .active(throughputBytesPerSecond: nil)
      for step in 1...10 {
        stalledLive = liveExitDetector.ingest(
          ResizeStallSample(
            timestamp: baseTime.addingTimeInterval(Double(step * 30)),
            diskutilPID: 500,
            diskutilStartTime: baseTime,
            storagekitdPID: nil,
            storagekitdStartTime: nil,
            ioTotalBytes: 1_000,
            volumeTotalBytes: targetBytes,
            physicalStoreBytes: originalBytes,
            targetContainerBytes: targetBytes
          )
        )
      }
      guard case .likelyStalled = stalledLive else {
        return XCTFail("Expected .likelyStalled before diskutil exit, got \(stalledLive)")
      }
      let afterLiveExit = liveExitDetector.ingest(
        ResizeStallSample(
          timestamp: baseTime.addingTimeInterval(330),
          processProbeSucceeded: true,
          diskutilPID: nil,
          diskutilStartTime: nil,
          storagekitdPID: nil,
          storagekitdStartTime: nil,
          ioTotalBytes: 1_000,
          volumeTotalBytes: targetBytes,
          physicalStoreBytes: originalBytes,
          targetContainerBytes: targetBytes
        )
      )
      guard case .active = afterLiveExit else {
        return XCTFail("Live mode must clear stall once diskutil exits, got \(afterLiveExit)")
      }

      // 4. Numeric grow targets (both 8 MiB above volumeBytes and a larger grow
      //    approaching its target) must NEVER satisfy Condition 2 or trigger
      //    .likelyStalled.
      var nearGrowDetector = ResizeStallDetector(mode: .relaunch)
      let nearGrowTarget = targetBytes + 8 * 1_048_576
      for step in 0...11 {
        let state = nearGrowDetector.ingest(
          ResizeStallSample(
            timestamp: baseTime.addingTimeInterval(Double(step * 30)),
            diskutilPID: 500,
            diskutilStartTime: baseTime.addingTimeInterval(-600),
            storagekitdPID: nil,
            storagekitdStartTime: nil,
            ioTotalBytes: 1_000,
            volumeTotalBytes: targetBytes,
            physicalStoreBytes: originalBytes,
            targetContainerBytes: nearGrowTarget
          )
        )
        guard case .active = state else {
          return XCTFail("Numeric grow 8 MiB above volume must stay .active, got \(state)")
        }
      }

      var approachingGrowDetector = ResizeStallDetector(mode: .live)
      _ = approachingGrowDetector.ingest(
        ResizeStallSample(
          timestamp: baseTime,
          diskutilPID: 500,
          diskutilStartTime: baseTime,
          storagekitdPID: 700,
          storagekitdStartTime: baseTime,
          ioTotalBytes: 1_000,
          volumeTotalBytes: targetBytes,
          physicalStoreBytes: originalBytes,
          targetContainerBytes: originalBytes
        )
      )
      for step in 1...12 {
        let state = approachingGrowDetector.ingest(
          ResizeStallSample(
            timestamp: baseTime.addingTimeInterval(Double(step * 30)),
            diskutilPID: 500,
            diskutilStartTime: baseTime,
            storagekitdPID: nil,
            storagekitdStartTime: nil,
            ioTotalBytes: 1_000,
            volumeTotalBytes: originalBytes,
            targetContainerBytes: originalBytes
          )
        )
        guard case .active = state else {
          return XCTFail("Grow reaching its target must not trigger shrink stall, got \(state)")
        }
      }

      // 5. Live mode must NOT accumulate idle time during PID-less pre-resize
      //    samples, and must NOT treat a first-observed late storagekitd as a
      //    respawn without having observed a prior anchor PID.
      var preResizeDetector = ResizeStallDetector(mode: .live)
      for step in 0...12 {
        _ = preResizeDetector.ingest(
          ResizeStallSample(
            timestamp: baseTime.addingTimeInterval(Double(step * 30)),
            diskutilPID: nil,
            diskutilStartTime: nil,
            storagekitdPID: 700,
            storagekitdStartTime: baseTime,
            ioTotalBytes: 1_000,
            volumeTotalBytes: targetBytes,
            physicalStoreBytes: originalBytes,
            targetContainerBytes: targetBytes
          )
        )
      }
      _ = preResizeDetector.ingest(
        ResizeStallSample(
          timestamp: baseTime.addingTimeInterval(390),
          diskutilPID: 500,
          diskutilStartTime: baseTime.addingTimeInterval(390),
          storagekitdPID: 700,
          storagekitdStartTime: baseTime,
          ioTotalBytes: 1_000,
          volumeTotalBytes: targetBytes,
          physicalStoreBytes: originalBytes,
          targetContainerBytes: targetBytes
        )
      )
      let secondsAfterStart = preResizeDetector.ingest(
        ResizeStallSample(
          timestamp: baseTime.addingTimeInterval(395),
          diskutilPID: 500,
          diskutilStartTime: baseTime.addingTimeInterval(390),
          storagekitdPID: nil,
          storagekitdStartTime: nil,
          ioTotalBytes: 1_000,
          volumeTotalBytes: targetBytes,
          physicalStoreBytes: originalBytes,
          targetContainerBytes: targetBytes
        )
      )
      guard case .active = secondsAfterStart else {
        return XCTFail(
          "Live mode must not carry pre-resize idle into a new resize, got \(secondsAfterStart)"
        )
      }

      var lateFirstAnchorDetector = ResizeStallDetector(mode: .live)
      for step in 0...12 {
        let state = lateFirstAnchorDetector.ingest(
          ResizeStallSample(
            timestamp: baseTime.addingTimeInterval(Double(step * 30)),
            diskutilPID: 500,
            diskutilStartTime: baseTime.addingTimeInterval(-600),
            storagekitdPID: 999,
            storagekitdStartTime: baseTime.addingTimeInterval(-100),
            ioTotalBytes: 1_000,
            volumeTotalBytes: targetBytes,
            physicalStoreBytes: originalBytes,
            targetContainerBytes: targetBytes
          )
        )
        guard case .active = state else {
          return XCTFail(
            "Live mode must not treat first-seen storagekitd as respawn without prior anchor, got \(state)"
          )
        }
      }

      // 6. Relaunch attaching AFTER a numeric grow already reached its target
      //    (target == physicalStoreBytes or target > physicalStoreBytes), or
      //    after a shrink already updated the GPT partition (store == target),
      //    or when physicalStoreBytes is unavailable (nil), MUST stay .active.
      for (label, storeBytes, target) in [
        ("grow-at-partition-size", Optional(originalBytes), originalBytes),
        ("grow-into-free-space", Optional(targetBytes), originalBytes),
        ("shrink-already-updated-gpt", Optional(targetBytes), targetBytes),
        ("missing-store-size", Optional<UInt64>.none, targetBytes),
      ] {
        var relaunchCheck = ResizeStallDetector(mode: .relaunch)
        for step in 0...11 {
          let state = relaunchCheck.ingest(
            ResizeStallSample(
              timestamp: baseTime.addingTimeInterval(Double(step * 30)),
              diskutilPID: 500,
              diskutilStartTime: baseTime.addingTimeInterval(-600),
              storagekitdPID: nil,
              storagekitdStartTime: nil,
              ioTotalBytes: 1_000,
              volumeTotalBytes: target,
              physicalStoreBytes: storeBytes,
              targetContainerBytes: target
            )
          )
          guard case .active = state else {
            return XCTFail("\(label) must remain .active on relaunch, got \(state)")
          }
        }
      }

      // 7. Restart advisory copy makes no unverified data-integrity claim.
      XCTAssertFalse(PlainLanguage.resizeLikelyStalledDetail.contains("Your macOS data is intact"))

      // 8. Explicit reset() clears anchor and idle tracking cleanly.
      probeDetector.reset()
      XCTAssertNil(probeDetector.trackedDiskutilPID)
      XCTAssertNil(probeDetector.anchorStoragekitdPID)
      XCTAssertNil(probeDetector.initialVolumeTotalBytes)
      XCTAssertFalse(probeDetector.anchorStoragekitdLostOrReplaced)
    }

    func testDiskutilPIDChangeReanchorsAndCounterWrapOrMissingStatvfsStaysSafe() {
      var detector = ResizeStallDetector(mode: .live)
      _ = detector.ingest(
        ResizeStallSample(
          timestamp: baseTime,
          diskutilPID: 500,
          diskutilStartTime: baseTime,
          storagekitdPID: 700,
          storagekitdStartTime: baseTime,
          ioTotalBytes: 5_000,
          volumeTotalBytes: targetBytes,
          targetContainerBytes: targetBytes
        )
      )
      _ = detector.ingest(
        ResizeStallSample(
          timestamp: baseTime.addingTimeInterval(300),
          diskutilPID: 500,
          diskutilStartTime: baseTime,
          storagekitdPID: 701,
          storagekitdStartTime: baseTime.addingTimeInterval(290),
          ioTotalBytes: 5_000,
          volumeTotalBytes: targetBytes,
          targetContainerBytes: targetBytes
        )
      )

      // New diskutil PID resets anchor and idle timers.
      let reanchored = detector.ingest(
        ResizeStallSample(
          timestamp: baseTime.addingTimeInterval(310),
          diskutilPID: 600,
          diskutilStartTime: baseTime.addingTimeInterval(310),
          storagekitdPID: 701,
          storagekitdStartTime: baseTime.addingTimeInterval(290),
          ioTotalBytes: 5_000,
          volumeTotalBytes: targetBytes,
          targetContainerBytes: targetBytes
        )
      )
      guard case .active = reanchored else {
        return XCTFail("New diskutil PID must reset stall state")
      }
      XCTAssertEqual(detector.trackedDiskutilPID, 600)
      XCTAssertEqual(detector.anchorStoragekitdPID, 701)
      XCTAssertFalse(detector.anchorStoragekitdLostOrReplaced)

      // Counter decrease (wrap/reset) treated conservatively as activity.
      let wrapped = detector.ingest(
        ResizeStallSample(
          timestamp: baseTime.addingTimeInterval(700),
          diskutilPID: 600,
          diskutilStartTime: baseTime.addingTimeInterval(310),
          storagekitdPID: nil,
          storagekitdStartTime: nil,
          ioTotalBytes: 1_000,
          volumeTotalBytes: targetBytes,
          physicalStoreBytes: originalBytes,
          targetContainerBytes: targetBytes
        )
      )
      guard case .active = wrapped else {
        return XCTFail("I/O counter wrap must reset idle timer")
      }

      // Missing statvfs (nil) prevents .likelyStalled even after 10 minutes idle.
      let missingStatvfs = detector.ingest(
        ResizeStallSample(
          timestamp: baseTime.addingTimeInterval(1300),
          diskutilPID: 600,
          diskutilStartTime: baseTime.addingTimeInterval(310),
          storagekitdPID: nil,
          storagekitdStartTime: nil,
          ioTotalBytes: 1_000,
          volumeTotalBytes: nil,
          targetContainerBytes: targetBytes
        )
      )
      guard case .active = missingStatvfs else {
        return XCTFail("Missing statvfs must fail safe to .active")
      }
    }
  }
#endif
