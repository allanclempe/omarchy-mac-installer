#if os(macOS)
  import XCTest
  @testable import OmarchyInstallerUXCore

  final class InstallationProgressEstimateTests: XCTestCase {
    func testEstimateAdvancesWithoutClaimingCompletion() {
      var estimate = InstallationProgressEstimate()
      estimate.update(elapsed: 60, completedStages: 0)
      let first = estimate.fraction
      estimate.update(elapsed: 120, completedStages: 0)
      XCTAssertGreaterThan(estimate.fraction, first)
      estimate.update(elapsed: 100_000, completedStages: 3)
      XCTAssertLessThan(estimate.fraction, 1)
      XCTAssertNil(estimate.remainingMinutes(elapsed: 800))
    }

    func testClockOrCheckpointRegressionCannotMoveTheBarBack() {
      var estimate = InstallationProgressEstimate()
      estimate.update(elapsed: 400, completedStages: 2)
      XCTAssertEqual(estimate.remainingMinutes(elapsed: 10), 1)
      let previous = estimate.fraction
      estimate.update(elapsed: 10, completedStages: 0)
      XCTAssertEqual(estimate.fraction, previous)
    }

    func testResizePhaseSuppressesCountdownAndTransitionsSmoothlyAfterPreparation() {
      var estimate = InstallationProgressEstimate(expectedSeconds: 300)
      estimate.update(elapsed: 90, completedStages: 0)

      // T1.5-1: Resize plan during apfs_preparation suppresses remaining minutes.
      XCTAssertNil(estimate.remainingMinutes(elapsed: 90, isShrinkingMacOS: true))

      // T1.5-3: Non-resize plan keeps existing estimate behavior.
      XCTAssertEqual(estimate.remainingMinutes(elapsed: 90, isShrinkingMacOS: false), 4)

      // T1.5-2: Transitioning past apfs-target-prepared resumes estimate without moving bar back.
      let beforeStage1 = estimate.fraction
      estimate.update(elapsed: 120, completedStages: 1)
      XCTAssertGreaterThanOrEqual(estimate.fraction, beforeStage1)
      XCTAssertNotNil(estimate.remainingMinutes(elapsed: 120, isShrinkingMacOS: false))
    }
  }
#endif
