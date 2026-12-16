#if os(macOS)
  import CryptoKit
  import Darwin
  import Foundation
  import XCTest

  @testable import OmarchyAppleInstallerTrustCore

  final class OmarchyRemovalBareStubTests: XCTestCase {
    private static let diskSize: UInt64 = 500_000_000_000
    private static let iscOffset: UInt64 = 24_576
    private static let iscSize: UInt64 = 524_288_000
    private static let macOSOffset: UInt64 = iscOffset + iscSize
    private static let macOSSize: UInt64 = 400_000_000_000
    private static let freeOffset: UInt64 = macOSOffset + macOSSize
    private static let freeLength: UInt64 = 83_000_000_000
    private static let stubSize: UInt64 = 2_499_805_184
    private static let neoStubSize: UInt64 = 5_999_951_872
    private static let recoveryOffset: UInt64 = freeOffset + freeLength
    private static let recoverySize: UInt64 = 5_368_709_120

    private static let iscUUID = "11111111-1111-4111-8111-111111111111"
    private static let macOSStoreUUID = "22222222-2222-4222-8222-222222222222"
    private static let macOSContainerUUID = "33333333-3333-4333-8333-333333333333"
    private static let stubUUID = "44444444-4444-4444-8444-444444444444"
    private static let stubContainerUUID = "55555555-5555-4555-8555-555555555555"
    private static let stubVolumeUUID = "66666666-6666-4666-8666-666666666666"
    private static let recoveryUUID = "77777777-7777-4777-8777-777777777777"

    func testFreeSpaceBareStubWithAPFSPreparationJournalIsRecognizedAndRemoved() throws {
      let snapshot = makeBareStubSnapshot()
      let built = makeJournal(
        candidateKind: "free",
        sourceIdentifier: "disk0s2",
        candidateOffset: Self.freeOffset,
        candidateLength: Self.freeLength,
        planOffset: Self.freeOffset,
        planLength: Self.freeLength,
        trailingRecords: [("event", ["name": "apfs_preparation_started"])]
      )
      let record = try XCTUnwrap(RemovalInterruptedStub.parse(transcript: built.data))
      let disks = BareStubTestDisks(
        snapshot: snapshot,
        bareStubEvidence: RemovalBareStubEvidence(unexpectedEntries: [], interruptedStubs: [record])
      )

      let plan = try OmarchyRemovalPlan(disks: disks)
      XCTAssertEqual(plan.kind, .installation)
      XCTAssertNil(plan.installation)
      XCTAssertEqual(plan.bareStub?.stub.uuid, Self.stubUUID)
      XCTAssertEqual(plan.members.map(\.uuid), [Self.stubUUID])
      XCTAssertEqual(plan.reclaimBytes, Self.freeLength)

      let ticket = plan.ticket(id: UUID())
      XCTAssertEqual(ticket.verifiedOmarchy, true)
      XCTAssertEqual(ticket.deletions.count, 1)
      XCTAssertEqual(ticket.deletions[0].bytes, Self.stubSize)

      var phases = [String]()
      try OmarchyRemovalExecutor(disks: disks).execute(plan) { phases.append($0) }
      XCTAssertEqual(disks.deletedContainers, [Self.stubUUID])
      XCTAssertEqual(disks.growCalls, 1)
      XCTAssertEqual(phases, ["removing-\(Self.stubUUID)", "returning-space-to-macos", "complete"])
    }

    func testResizeBareStubNeoSizeWithCheckpointEvidenceIsRecognizedAndRemoved() throws {
      let snapshot = makeBareStubSnapshot(stubSize: Self.neoStubSize)
      let evidenceJSON = Data(
        Self.jsonLine([
          "offset_bytes": Self.freeOffset,
          "partition_identifier": "disk0s4",
          "plan_digest": "",
          "size_bytes": Self.neoStubSize,
          "uuid": Self.stubUUID,
        ]).utf8
      )
      _ = evidenceJSON

      let preBuilt = makeJournal(
        candidateKind: "resize",
        sourceIdentifier: "disk0s2",
        candidateOffset: Self.macOSOffset,
        candidateLength: Self.macOSSize + Self.freeLength,
        planOffset: Self.freeOffset,
        planLength: Self.freeLength,
        trailingRecords: []
      )
      let targetData = Data(
        Self.jsonLine([
          "offset_bytes": Self.freeOffset,
          "partition_identifier": "disk0s4",
          "plan_digest": preBuilt.planDigest,
          "size_bytes": Self.neoStubSize,
          "uuid": Self.stubUUID,
        ]).utf8
      )
      let targetDigest = SHA256Digest(hashing: targetData).rawValue
      let built = makeJournal(
        candidateKind: "resize",
        sourceIdentifier: "disk0s2",
        candidateOffset: Self.macOSOffset,
        candidateLength: Self.macOSSize + Self.freeLength,
        planOffset: Self.freeOffset,
        planLength: Self.freeLength,
        trailingRecords: [
          ("event", ["name": "apfs_preparation_started"]),
          (
            "checkpoint",
            [
              "identifier": "apfs-target-prepared",
              "phase": "apfs_preparation",
              "evidence_digest": targetDigest,
            ]
          ),
        ]
      )
      let record = try XCTUnwrap(
        RemovalInterruptedStub.parse(transcript: built.data, target: targetData))
      XCTAssertEqual(record.stubUUID, Self.stubUUID)

      let disks = BareStubTestDisks(
        snapshot: snapshot,
        bareStubEvidence: RemovalBareStubEvidence(unexpectedEntries: [], interruptedStubs: [record])
      )
      let plan = try OmarchyRemovalPlan(disks: disks)
      XCTAssertEqual(plan.bareStub?.stub.size, Self.neoStubSize)
      try OmarchyRemovalExecutor(disks: disks).execute(plan) { _ in }
      XCTAssertEqual(disks.deletedContainers, [Self.stubUUID])
      XCTAssertEqual(disks.growCalls, 1)
    }

    func testRefusesBareStubWithoutMatchingJournalOrWithMismatchedEvidenceUUID() throws {
      let snapshot = makeBareStubSnapshot()

      // 1. No journal at all -> refuses.
      let noJournalDisks = BareStubTestDisks(
        snapshot: snapshot,
        bareStubEvidence: RemovalBareStubEvidence(unexpectedEntries: [], interruptedStubs: [])
      )
      XCTAssertThrowsError(try OmarchyRemovalPlan(disks: noJournalDisks)) { error in
        XCTAssertTrue(error.localizedDescription.contains("no installer record confirms"))
      }

      // 2. Mismatched checkpoint evidence UUID -> refuses.
      let preBuilt = makeJournal(
        candidateKind: "free",
        sourceIdentifier: "disk0s2",
        candidateOffset: Self.freeOffset,
        candidateLength: Self.freeLength,
        planOffset: Self.freeOffset,
        planLength: Self.freeLength,
        trailingRecords: []
      )
      let otherUUID = "99999999-9999-4999-8999-999999999999"
      let targetData = Data(
        Self.jsonLine([
          "offset_bytes": Self.freeOffset,
          "partition_identifier": "disk0s4",
          "plan_digest": preBuilt.planDigest,
          "size_bytes": Self.stubSize,
          "uuid": otherUUID,
        ]).utf8
      )
      let built = makeJournal(
        candidateKind: "free",
        sourceIdentifier: "disk0s2",
        candidateOffset: Self.freeOffset,
        candidateLength: Self.freeLength,
        planOffset: Self.freeOffset,
        planLength: Self.freeLength,
        trailingRecords: [
          ("event", ["name": "apfs_preparation_started"]),
          (
            "checkpoint",
            [
              "identifier": "apfs-target-prepared",
              "phase": "apfs_preparation",
              "evidence_digest": SHA256Digest(hashing: targetData).rawValue,
            ]
          ),
        ]
      )
      let mismatchedRecord = try XCTUnwrap(
        RemovalInterruptedStub.parse(transcript: built.data, target: targetData))
      let mismatchedDisks = BareStubTestDisks(
        snapshot: snapshot,
        bareStubEvidence: RemovalBareStubEvidence(
          unexpectedEntries: [], interruptedStubs: [mismatchedRecord])
      )
      XCTAssertThrowsError(try OmarchyRemovalPlan(disks: mismatchedDisks)) { error in
        XCTAssertTrue(
          error.localizedDescription.contains("conflicts with this startup partition"))
      }
    }

    func testRefusesNonEmptyBareStubAndRevalidatesBeforeExecution() throws {
      let snapshot = makeBareStubSnapshot()
      let built = makeJournal(
        candidateKind: "free",
        sourceIdentifier: "disk0s2",
        candidateOffset: Self.freeOffset,
        candidateLength: Self.freeLength,
        planOffset: Self.freeOffset,
        planLength: Self.freeLength,
        trailingRecords: [("event", ["name": "apfs_preparation_started"])]
      )
      let record = try XCTUnwrap(RemovalInterruptedStub.parse(transcript: built.data))

      // 1. Non-empty at review -> refuses.
      let nonEmptyDisks = BareStubTestDisks(
        snapshot: snapshot,
        bareStubEvidence: RemovalBareStubEvidence(
          unexpectedEntries: ["Documents"], interruptedStubs: [record])
      )
      XCTAssertThrowsError(try OmarchyRemovalPlan(disks: nonEmptyDisks)) { error in
        XCTAssertTrue(error.localizedDescription.contains("isn’t empty"))
      }

      // 2. Empty at review, populated before execute -> execute refuses before deletion.
      let racingDisks = BareStubTestDisks(
        snapshot: snapshot,
        bareStubEvidence: RemovalBareStubEvidence(unexpectedEntries: [], interruptedStubs: [record])
      )
      let plan = try OmarchyRemovalPlan(disks: racingDisks)
      racingDisks.bareStubEvidence = RemovalBareStubEvidence(
        unexpectedEntries: ["user-file.txt"], interruptedStubs: [record])
      XCTAssertThrowsError(try OmarchyRemovalExecutor(disks: racingDisks).execute(plan) { _ in }) {
        error in
        XCTAssertTrue(error.localizedDescription.contains("changed since you reviewed it"))
      }
      XCTAssertTrue(racingDisks.deletedContainers.isEmpty)
    }

    func testRefusesNonStubSizeWrongNameMultipleMiddlePartitionsOrActivePreparation() throws {
      // Wrong size (20 GB) -> classified .foreign -> refused.
      XCTAssertThrowsError(
        try RemovalLayout.recognize(makeBareStubSnapshot(stubSize: 20_000_000_000))
      ) { error in
        XCTAssertTrue(error.localizedDescription.contains("isn’t part of an installation"))
      }

      // Wrong volume name ("Backup") -> classified .foreign -> refused.
      XCTAssertThrowsError(
        try RemovalLayout.recognize(makeBareStubSnapshot(volumeName: "Backup"))
      ) { error in
        XCTAssertTrue(error.localizedDescription.contains("isn’t part of an installation"))
      }

      // Multiple middle partitions ([bareStub, extra partition]) -> refused.
      var multiMiddle = makeBareStubSnapshot()
      multiMiddle.partitions.insert(
        RemovalPartition(
          identifier: "disk0s5",
          uuid: "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB",
          type: "Linux Filesystem",
          offset: Self.freeOffset + Self.stubSize,
          size: 1_000_000_000,
          name: ""
        ),
        at: 3
      )
      XCTAssertThrowsError(try RemovalLayout.recognize(multiMiddle)) { error in
        XCTAssertTrue(error.localizedDescription.contains("isn’t part of an installation"))
      }

      // Active diskutil addPartition blocks bare stub review.
      let snapshot = makeBareStubSnapshot()
      let built = makeJournal(
        candidateKind: "free",
        sourceIdentifier: "disk0s2",
        candidateOffset: Self.freeOffset,
        candidateLength: Self.freeLength,
        planOffset: Self.freeOffset,
        planLength: Self.freeLength,
        trailingRecords: [("event", ["name": "apfs_preparation_started"])]
      )
      let record = try XCTUnwrap(RemovalInterruptedStub.parse(transcript: built.data))
      let busyDisks = BareStubTestDisks(
        snapshot: snapshot,
        bareStubEvidence: RemovalBareStubEvidence(
          unexpectedEntries: [], interruptedStubs: [record]),
        activePreparation: true
      )
      XCTAssertThrowsError(try OmarchyRemovalPlan(disks: busyDisks)) { error in
        XCTAssertEqual(error.localizedDescription, RemovalText.activeResizeRunning)
      }
    }

    func testRefusedDeleteOnBareStubReturnsNothingDeletedWhenUnchanged() throws {
      let snapshot = makeBareStubSnapshot()
      let built = makeJournal(
        candidateKind: "free",
        sourceIdentifier: "disk0s2",
        candidateOffset: Self.freeOffset,
        candidateLength: Self.freeLength,
        planOffset: Self.freeOffset,
        planLength: Self.freeLength,
        trailingRecords: [("event", ["name": "apfs_preparation_started"])]
      )
      let record = try XCTUnwrap(RemovalInterruptedStub.parse(transcript: built.data))
      let disks = BareStubTestDisks(
        snapshot: snapshot,
        bareStubEvidence: RemovalBareStubEvidence(
          unexpectedEntries: [], interruptedStubs: [record]),
        failDeleteWithBusy: true
      )
      let plan = try OmarchyRemovalPlan(disks: disks)
      XCTAssertThrowsError(try OmarchyRemovalExecutor(disks: disks).execute(plan) { _ in }) {
        error in
        let failure = error as? RemovalFailure
        XCTAssertEqual(failure?.nothingDeleted, true)
      }
    }

    func testDiskOperatorFailsClosedOnUnsuitableOrOrphanJournalsAndAcceptsCleanDirectory() throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "bare-stub-journals-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      defer { try? FileManager.default.removeItem(at: root) }

      let validBuilt = makeJournal(
        candidateKind: "free",
        sourceIdentifier: "disk0s2",
        candidateOffset: Self.freeOffset,
        candidateLength: Self.freeLength,
        planOffset: Self.freeOffset,
        planLength: Self.freeLength,
        trailingRecords: [("event", ["name": "apfs_preparation_started"])]
      )
      let validName = String(repeating: "a", count: 64) + ".jsonl"
      let validURL = root.appendingPathComponent(validName)
      try validBuilt.data.write(to: validURL)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: validURL.path)

      // Production timing companion (<journal>.performance.jsonl) created during
      // preflight must be allowed when paired with a recognized primary journal.
      let perfURL = root.appendingPathComponent(validName + ".performance.jsonl")
      try Data("{\"stage\":\"preflight\",\"elapsed_ms\":12}\n".utf8).write(to: perfURL)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: perfURL.path)

      // A harmless pre-mutation-only journal (plan only, no mutation events) is ignored.
      let planOnlyBuilt = makeJournal(
        candidateKind: "free",
        sourceIdentifier: "disk0s2",
        candidateOffset: Self.freeOffset,
        candidateLength: Self.freeLength,
        planOffset: Self.freeOffset,
        planLength: Self.freeLength,
        trailingRecords: []
      )
      let planOnlyURL = root.appendingPathComponent(String(repeating: "e", count: 64) + ".jsonl")
      try planOnlyBuilt.data.write(to: planOnlyURL)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o600], ofItemAtPath: planOnlyURL.path)

      // Clean directory (including production .performance.jsonl companion) -> accepted without conflict.
      let cleanScan = MacRemovalDiskOperator.interruptedStubInstalls(in: root, owner: getuid())
      XCTAssertFalse(cleanScan.hasConflictingJournal)
      XCTAssertEqual(cleanScan.records.count, 1)
      XCTAssertEqual(cleanScan.records[0].planDigest, validBuilt.planDigest)
      XCTAssertEqual(cleanScan.records[0].candidateKind, "free")
      XCTAssertNil(cleanScan.records[0].stubUUID)

      // 0a. Orphan .performance.jsonl (no matching primary .jsonl) fails closed.
      let orphanPerfURL = root.appendingPathComponent(
        String(repeating: "f", count: 64) + ".jsonl.performance.jsonl")
      try Data("{}\n".utf8).write(to: orphanPerfURL)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o600], ofItemAtPath: orphanPerfURL.path)
      XCTAssertTrue(
        MacRemovalDiskOperator.interruptedStubInstalls(in: root, owner: getuid())
          .hasConflictingJournal)
      try FileManager.default.removeItem(at: orphanPerfURL)

      // 0b. Symlink .performance.jsonl fails closed.
      try FileManager.default.removeItem(at: perfURL)
      try FileManager.default.createSymbolicLink(at: perfURL, withDestinationURL: validURL)
      XCTAssertTrue(
        MacRemovalDiskOperator.interruptedStubInstalls(in: root, owner: getuid())
          .hasConflictingJournal)
      try FileManager.default.removeItem(at: perfURL)
      try Data("{\"stage\":\"preflight\",\"elapsed_ms\":12}\n".utf8).write(to: perfURL)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: perfURL.path)

      // 0c. Later-stage evidence (*.stub-and-esp-installed.evidence, *.recovery-handoff-prepared.evidence),
      //     whether orphan or paired with an intent-only journal, fails closed.
      for suffix in [
        ".stub-and-esp-installed.evidence",
        ".recovery-handoff-prepared.evidence",
      ] {
        for base in [validName, String(repeating: "f", count: 64) + ".jsonl"] {
          let evURL = root.appendingPathComponent(base + suffix)
          try Data("{}".utf8).write(to: evURL)
          try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: evURL.path)
          XCTAssertTrue(
            MacRemovalDiskOperator.interruptedStubInstalls(in: root, owner: getuid())
              .hasConflictingJournal,
            "Expected conflict for \(base + suffix)")
          try FileManager.default.removeItem(at: evURL)
        }
      }

      // 1. FIFO journal must not block AND must fail closed (hasConflictingJournal = true).
      let fifoURL = root.appendingPathComponent(String(repeating: "b", count: 64) + ".jsonl")
      XCTAssertEqual(Darwin.mkfifo(fifoURL.path, 0o600), 0)
      XCTAssertTrue(
        MacRemovalDiskOperator.interruptedStubInstalls(in: root, owner: getuid())
          .hasConflictingJournal)
      try FileManager.default.removeItem(at: fifoURL)

      // 2. Symlink journal must fail closed.
      let linkURL = root.appendingPathComponent(String(repeating: "c", count: 64) + ".jsonl")
      try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: validURL)
      XCTAssertTrue(
        MacRemovalDiskOperator.interruptedStubInstalls(in: root, owner: getuid())
          .hasConflictingJournal)
      try FileManager.default.removeItem(at: linkURL)

      // 3. Completed journal alongside interrupted journal fails closed.
      let completedBuilt = makeJournal(
        candidateKind: "free",
        sourceIdentifier: "disk0s2",
        candidateOffset: Self.freeOffset,
        candidateLength: Self.freeLength,
        planOffset: Self.freeOffset,
        planLength: Self.freeLength,
        trailingRecords: [
          ("event", ["name": "apfs_preparation_started"]),
          ("completion", ["outcome": "awaiting_recovery"]),
        ]
      )
      let completedURL = root.appendingPathComponent(String(repeating: "d", count: 64) + ".jsonl")
      try completedBuilt.data.write(to: completedURL)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o600], ofItemAtPath: completedURL.path)
      XCTAssertTrue(
        MacRemovalDiskOperator.interruptedStubInstalls(in: root, owner: getuid())
          .hasConflictingJournal)
      try FileManager.default.removeItem(at: completedURL)

      // 4. Orphan .partitions.receipt (no matching .jsonl) fails closed.
      let orphanReceiptURL = root.appendingPathComponent(
        String(repeating: "f", count: 64) + ".jsonl.partitions.receipt")
      try Data("{\"partitions\":[]}".utf8).write(to: orphanReceiptURL)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o600], ofItemAtPath: orphanReceiptURL.path)
      XCTAssertTrue(
        MacRemovalDiskOperator.interruptedStubInstalls(in: root, owner: getuid())
          .hasConflictingJournal)
      try FileManager.default.removeItem(at: orphanReceiptURL)

      // 5. Orphan .apfs-target-prepared.evidence (no matching .jsonl) fails closed.
      let orphanEvidenceURL = root.appendingPathComponent(
        String(repeating: "f", count: 64) + ".jsonl.apfs-target-prepared.evidence")
      try Data("{}".utf8).write(to: orphanEvidenceURL)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o600], ofItemAtPath: orphanEvidenceURL.path)
      XCTAssertTrue(
        MacRemovalDiskOperator.interruptedStubInstalls(in: root, owner: getuid())
          .hasConflictingJournal)
      try FileManager.default.removeItem(at: orphanEvidenceURL)

      // 6. Paired .partitions.receipt fails closed and drops the record.
      let receiptURL = root.appendingPathComponent(validName + ".partitions.receipt")
      try Data("{\"plan_digest\":\"\(validBuilt.planDigest)\",\"partitions\":[]}".utf8).write(
        to: receiptURL)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o600], ofItemAtPath: receiptURL.path)
      let conflictedScan = MacRemovalDiskOperator.interruptedStubInstalls(in: root, owner: getuid())
      XCTAssertTrue(conflictedScan.hasConflictingJournal)
      XCTAssertTrue(conflictedScan.records.isEmpty)
    }

    func testRejectsConflictingCrossPlanStubUUIDDriftedOffsetAndInvalidStageSequence() throws {
      let snapshot = makeBareStubSnapshot()
      let planABuilt = makeJournal(
        candidateKind: "free",
        sourceIdentifier: "disk0s2",
        candidateOffset: Self.freeOffset,
        candidateLength: Self.freeLength,
        planOffset: Self.freeOffset,
        planLength: Self.freeLength,
        trailingRecords: [("event", ["name": "apfs_preparation_started"])]
      )
      let planARecord = try XCTUnwrap(RemovalInterruptedStub.parse(transcript: planABuilt.data))

      // Plan B (different planDigest on the same disk) names a different stub UUID -> REFUSES!
      let planBPre = makeJournal(
        candidateKind: "resize",
        sourceIdentifier: "disk0s2",
        candidateOffset: Self.macOSOffset,
        candidateLength: Self.macOSSize + Self.freeLength,
        planOffset: Self.freeOffset,
        planLength: Self.freeLength,
        trailingRecords: []
      )
      let otherUUID = "99999999-9999-4999-8999-999999999999"
      let planBTarget = Data(
        Self.jsonLine([
          "offset_bytes": Self.freeOffset,
          "partition_identifier": "disk0s4",
          "plan_digest": planBPre.planDigest,
          "size_bytes": Self.stubSize,
          "uuid": otherUUID,
        ]).utf8
      )
      let planBBuilt = makeJournal(
        candidateKind: "resize",
        sourceIdentifier: "disk0s2",
        candidateOffset: Self.macOSOffset,
        candidateLength: Self.macOSSize + Self.freeLength,
        planOffset: Self.freeOffset,
        planLength: Self.freeLength,
        trailingRecords: [
          ("event", ["name": "apfs_preparation_started"]),
          (
            "checkpoint",
            [
              "identifier": "apfs-target-prepared",
              "phase": "apfs_preparation",
              "evidence_digest": SHA256Digest(hashing: planBTarget).rawValue,
            ]
          ),
        ]
      )
      let planBRecord = try XCTUnwrap(
        RemovalInterruptedStub.parse(transcript: planBBuilt.data, target: planBTarget))

      let crossPlanDisks = BareStubTestDisks(
        snapshot: snapshot,
        bareStubEvidence: RemovalBareStubEvidence(
          unexpectedEntries: [],
          interruptedStubs: [planARecord, planBRecord]
        )
      )
      XCTAssertThrowsError(try OmarchyRemovalPlan(disks: crossPlanDisks)) { error in
        XCTAssertTrue(
          error.localizedDescription.contains("conflicts with this startup partition"))
      }

      // Same live UUID but conflicting size in journal B must ALSO veto intent-only journal A!
      let sameUUIDWrongSizeTarget = Data(
        Self.jsonLine([
          "offset_bytes": Self.freeOffset,
          "partition_identifier": "disk0s4",
          "plan_digest": planBPre.planDigest,
          "size_bytes": Self.stubSize + 4096,
          "uuid": Self.stubUUID,
        ]).utf8
      )
      let sameUUIDWrongSizeJournal = makeJournal(
        candidateKind: "resize",
        sourceIdentifier: "disk0s2",
        candidateOffset: Self.macOSOffset,
        candidateLength: Self.macOSSize + Self.freeLength,
        planOffset: Self.freeOffset,
        planLength: Self.freeLength,
        trailingRecords: [
          ("event", ["name": "apfs_preparation_started"]),
          (
            "checkpoint",
            [
              "identifier": "apfs-target-prepared",
              "phase": "apfs_preparation",
              "evidence_digest": SHA256Digest(hashing: sameUUIDWrongSizeTarget).rawValue,
            ]
          ),
        ]
      )
      let sameUUIDWrongSizeRecord = try XCTUnwrap(
        RemovalInterruptedStub.parse(
          transcript: sameUUIDWrongSizeJournal.data, target: sameUUIDWrongSizeTarget))
      let contradictoryGeometryDisks = BareStubTestDisks(
        snapshot: snapshot,
        bareStubEvidence: RemovalBareStubEvidence(
          unexpectedEntries: [],
          interruptedStubs: [planARecord, sameUUIDWrongSizeRecord]
        )
      )
      XCTAssertThrowsError(try OmarchyRemovalPlan(disks: contradictoryGeometryDisks)) { error in
        XCTAssertTrue(
          error.localizedDescription.contains("conflicts with this startup partition"))
      }

      // Drifted offset (planOffset shifted by 4096 bytes) -> does not match!
      let driftedBuilt = makeJournal(
        candidateKind: "free",
        sourceIdentifier: "disk0s2",
        candidateOffset: Self.freeOffset + 4096,
        candidateLength: Self.freeLength - 4096,
        planOffset: Self.freeOffset + 4096,
        planLength: Self.freeLength - 4096,
        trailingRecords: [("event", ["name": "apfs_preparation_started"])]
      )
      let driftedRecord = try XCTUnwrap(RemovalInterruptedStub.parse(transcript: driftedBuilt.data))
      let driftedDisks = BareStubTestDisks(
        snapshot: snapshot,
        bareStubEvidence: RemovalBareStubEvidence(
          unexpectedEntries: [], interruptedStubs: [driftedRecord])
      )
      XCTAssertThrowsError(try OmarchyRemovalPlan(disks: driftedDisks)) { error in
        XCTAssertTrue(error.localizedDescription.contains("no installer record confirms"))
      }

      // Unexpected event -> parse returns nil!
      let unexpectedEvent = makeJournal(
        candidateKind: "free",
        sourceIdentifier: "disk0s2",
        candidateOffset: Self.freeOffset,
        candidateLength: Self.freeLength,
        planOffset: Self.freeOffset,
        planLength: Self.freeLength,
        trailingRecords: [
          ("event", ["name": "apfs_preparation_started"]),
          ("event", ["name": "bogus_event"]),
        ]
      )
      XCTAssertNil(RemovalInterruptedStub.parse(transcript: unexpectedEvent.data))

      // Incomplete replace sequence (missing existing-install-removed checkpoint) -> parse returns nil;
      // complete replace sequence -> parse succeeds.
      let replaceIdentity = SHA256Digest(hashing: Data("existing-omarchy-install".utf8)).rawValue
      let incompleteReplace = makeJournal(
        candidateKind: "replace",
        sourceIdentifier: "disk0s4",
        candidateOffset: Self.freeOffset,
        candidateLength: Self.freeLength,
        planOffset: Self.freeOffset,
        planLength: Self.freeLength,
        candidateIdentityDigest: replaceIdentity,
        trailingRecords: [
          ("event", ["name": "existing_removal_started"]),
          ("event", ["name": "apfs_preparation_started"]),
        ]
      )
      XCTAssertNil(RemovalInterruptedStub.parse(transcript: incompleteReplace.data))

      let removedBytes = Data("removed".utf8)
      let validReplace = makeJournal(
        candidateKind: "replace",
        sourceIdentifier: "disk0s4",
        candidateOffset: Self.freeOffset,
        candidateLength: Self.freeLength,
        planOffset: Self.freeOffset,
        planLength: Self.freeLength,
        candidateIdentityDigest: replaceIdentity,
        trailingRecords: [
          ("event", ["name": "existing_removal_started"]),
          (
            "checkpoint",
            [
              "identifier": "existing-install-removed",
              "phase": "existing_removal",
              "evidence_digest": SHA256Digest(hashing: removedBytes).rawValue,
            ]
          ),
          ("event", ["name": "apfs_preparation_started"]),
        ]
      )
      // Missing removedEvidence -> rejected.
      XCTAssertNil(RemovalInterruptedStub.parse(transcript: validReplace.data))
      // Mismatched removedEvidence -> rejected.
      XCTAssertNil(
        RemovalInterruptedStub.parse(
          transcript: validReplace.data, removedEvidence: Data("wrong".utf8)))
      // Matching removedEvidence -> accepted and carries its digest.
      let parsedReplace = try XCTUnwrap(
        RemovalInterruptedStub.parse(transcript: validReplace.data, removedEvidence: removedBytes))
      XCTAssertEqual(parsedReplace.candidateKind, "replace")
      XCTAssertEqual(parsedReplace.removedEvidence, SHA256Digest(hashing: removedBytes))

      // If existing-install-removed.evidence disappears after review/approval,
      // revalidation fails closed with zero deletions.
      let replaceDir = FileManager.default.temporaryDirectory.appendingPathComponent(
        "bare-stub-replace-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(
        at: replaceDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      defer { try? FileManager.default.removeItem(at: replaceDir) }
      let replaceName = String(repeating: "a", count: 64) + ".jsonl"
      let replaceJournalURL = replaceDir.appendingPathComponent(replaceName)
      let replaceRemovedURL = replaceDir.appendingPathComponent(
        replaceName + ".existing-install-removed.evidence")
      try validReplace.data.write(to: replaceJournalURL)
      try removedBytes.write(to: replaceRemovedURL)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o600], ofItemAtPath: replaceJournalURL.path)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o600], ofItemAtPath: replaceRemovedURL.path)

      let initialReplaceScan = MacRemovalDiskOperator.interruptedStubInstalls(
        in: replaceDir, owner: getuid())
      XCTAssertFalse(initialReplaceScan.hasConflictingJournal)
      XCTAssertEqual(initialReplaceScan.records.count, 1)

      let replaceDisks = BareStubTestDisks(
        snapshot: snapshot,
        bareStubEvidence: RemovalBareStubEvidence(
          unexpectedEntries: [],
          interruptedStubs: initialReplaceScan.records,
          hasConflictingJournal: initialReplaceScan.hasConflictingJournal
        )
      )
      let replacePlan = try OmarchyRemovalPlan(disks: replaceDisks)
      // Remove existing-install-removed.evidence after review, before execution.
      try FileManager.default.removeItem(at: replaceRemovedURL)
      let afterRemovalScan = MacRemovalDiskOperator.interruptedStubInstalls(
        in: replaceDir, owner: getuid())
      XCTAssertTrue(afterRemovalScan.hasConflictingJournal)
      XCTAssertTrue(afterRemovalScan.records.isEmpty)
      replaceDisks.bareStubEvidence = RemovalBareStubEvidence(
        unexpectedEntries: [],
        interruptedStubs: afterRemovalScan.records,
        hasConflictingJournal: afterRemovalScan.hasConflictingJournal
      )
      XCTAssertThrowsError(
        try OmarchyRemovalExecutor(disks: replaceDisks).execute(replacePlan, authorization: nil) {
          _ in
        }
      ) { error in
        XCTAssertTrue(error.localizedDescription.contains("changed since you reviewed it"))
      }
      XCTAssertTrue(replaceDisks.deletedContainers.isEmpty)

      // Checkpoint evidence with offset != plan.offsetBytes -> parse returns nil!
      let wrongOffsetTarget = Data(
        Self.jsonLine([
          "offset_bytes": Self.freeOffset + 4096,
          "partition_identifier": "disk0s4",
          "plan_digest": planBPre.planDigest,
          "size_bytes": Self.stubSize,
          "uuid": Self.stubUUID,
        ]).utf8
      )
      let wrongOffsetJournal = makeJournal(
        candidateKind: "resize",
        sourceIdentifier: "disk0s2",
        candidateOffset: Self.macOSOffset,
        candidateLength: Self.macOSSize + Self.freeLength,
        planOffset: Self.freeOffset,
        planLength: Self.freeLength,
        trailingRecords: [
          ("event", ["name": "apfs_preparation_started"]),
          (
            "checkpoint",
            [
              "identifier": "apfs-target-prepared",
              "phase": "apfs_preparation",
              "evidence_digest": SHA256Digest(hashing: wrongOffsetTarget).rawValue,
            ]
          ),
        ]
      )
      XCTAssertNil(
        RemovalInterruptedStub.parse(transcript: wrongOffsetJournal.data, target: wrongOffsetTarget)
      )
    }

    func testRevalidatesBareStubEvidenceAndActivePrepAfterStartupSelection() throws {
      let snapshot = makeBareStubSnapshot()
      let built = makeJournal(
        candidateKind: "free",
        sourceIdentifier: "disk0s2",
        candidateOffset: Self.freeOffset,
        candidateLength: Self.freeLength,
        planOffset: Self.freeOffset,
        planLength: Self.freeLength,
        trailingRecords: [("event", ["name": "apfs_preparation_started"])]
      )
      let record = try XCTUnwrap(RemovalInterruptedStub.parse(transcript: built.data))

      // 1. File written during setMacOSStartup -> caught before deleteContainer!
      let disksMutatedDuringStartup = BareStubTestDisks(
        snapshot: snapshot,
        bareStubEvidence: RemovalBareStubEvidence(
          unexpectedEntries: [], interruptedStubs: [record]),
        startupState: .other("Omarchy")
      )
      disksMutatedDuringStartup.onSetMacOSStartup = {
        disksMutatedDuringStartup.bareStubEvidence = RemovalBareStubEvidence(
          unexpectedEntries: ["secret.txt"], interruptedStubs: [record])
      }
      let plan1 = try OmarchyRemovalPlan(disks: disksMutatedDuringStartup)
      let auth = try MachineOwnerAuthorization(username: "owner", password: Data("pw".utf8))
      XCTAssertThrowsError(
        try OmarchyRemovalExecutor(disks: disksMutatedDuringStartup).execute(
          plan1, authorization: auth
        ) { _ in }
      ) { error in
        XCTAssertTrue(error.localizedDescription.contains("changed since you reviewed it"))
      }
      XCTAssertTrue(disksMutatedDuringStartup.deletedContainers.isEmpty)

      // 2. addPartition starts during setMacOSStartup -> caught before deleteContainer!
      let disksBusyDuringStartup = BareStubTestDisks(
        snapshot: snapshot,
        bareStubEvidence: RemovalBareStubEvidence(
          unexpectedEntries: [], interruptedStubs: [record]),
        startupState: .other("Omarchy")
      )
      disksBusyDuringStartup.onSetMacOSStartup = {
        disksBusyDuringStartup.activePreparation = true
      }
      let plan2 = try OmarchyRemovalPlan(disks: disksBusyDuringStartup)
      XCTAssertThrowsError(
        try OmarchyRemovalExecutor(disks: disksBusyDuringStartup).execute(
          plan2, authorization: auth
        ) { _ in }
      ) { error in
        XCTAssertTrue(error.localizedDescription.contains("disk resize"))
      }
      XCTAssertTrue(disksBusyDuringStartup.deletedContainers.isEmpty)

      // 3. Volume changes INSIDE the record("removing-...") callback -> caught AFTER record
      //    and BEFORE deleteBareStubContainer, leaving zero deletions and nothingDeleted=true!
      let disksMutatedDuringRecord = BareStubTestDisks(
        snapshot: snapshot,
        bareStubEvidence: RemovalBareStubEvidence(
          unexpectedEntries: [], interruptedStubs: [record])
      )
      let plan3 = try OmarchyRemovalPlan(disks: disksMutatedDuringRecord)
      XCTAssertThrowsError(
        try OmarchyRemovalExecutor(disks: disksMutatedDuringRecord).execute(
          plan3, authorization: nil
        ) { phase in
          if phase.hasPrefix("removing-") {
            disksMutatedDuringRecord.bareStubEvidence = RemovalBareStubEvidence(
              unexpectedEntries: ["late-file.txt"], interruptedStubs: [record])
          }
        }
      ) { error in
        let failure = error as? RemovalFailure
        XCTAssertEqual(failure?.nothingDeleted, true)
        XCTAssertTrue(error.localizedDescription.contains("changed since you reviewed it"))
      }
      XCTAssertEqual(disksMutatedDuringRecord.unmountedBareStubs, [Self.stubUUID])
      XCTAssertTrue(disksMutatedDuringRecord.deletedContainers.isEmpty)
    }

    func testRemovalFileTreeBareStubRootRejectsPopulatedTrashesAndDSStoreAndTracksDigest() throws {
      let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
        "bare-stub-vol-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: dir) }

      // Empty .Trashes + valid .fseventsd/fseventsd-uuid -> accepted.
      try FileManager.default.createDirectory(
        at: dir.appendingPathComponent(".fseventsd"), withIntermediateDirectories: true)
      let fseventsUUIDURL = dir.appendingPathComponent(".fseventsd/fseventsd-uuid")
      try Data("11111111-2222-3333-4444-555555555555".utf8).write(to: fseventsUUIDURL)
      let originalMtime =
        (try FileManager.default.attributesOfItem(atPath: fseventsUUIDURL.path)[.modificationDate])
        as? Date
      try FileManager.default.createDirectory(
        at: dir.appendingPathComponent(".Trashes"), withIntermediateDirectories: true)

      let fd = open(dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      XCTAssertGreaterThanOrEqual(fd, 0)
      let tree = try RemovalFileTree(descriptor: fd)
      let clean = try tree.inspectBareStubRoot(limit: 64)
      XCTAssertTrue(clean.unexpectedEntries.isEmpty)

      // Same-length, same-mtime byte mutation inside .fseventsd/fseventsd-uuid STILL changes contentDigest!
      try Data("99999999-2222-3333-4444-555555555555".utf8).write(to: fseventsUUIDURL)
      if let originalMtime {
        try FileManager.default.setAttributes(
          [.modificationDate: originalMtime], ofItemAtPath: fseventsUUIDURL.path)
      }
      let updated = try tree.inspectBareStubRoot(limit: 64)
      XCTAssertTrue(updated.unexpectedEntries.isEmpty)
      XCTAssertNotEqual(clean.contentDigest, updated.contentDigest)

      // File inside .Trashes -> rejected!
      try Data("user trash".utf8).write(to: dir.appendingPathComponent(".Trashes/important.doc"))
      let withTrashFile = try tree.inspectBareStubRoot(limit: 64)
      XCTAssertEqual(withTrashFile.unexpectedEntries, [".Trashes/important.doc"])
      try FileManager.default.removeItem(at: dir.appendingPathComponent(".Trashes/important.doc"))

      // .DS_Store -> rejected!
      try Data("finder".utf8).write(to: dir.appendingPathComponent(".DS_Store"))
      let withDSStore = try tree.inspectBareStubRoot(limit: 64)
      XCTAssertEqual(withDSStore.unexpectedEntries, [".DS_Store"])
      try FileManager.default.removeItem(at: dir.appendingPathComponent(".DS_Store"))

      // Unexpected file inside .fseventsd -> rejected!
      try Data("hidden".utf8).write(to: dir.appendingPathComponent(".fseventsd/secret.txt"))
      let withBadFSEvent = try tree.inspectBareStubRoot(limit: 64)
      XCTAssertEqual(withBadFSEvent.unexpectedEntries, [".fseventsd/secret.txt"])
    }

    func testMacRemovalDiskOperatorBareStubGuardsRejectRemountMalformedStoreRolesAndExtraVolume()
      throws
    {
      let stubPart = RemovalPartition(
        identifier: "disk0s4",
        uuid: Self.stubUUID,
        type: "Apple_APFS",
        offset: Self.freeOffset,
        size: Self.stubSize,
        name: ""
      )
      let bareVolume = RemovalVolume(
        uuid: Self.stubVolumeUUID,
        name: "Omarchy",
        roles: [],
        group: nil,
        identifier: "disk4s1"
      )
      let bareStub = RemovalBareStub(
        name: "Omarchy",
        stub: stubPart,
        volume: bareVolume
      )

      func plistData(_ object: [String: Any]) -> Data {
        try! PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0)
      }

      func makeOperator(
        apfsListContainers: [[String: Any]],
        volumeInfo: [String: Any],
        snapshotsPlist: [String: Any]? = ["Snapshots": [[String: Any]]()],
        failSnapshots: Bool = false,
        onDelete: @escaping @Sendable () -> Void = {}
      ) -> MacRemovalDiskOperator {
        let stubInfoData = plistData([
          "DeviceIdentifier": "disk0s4",
          "DiskUUID": Self.stubUUID,
          "Content": "Apple_APFS",
          "ParentWholeDisk": "disk0",
          "PartitionMapPartitionOffset": Int64(Self.freeOffset),
          "Size": Int64(Self.stubSize),
        ])
        let apfsListData = plistData(["Containers": apfsListContainers])
        let volInfoData = plistData(volumeInfo)
        let snapshotsData = snapshotsPlist.map(plistData)
        struct QuietSafetyProbe: RemovalHostSafetyProbing {
          func hasActiveResizeProcess() -> Bool { false }
          func hasActiveAPFSPreparationProcess() -> Bool { false }
          func requireRebootBeforeTrappedSpaceRecovery(
            for geometry: TrappedSpaceGeometry, allowRecordingObservation: Bool
          ) throws {}
          func clearTrappedObservation() throws {}
          func recordInterruptedTightNotch(_ checkpoint: InterruptedTightNotchCheckpoint) throws {}
          func clearInterruptedTightNotch() throws {}
          func interruptedTightNotchState(
            macOS: RemovalPartition, target: UInt64, in snapshot: RemovalSnapshot
          ) -> InterruptedTightNotchMatchState { .absent }
        }
        var op = MacRemovalDiskOperator()
        op.safetyProbe = QuietSafetyProbe()
        op.commands = { args in
          if args == ["info", "-plist", "disk0s4"] {
            return stubInfoData
          }
          if args == ["apfs", "list", "-plist"] {
            return apfsListData
          }
          if args == ["info", "-plist", "disk4s1"] {
            return volInfoData
          }
          if args == ["apfs", "listSnapshots", "disk4s1", "-plist"] {
            if failSnapshots {
              throw RemovalFailure(message: "listSnapshots failed")
            }
            guard let snapshotsData else {
              throw RemovalFailure(message: "missing snapshots plist")
            }
            return snapshotsData
          }
          if args == ["apfs", "deleteContainer", "disk0s4"] {
            onDelete()
            return Data()
          }
          throw RemovalFailure(
            message: "unexpected diskutil command: \(args.joined(separator: " "))")
        }
        return op
      }

      let cleanAPFSContainer: [String: Any] = [
        "APFSContainerUUID": Self.stubContainerUUID,
        "PhysicalStores": [["DeviceIdentifier": "disk0s4"]],
        // Deliberately omit MountPoint on apfs list (matching real macOS hardware fixtures).
        "Volumes": [
          [
            "APFSVolumeUUID": Self.stubVolumeUUID,
            "DeviceIdentifier": "disk4s1",
            "Name": "Omarchy",
            "Roles": [String](),
          ]
        ],
      ]
      let unmountedVolInfo: [String: Any] = [
        "DeviceIdentifier": "disk4s1",
        "DiskUUID": Self.stubVolumeUUID,
        "VolumeName": "Omarchy",
        "MountPoint": "",
        "WritableVolume": false,
        "APFSPhysicalStores": [["APFSPhysicalStore": "disk0s4"]],
      ]

      // 1. Clean unmounted single-volume bare stub -> allowed and executes deleteContainer.
      final class DeleteCounter: @unchecked Sendable { var count = 0 }
      let counter = DeleteCounter()
      let cleanOp = makeOperator(
        apfsListContainers: [cleanAPFSContainer],
        volumeInfo: unmountedVolInfo,
        onDelete: { counter.count += 1 }
      )
      try cleanOp.deleteBareStubContainer(bareStub, disk: "disk0")
      XCTAssertEqual(counter.count, 1)

      // 2. Remounted volume (apfs list omits MountPoint, diskutil info reports MountPoint) -> REFUSES!
      var remountedInfo = unmountedVolInfo
      remountedInfo["MountPoint"] = "/Volumes/Omarchy"
      remountedInfo["WritableVolume"] = true
      let remountCounter = DeleteCounter()
      let remountOp = makeOperator(
        apfsListContainers: [cleanAPFSContainer],
        volumeInfo: remountedInfo,
        onDelete: { remountCounter.count += 1 }
      )
      XCTAssertThrowsError(try remountOp.deleteBareStubContainer(bareStub, disk: "disk0")) {
        error in
        XCTAssertTrue(error.localizedDescription.contains("remounted"))
      }
      XCTAssertEqual(remountCounter.count, 0)

      // 2b. Unexpected remount during bareStubEvidence(..., requireUnmounted: true) -> REFUSES!
      XCTAssertThrowsError(
        try remountOp.bareStubEvidence(for: bareStub, disk: "disk0", requireUnmounted: true)
      ) { error in
        XCTAssertTrue(error.localizedDescription.contains("remounted"))
      }

      // 3. Missing MountPoint key in diskutil info -> fails closed and REFUSES!
      var missingMountPointInfo = unmountedVolInfo
      missingMountPointInfo.removeValue(forKey: "MountPoint")
      let missingMPCounter = DeleteCounter()
      let missingMPOp = makeOperator(
        apfsListContainers: [cleanAPFSContainer],
        volumeInfo: missingMountPointInfo,
        onDelete: { missingMPCounter.count += 1 }
      )
      XCTAssertThrowsError(try missingMPOp.deleteBareStubContainer(bareStub, disk: "disk0"))
      XCTAssertEqual(missingMPCounter.count, 0)

      // 4. Malformed extra PhysicalStores entry -> fails closed and REFUSES!
      var malformedStoresContainer = cleanAPFSContainer
      malformedStoresContainer["PhysicalStores"] = [["DeviceIdentifier": "disk0s4"], [:]]
      let malformedCounter = DeleteCounter()
      let malformedOp = makeOperator(
        apfsListContainers: [malformedStoresContainer],
        volumeInfo: unmountedVolInfo,
        onDelete: { malformedCounter.count += 1 }
      )
      XCTAssertThrowsError(try malformedOp.deleteBareStubContainer(bareStub, disk: "disk0"))
      XCTAssertEqual(malformedCounter.count, 0)

      // 5. Non-empty Roles on the volume (e.g. System role added) -> REFUSES!
      var systemRoleContainer = cleanAPFSContainer
      systemRoleContainer["Volumes"] = [
        [
          "APFSVolumeUUID": Self.stubVolumeUUID,
          "DeviceIdentifier": "disk4s1",
          "Name": "Omarchy",
          "Roles": ["System"],
        ]
      ]
      let roleCounter = DeleteCounter()
      let roleOp = makeOperator(
        apfsListContainers: [systemRoleContainer],
        volumeInfo: unmountedVolInfo,
        onDelete: { roleCounter.count += 1 }
      )
      XCTAssertThrowsError(try roleOp.deleteBareStubContainer(bareStub, disk: "disk0"))
      XCTAssertEqual(roleCounter.count, 0)

      // 6. Second volume added to container -> REFUSES!
      var extraVolContainer = cleanAPFSContainer
      extraVolContainer["Volumes"] = [
        [
          "APFSVolumeUUID": Self.stubVolumeUUID,
          "DeviceIdentifier": "disk4s1",
          "Name": "Omarchy",
          "Roles": [String](),
        ],
        [
          "APFSVolumeUUID": "99999999-9999-4999-8999-999999999998",
          "DeviceIdentifier": "disk4s2",
          "Name": "Data",
          "Roles": ["Data"],
        ],
      ]
      let extraVolCounter = DeleteCounter()
      let extraVolOp = makeOperator(
        apfsListContainers: [extraVolContainer],
        volumeInfo: unmountedVolInfo,
        onDelete: { extraVolCounter.count += 1 }
      )
      XCTAssertThrowsError(try extraVolOp.deleteBareStubContainer(bareStub, disk: "disk0"))
      XCTAssertEqual(extraVolCounter.count, 0)

      // 7. Retained APFS snapshot on the bare-stub volume -> BOTH review (bareStubEvidence)
      //    and final deletion (deleteBareStubContainer) REFUSE with zero deletions!
      let snapshotPresentPlist: [String: Any] = [
        "Snapshots": [
          [
            "SnapshotName": "com.apple.TimeMachine.2026-12-16-120000.local",
            "SnapshotUUID": "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE",
          ]
        ]
      ]
      let snapCounter = DeleteCounter()
      let mountedDir = FileManager.default.temporaryDirectory.appendingPathComponent(
        "bare-stub-snap-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: mountedDir, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: mountedDir) }

      var mountedSnapInfo = unmountedVolInfo
      mountedSnapInfo["MountPoint"] = mountedDir.path
      var snapReviewOp = makeOperator(
        apfsListContainers: [cleanAPFSContainer],
        volumeInfo: mountedSnapInfo,
        snapshotsPlist: snapshotPresentPlist,
        onDelete: { snapCounter.count += 1 }
      )
      snapReviewOp.openTree = { path, _ in
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        return try RemovalFileTree(descriptor: fd)
      }
      XCTAssertThrowsError(try snapReviewOp.bareStubEvidence(for: bareStub, disk: "disk0")) {
        error in
        XCTAssertTrue(error.localizedDescription.contains("APFS snapshot"))
      }

      let snapDeleteOp = makeOperator(
        apfsListContainers: [cleanAPFSContainer],
        volumeInfo: unmountedVolInfo,
        snapshotsPlist: snapshotPresentPlist,
        onDelete: { snapCounter.count += 1 }
      )
      XCTAssertThrowsError(try snapDeleteOp.deleteBareStubContainer(bareStub, disk: "disk0")) {
        error in
        XCTAssertTrue(error.localizedDescription.contains("APFS snapshot"))
      }
      XCTAssertEqual(snapCounter.count, 0)

      // 8. Snapshot enumeration error or malformed snapshot plist -> fails closed and REFUSES!
      let snapErrCounter = DeleteCounter()
      let snapErrOp = makeOperator(
        apfsListContainers: [cleanAPFSContainer],
        volumeInfo: unmountedVolInfo,
        failSnapshots: true,
        onDelete: { snapErrCounter.count += 1 }
      )
      XCTAssertThrowsError(try snapErrOp.deleteBareStubContainer(bareStub, disk: "disk0")) {
        error in
        XCTAssertTrue(error.localizedDescription.contains("APFS snapshots"))
      }
      XCTAssertEqual(snapErrCounter.count, 0)

      let snapMalformedCounter = DeleteCounter()
      let snapMalformedOp = makeOperator(
        apfsListContainers: [cleanAPFSContainer],
        volumeInfo: unmountedVolInfo,
        snapshotsPlist: ["Unexpected": true],
        onDelete: { snapMalformedCounter.count += 1 }
      )
      XCTAssertThrowsError(try snapMalformedOp.deleteBareStubContainer(bareStub, disk: "disk0"))
      XCTAssertEqual(snapMalformedCounter.count, 0)

      // 9. Stateful remount DURING listSnapshots (starts unmounted, becomes mounted + writable
      //    while listSnapshots returns empty Snapshots) -> caught by final info check, 0 deletions!
      final class RemountRaceState: @unchecked Sendable {
        var remountedDuringSnapshots = false
        var deleteCalls = 0
      }
      let raceState = RemountRaceState()
      let stubInfoBytes = plistData([
        "DeviceIdentifier": "disk0s4",
        "DiskUUID": Self.stubUUID,
        "Content": "Apple_APFS",
        "ParentWholeDisk": "disk0",
        "PartitionMapPartitionOffset": Int64(Self.freeOffset),
        "Size": Int64(Self.stubSize),
      ])
      let apfsListBytes = plistData(["Containers": [cleanAPFSContainer]])
      let unmountedVolBytes = plistData(unmountedVolInfo)
      let remountedVolBytes = plistData(remountedInfo)
      let emptySnapshotsBytes = plistData(["Snapshots": [[String: Any]]()])

      struct RaceQuietSafetyProbe: RemovalHostSafetyProbing {
        func hasActiveResizeProcess() -> Bool { false }
        func hasActiveAPFSPreparationProcess() -> Bool { false }
        func requireRebootBeforeTrappedSpaceRecovery(
          for geometry: TrappedSpaceGeometry, allowRecordingObservation: Bool
        ) throws {}
        func clearTrappedObservation() throws {}
        func recordInterruptedTightNotch(_ checkpoint: InterruptedTightNotchCheckpoint) throws {}
        func clearInterruptedTightNotch() throws {}
        func interruptedTightNotchState(
          macOS: RemovalPartition, target: UInt64, in snapshot: RemovalSnapshot
        ) -> InterruptedTightNotchMatchState { .absent }
      }
      var raceOp = MacRemovalDiskOperator()
      raceOp.safetyProbe = RaceQuietSafetyProbe()
      raceOp.commands = { args in
        if args == ["info", "-plist", "disk0s4"] {
          return stubInfoBytes
        }
        if args == ["apfs", "list", "-plist"] {
          return apfsListBytes
        }
        if args == ["apfs", "listSnapshots", "disk4s1", "-plist"] {
          raceState.remountedDuringSnapshots = true
          return emptySnapshotsBytes
        }
        if args == ["info", "-plist", "disk4s1"] {
          return raceState.remountedDuringSnapshots ? remountedVolBytes : unmountedVolBytes
        }
        if args == ["apfs", "deleteContainer", "disk0s4"] {
          raceState.deleteCalls += 1
          return Data()
        }
        throw RemovalFailure(
          message: "unexpected diskutil command: \(args.joined(separator: " "))")
      }
      XCTAssertThrowsError(try raceOp.deleteBareStubContainer(bareStub, disk: "disk0")) { error in
        XCTAssertTrue(error.localizedDescription.contains("remounted"))
      }
      XCTAssertTrue(raceState.remountedDuringSnapshots)
      XCTAssertEqual(raceState.deleteCalls, 0)
    }

    // MARK: - Helpers

    private func makeBareStubSnapshot(
      stubSize: UInt64 = stubSize,
      volumeName: String = "Omarchy"
    ) -> RemovalSnapshot {
      RemovalSnapshot(
        disk: "disk0",
        devicePath: "IODeviceTree:/arm-io/ans",
        diskSize: Self.diskSize,
        macOSStoreUUID: Self.macOSStoreUUID,
        macOSContainerUUID: Self.macOSContainerUUID,
        partitions: [
          RemovalPartition(
            identifier: "disk0s1", uuid: Self.iscUUID, type: "Apple_APFS_ISC",
            offset: Self.iscOffset, size: Self.iscSize, name: ""),
          RemovalPartition(
            identifier: "disk0s2", uuid: Self.macOSStoreUUID, type: "Apple_APFS",
            offset: Self.macOSOffset, size: Self.macOSSize, name: ""),
          RemovalPartition(
            identifier: "disk0s4", uuid: Self.stubUUID, type: "Apple_APFS",
            offset: Self.freeOffset, size: stubSize, name: ""),
          RemovalPartition(
            identifier: "disk0s3", uuid: Self.recoveryUUID, type: "Apple_APFS_Recovery",
            offset: Self.recoveryOffset, size: Self.recoverySize, name: ""),
        ],
        containers: [
          RemovalContainer(
            uuid: Self.macOSContainerUUID,
            storeUUID: Self.macOSStoreUUID,
            volumes: [
              RemovalVolume(
                uuid: "88888888-8888-4888-8888-888888888888", name: "Macintosh HD",
                roles: ["System"], group: "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA",
                identifier: "disk3s1s1")
            ]
          ),
          RemovalContainer(
            uuid: Self.stubContainerUUID,
            storeUUID: Self.stubUUID,
            volumes: [
              RemovalVolume(
                uuid: Self.stubVolumeUUID, name: volumeName, roles: [], group: nil,
                identifier: "disk4s1")
            ]
          ),
        ],
        macOSContainerCeiling: Self.macOSSize
      )
    }

    private func makeJournal(
      candidateKind: String,
      sourceIdentifier: String,
      candidateOffset: UInt64,
      candidateLength: UInt64,
      planOffset: UInt64,
      planLength: UInt64,
      candidateIdentityDigest: String? = nil,
      trailingRecords: [(String, [String: Any])]
    ) -> (data: Data, planDigest: String) {
      let minContainer: UInt64 = candidateKind == "resize" ? 100_000_000_000 : 0
      let candidate = EngineInstallCandidate(
        kind: candidateKind,
        sourceIdentifier: sourceIdentifier,
        offsetBytes: candidateOffset,
        lengthBytes: candidateLength,
        minimumInstallBytes: 32_000_000_000,
        minimumContainerBytes: minContainer,
        identityDigest: candidateIdentityDigest,
        recommendedInstallBytes: nil,
        recommendedContainerBytes: nil
      )
      let rawInventory = EngineInventoryMessage(
        layoutDigest: "",
        systemStoreIdentifier: "disk0",
        candidates: [candidate]
      )
      let layoutDigest = rawInventory.computedLayoutDigest
      let shaZero = "sha256:" + String(repeating: "0", count: 64)
      let rawPlan = EnginePlanMessage(
        planDigest: "",
        deviceIdentifier: "apple,j613",
        storeIdentifier: "disk0",
        layoutDigest: layoutDigest,
        candidateKind: candidateKind,
        sourceIdentifier: sourceIdentifier,
        offsetBytes: planOffset,
        lengthBytes: planLength,
        engineVersion: "v0.9.2-omarchy.20261216.0123456789ab",
        engineDigest: shaZero,
        metadataDigest: shaZero,
        payloadDigest: shaZero,
        repairManifestDigest: nil,
        requiredHumanSteps: ["Restart into Recovery"]
      )
      let planDigest = rawPlan.computedPlanDigest

      var candidateDict: [String: Any] = [
        "kind": candidateKind,
        "source_identifier": sourceIdentifier,
        "offset_bytes": candidateOffset,
        "length_bytes": candidateLength,
        "minimum_install_bytes": 32_000_000_000,
        "minimum_container_bytes": minContainer,
      ]
      if let candidateIdentityDigest {
        candidateDict["identity_digest"] = candidateIdentityDigest
      }
      var lines: [String] = [
        Self.jsonLine([
          "schema_version": 1,
          "sequence": 1,
          "type": "inspection",
          "payload": [
            "device_identifier": "apple,j613",
            "support": "supported",
          ],
        ]),
        Self.jsonLine([
          "schema_version": 1,
          "sequence": 2,
          "type": "inventory",
          "payload": [
            "layout_digest": layoutDigest,
            "system_store_identifier": "disk0",
            "candidates": [candidateDict],
          ],
        ]),
        Self.jsonLine([
          "schema_version": 1,
          "sequence": 3,
          "type": "plan",
          "payload": [
            "plan_digest": planDigest,
            "device_identifier": "apple,j613",
            "store_identifier": "disk0",
            "layout_digest": layoutDigest,
            "candidate_kind": candidateKind,
            "source_identifier": sourceIdentifier,
            "offset_bytes": planOffset,
            "length_bytes": planLength,
            "engine_version": "v0.9.2-omarchy.20261216.0123456789ab",
            "engine_digest": shaZero,
            "metadata_digest": shaZero,
            "payload_digest": shaZero,
            "required_human_steps": ["Restart into Recovery"],
          ],
        ]),
      ]
      for (idx, (type, payload)) in trailingRecords.enumerated() {
        var fullPayload = payload
        fullPayload["plan_digest"] = planDigest
        lines.append(
          Self.jsonLine([
            "schema_version": 1,
            "sequence": 4 + idx,
            "type": type,
            "payload": fullPayload,
          ])
        )
      }
      let data = Data((lines.joined(separator: "\n") + "\n").utf8)
      return (data, planDigest)
    }

    private static func jsonLine(_ object: [String: Any]) -> String {
      let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
      return String(decoding: data, as: UTF8.self)
    }
  }

  private final class BareStubTestDisks: RemovalDiskOperating, @unchecked Sendable {
    var currentSnapshot: RemovalSnapshot
    var bareStubEvidence: RemovalBareStubEvidence
    var activePreparation: Bool
    var failDeleteWithBusy: Bool
    var startupState: RemovalStartup
    var onSetMacOSStartup: (() -> Void)?
    var unmountedBareStubs = [String]()
    var deletedContainers = [String]()
    var growCalls = 0

    init(
      snapshot: RemovalSnapshot,
      bareStubEvidence: RemovalBareStubEvidence,
      activePreparation: Bool = false,
      failDeleteWithBusy: Bool = false,
      startupState: RemovalStartup = .macOS
    ) {
      self.currentSnapshot = snapshot
      self.bareStubEvidence = bareStubEvidence
      self.activePreparation = activePreparation
      self.failDeleteWithBusy = failDeleteWithBusy
      self.startupState = startupState
    }

    func hasActiveResizeProcess() -> Bool { false }
    func hasActiveAPFSPreparationProcess() -> Bool { activePreparation }

    func snapshot() throws -> RemovalSnapshot { currentSnapshot }

    func evidence(for installation: RemovalInstallation, disk: String) throws -> RemovalEvidence {
      _ = (installation, disk)
      throw RemovalFailure(message: "unused")
    }

    func bareStubEvidence(for bareStub: RemovalBareStub, disk: String) throws
      -> RemovalBareStubEvidence
    {
      _ = (bareStub, disk)
      return bareStubEvidence
    }

    func startup(_ snapshot: RemovalSnapshot) throws -> RemovalStartup {
      _ = snapshot
      return startupState
    }

    func setMacOSStartup(
      _ snapshot: RemovalSnapshot, nextOnly: Bool, authorization: MachineOwnerAuthorization
    ) throws {
      _ = (snapshot, nextOnly, authorization)
      startupState = .macOS
      onSetMacOSStartup?()
    }

    func growLimit(_ macOS: RemovalPartition, disk: String) throws -> UInt64 {
      _ = (macOS, disk)
      let sorted = currentSnapshot.partitions.sorted { $0.offset < $1.offset }
      return sorted.last!.offset - macOS.offset
    }

    func unmountBareStubVolume(_ bareStub: RemovalBareStub, disk: String) throws {
      _ = disk
      unmountedBareStubs.append(bareStub.stub.uuid)
    }

    func deleteContainer(_ stub: RemovalPartition, disk: String) throws {
      _ = disk
      if failDeleteWithBusy {
        throw RemovalFailure(message: "Resource busy")
      }
      deletedContainers.append(stub.uuid)
      currentSnapshot.partitions.removeAll { $0.uuid == stub.uuid }
      currentSnapshot.containers.removeAll { $0.storeUUID == stub.uuid }
    }

    func erasePartition(_ partition: RemovalPartition, disk: String) throws {
      _ = (partition, disk)
      throw RemovalFailure(message: "unused")
    }

    func growContainer(
      _ macOS: RemovalPartition, expectedContainerUUID: String, expectedCeiling: UInt64?,
      disk: String
    ) throws {
      _ = (expectedContainerUUID, expectedCeiling, disk)
      growCalls += 1
      let sorted = currentSnapshot.partitions.sorted { $0.offset < $1.offset }
      let target = sorted.last!.offset - macOS.offset
      if let idx = currentSnapshot.partitions.firstIndex(where: { $0.uuid == macOS.uuid }) {
        currentSnapshot.partitions[idx].size = target
      }
      currentSnapshot.macOSContainerCeiling = target
    }
  }
#endif
