#if os(macOS)
  import CryptoKit
  import Foundation
  import OmarchyAppleInstallerTrustCore
  import XCTest

  @testable import OmarchyInstallerUXCore

  final class LiveInstallJournalModelTests: XCTestCase {
    func testFixtureReplayProducesPhaseProgression() throws {
      let lines = try JournalFixture.lines()
      var model = LiveInstallJournalModel()
      var titles = [String]()

      for line in lines {
        model.consume(line)
        titles.append(model.phaseTitle)
      }

      XCTAssertFalse(model.degraded)
      XCTAssertEqual(
        model.checkpoints.map(\.identifier),
        [
          "apfs-target-prepared", "stub-and-esp-installed",
          "recovery-handoff-prepared",
        ]
      )
      XCTAssertEqual(model.completion, .awaitingRecovery)
      XCTAssertEqual(model.stageFractions, [1, 1, 1])
      XCTAssertTrue(titles.contains("Preparing disk space…"))
      XCTAssertTrue(titles.contains("Writing boot files…"))
      XCTAssertTrue(titles.contains("Preparing final setup…"))
      XCTAssertEqual(model.feed.count, 7)
      XCTAssertEqual(model.feed.last?.kind, .completion)
    }

    func testPartialReplayTracksTheStageInFlight() throws {
      let lines = try JournalFixture.lines()
      var model = LiveInstallJournalModel()

      // Through the first checkpoint and the second started event.
      for line in lines.prefix(6) {
        model.consume(line)
      }

      XCTAssertFalse(model.degraded)
      XCTAssertEqual(model.stageFractions, [1, 0, 0])
      XCTAssertEqual(model.phaseTitle, "Writing boot files…")
      XCTAssertNil(model.completion)
    }

    func testCorruptLineDegradesWithoutThrowing() throws {
      let lines = try JournalFixture.lines()
      var model = LiveInstallJournalModel()
      for line in lines.prefix(4) {
        model.consume(line)
      }
      let goodCheckpoints = model.checkpoints

      model.consume(Data("{\"not\":\"an envelope\"}\n".utf8))

      XCTAssertTrue(model.degraded)
      XCTAssertEqual(model.checkpoints, goodCheckpoints)
      XCTAssertNil(model.completion)
    }

    func testSequenceRestartReplacesTheBuffer() throws {
      let lines = try JournalFixture.lines()
      var model = LiveInstallJournalModel()
      for line in lines {
        model.consume(line)
      }
      XCTAssertEqual(model.checkpoints.count, 3)

      // A reattach replays from offset zero on a fresh connection.
      let replay = lines.prefix(5).reduce(into: Data()) { $0.append($1) }
      model.consume(replay)

      XCTAssertFalse(model.degraded)
      XCTAssertEqual(model.checkpoints.map(\.identifier), ["apfs-target-prepared"])
      XCTAssertNil(model.completion)
      XCTAssertEqual(model.raw, replay)
    }

    func testWholeFileChunkIsAcceptedInOneGo() throws {
      let whole = try JournalFixture.data()
      var model = LiveInstallJournalModel()

      model.consume(whole)

      XCTAssertFalse(model.degraded)
      XCTAssertEqual(model.completion, .awaitingRecovery)
      XCTAssertEqual(model.stageFractions, [1, 1, 1])
    }

    func testResetClearsEverything() throws {
      var model = LiveInstallJournalModel()
      model.consume(try JournalFixture.data())

      model.reset()

      XCTAssertTrue(model.raw.isEmpty)
      XCTAssertFalse(model.degraded)
      XCTAssertTrue(model.checkpoints.isEmpty)
      XCTAssertTrue(model.feed.isEmpty)
      XCTAssertNil(model.completion)
      XCTAssertFalse(model.isShrinkingMacOS)
    }

    func testPreEventStageCopyAndResizeShrinkingStateTrackJournalTransitions() throws {
      let lines = try JournalFixture.lines()
      var model = LiveInstallJournalModel()

      // Before any event arrives (inspection + inventory + plan), title reflects
      // disk preflight rather than account verification.
      let t0 = Date(timeIntervalSince1970: 1_800_000_000)
      for line in lines.prefix(3) {
        model.consume(line, at: t0)
      }
      XCTAssertEqual(model.phaseTitle, "Checking the disk…")
      XCTAssertFalse(model.isShrinkingMacOS)
      XCTAssertNil(model.shrinkStartedAt)

      // Once apfs_preparation_started arrives on a resize plan, isShrinkingMacOS becomes true
      // and shrinkStartedAt records the exact shrink onset (separate from install start).
      let shrinkStart = t0.addingTimeInterval(120)
      model.consume(lines[3], at: shrinkStart)
      XCTAssertTrue(model.isShrinkingMacOS)
      XCTAssertEqual(model.shrinkStartedAt, shrinkStart)
      let display = model.display(startedAt: t0)
      XCTAssertTrue(display.isShrinkingMacOS)
      XCTAssertEqual(display.shrinkStartedAt, shrinkStart)

      // Once apfs-target-prepared checkpoint arrives, isShrinkingMacOS turns false
      // and shrinkStartedAt clears.
      model.consume(lines[4], at: shrinkStart.addingTimeInterval(600))
      XCTAssertFalse(model.isShrinkingMacOS)
      XCTAssertNil(model.shrinkStartedAt)
    }

    func testResizeEscalationThresholdAndDiskActivitySummaries() {
      XCTAssertFalse(
        PlainLanguage.shouldShowResizeEscalation(
          elapsed: PlainLanguage.resizeEscalationThresholdSeconds - 1
        )
      )
      XCTAssertTrue(
        PlainLanguage.shouldShowResizeEscalation(
          elapsed: PlainLanguage.resizeEscalationThresholdSeconds
        )
      )
      XCTAssertEqual(
        PlainLanguage.diskActivitySummary(throughputBytesPerSecond: nil),
        "Disk activity: monitoring…"
      )
      XCTAssertEqual(
        PlainLanguage.diskActivitySummary(throughputBytesPerSecond: 12_500_000),
        "Disk activity: active (12.5 MB/s)"
      )
      XCTAssertEqual(
        PlainLanguage.diskActivitySummary(throughputBytesPerSecond: 250_000),
        "Disk activity: quiet (0.25 MB/s)"
      )
      XCTAssertTrue(PlainLanguage.resizeExtendedWaitGuidance.contains("Remove Omarchy"))
      XCTAssertFalse(PlainLanguage.resizeExtendedWaitGuidance.contains("one more restart"))
      XCTAssertFalse(PlainLanguage.resizeExtendedWaitGuidance.contains("Your macOS data is intact"))
    }

    func testFreeSpacePlanDoesNotEnterShrinkingMacOSState() throws {
      func lengthPrefixedHex(_ fields: [String]) -> String {
        let canonical = fields.map { "\($0.utf8.count):\($0)" }.joined(separator: "|")
        return SHA256.hash(data: Data(canonical.utf8))
          .map { String(format: "%02x", $0) }
          .joined()
      }
      let sha = "sha256:" + String(repeating: "b", count: 64)
      let layoutDigest =
        "sha256:"
        + lengthPrefixedHex([
          "disk0", "free", "disk0s3", "447750000000", "107374182400",
        ])
      let digest = lengthPrefixedHex([
        "apple,j314s", "disk0", layoutDigest, "free", "disk0s3", "447750000000", "107374182400",
        "v0.9.0-omarchy.6", sha, sha, sha, "enterOneTrueRecovery,authenticateMachineOwner",
      ])
      let transcript = """
        {"schema_version":1,"sequence":1,"type":"inspection","payload":{"device_identifier":"apple,j314s","support":"supported"}}
        {"schema_version":1,"sequence":2,"type":"inventory","payload":{"layout_digest":"\(layoutDigest)","system_store_identifier":"disk0","candidates":[{"kind":"free","source_identifier":"disk0s3","offset_bytes":447750000000,"length_bytes":107374182400,"minimum_install_bytes":67501226240,"minimum_container_bytes":0}]}}
        {"schema_version":1,"sequence":3,"type":"plan","payload":{"plan_digest":"\(digest)","device_identifier":"apple,j314s","store_identifier":"disk0","layout_digest":"\(layoutDigest)","candidate_kind":"free","source_identifier":"disk0s3","offset_bytes":447750000000,"length_bytes":107374182400,"engine_version":"v0.9.0-omarchy.6","engine_digest":"\(sha)","metadata_digest":"\(sha)","payload_digest":"\(sha)","required_human_steps":["enterOneTrueRecovery","authenticateMachineOwner"]}}
        {"schema_version":1,"sequence":4,"type":"event","payload":{"plan_digest":"\(digest)","name":"apfs_preparation_started"}}
        """ + "\n"
      _ = try AppleInstallerTrustCore().validateEngineTranscript(Data(transcript.utf8))
      var model = LiveInstallJournalModel()
      model.consume(Data(transcript.utf8))
      XCTAssertFalse(model.degraded)
      XCTAssertFalse(model.isShrinkingMacOS)
    }
  }

  /// The recorded 2026-08-29 M1 fresh install, decoded by the real trust core.
  enum JournalFixture {
    static func url() -> URL {
      var root = URL(fileURLWithPath: #filePath)
      for _ in 0..<3 {
        root = root.deletingLastPathComponent()
      }
      return
        root
        .appendingPathComponent("evidence/apple-silicon")
        .appendingPathComponent("2026-08-29-m1-fresh-install-v6")
        .appendingPathComponent("execution-journal.jsonl")
    }

    static func data() throws -> Data {
      try Data(contentsOf: url())
    }

    static func lines() throws -> [Data] {
      let data = try data()
      var result = [Data]()
      var start = data.startIndex
      while let newline = data[start...].firstIndex(of: 0x0A) {
        result.append(Data(data[start...newline]))
        start = data.index(after: newline)
      }
      return result
    }
  }
#endif
