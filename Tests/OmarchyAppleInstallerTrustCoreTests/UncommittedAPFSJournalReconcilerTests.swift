#if os(macOS)
  import CryptoKit
  import Darwin
  import Foundation
  import XCTest

  @testable import OmarchyAppleInstallerTrustCore

  final class UncommittedAPFSJournalReconcilerTests: XCTestCase {
    private static let bindingHex = String(repeating: "b", count: 64)
    private static let bindingDigest = "sha256:\(bindingHex)"
    private static let deviceIdentifier = "apple,j414s"
    private static let storeIdentifier = "disk0"
    private static let macOSStoreUUID = "C499AF12-CCFF-4D81-8B31-744089648115"
    private static let macOSContainerUUID = "B3A8CB72-05AF-4943-8488-FFC4E52866C2"
    private static let iscUUID = "11111111-1111-1111-1111-111111111111"
    private static let recoveryUUID = "22222222-2222-2222-2222-222222222222"

    // Exact geometry modeled after #199: 251 GB internal disk, 245.1 GB macOS APFS
    // partition with CapacityCeiling == size, 80 GB requested shrink slice at the end.
    private static let diskSize: UInt64 = 251_000_193_024
    private static let iscOffset: UInt64 = 24_576
    private static let iscSize: UInt64 = 524_288_000
    private static let macOSOffset: UInt64 = 524_312_576
    private static let macOSSize: UInt64 = 245_107_195_904
    private static let recoveryOffset: UInt64 = macOSOffset + macOSSize
    private static let recoverySize: UInt64 = 5_368_684_544
    private static let resizeLength: UInt64 = 80_000_000_000
    private static let resizeOffset: UInt64 = macOSOffset + macOSSize - resizeLength

    func testReconcilesResizeJournalWithPerformanceCompanionWhenDiskMatchesGeometry() throws {
      let root = try makeWorkingDirectory()
      defer { try? FileManager.default.removeItem(at: root) }

      let built = makeValidResizeJournal()
      let journalURL = try writeJournal(built.data, in: root)
      let perfURL = URL(
        fileURLWithPath: journalURL.path
          + UncommittedAPFSJournalReconciler.performanceCompanionSuffix)
      try Data("{\"stage\":\"prepare_target\",\"status\":\"failed\"}\n".utf8).write(to: perfURL)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: perfURL.path)

      let disks = ReconcilerTestDisks(snapshotValue: makeUntouchedResizeSnapshot())
      let package = makePackage(in: root, planDigest: built.planDigest)

      let outcome = try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
        package: package,
        workingDirectory: root,
        disks: disks
      )

      XCTAssertEqual(outcome, .reconciled)
      XCTAssertFalse(FileManager.default.fileExists(atPath: journalURL.path))
      XCTAssertFalse(FileManager.default.fileExists(atPath: perfURL.path))
      let retiredDir = root.appendingPathComponent("retired-execution-journals", isDirectory: true)
      let retiredFolders = try FileManager.default.contentsOfDirectory(
        at: retiredDir, includingPropertiesForKeys: nil)
      XCTAssertEqual(retiredFolders.count, 1)
      let archivedJournal = retiredFolders[0].appendingPathComponent("\(Self.bindingHex).jsonl")
      let archivedPerf = retiredFolders[0].appendingPathComponent(
        "\(Self.bindingHex).jsonl.performance.jsonl")
      XCTAssertTrue(FileManager.default.fileExists(atPath: archivedJournal.path))
      XCTAssertTrue(FileManager.default.fileExists(atPath: archivedPerf.path))
    }

    func testReconcilesFreeSpaceJournalAtExactOffsetAndRejectsShiftedOffset() throws {
      let shrunkMacOSSize = Self.macOSSize - Self.resizeLength
      let exactFreeOffset = Self.macOSOffset + shrunkMacOSSize
      let freeSnapshot = RemovalSnapshot(
        disk: Self.storeIdentifier,
        devicePath: "/dev/\(Self.storeIdentifier)",
        diskSize: Self.diskSize,
        macOSStoreUUID: Self.macOSStoreUUID,
        macOSContainerUUID: Self.macOSContainerUUID,
        partitions: [
          RemovalPartition(
            identifier: "disk0s1", uuid: Self.iscUUID, type: "Apple_APFS_ISC",
            offset: Self.iscOffset, size: Self.iscSize, name: ""),
          RemovalPartition(
            identifier: "disk0s2", uuid: Self.macOSStoreUUID, type: "Apple_APFS",
            offset: Self.macOSOffset, size: shrunkMacOSSize, name: ""),
          RemovalPartition(
            identifier: "disk0s3", uuid: Self.recoveryUUID, type: "Apple_APFS_Recovery",
            offset: Self.recoveryOffset, size: Self.recoverySize, name: ""),
        ],
        containers: [
          RemovalContainer(
            uuid: Self.macOSContainerUUID,
            storeUUID: Self.macOSStoreUUID,
            volumes: [
              RemovalVolume(uuid: UUID().uuidString, name: "Macintosh HD", roles: ["System"])
            ]
          )
        ],
        macOSContainerCeiling: shrunkMacOSSize
      )

      // 1. Exact free-extent start offset reconciles.
      do {
        let root = try makeWorkingDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let built = makeValidJournal(
          candidateKind: "free",
          sourceIdentifier: "disk0s2",
          candidateOffset: exactFreeOffset,
          candidateLength: Self.resizeLength,
          planOffset: exactFreeOffset,
          planLength: Self.resizeLength
        )
        let journalURL = try writeJournal(built.data, in: root)
        let outcome = try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
          package: makePackage(in: root, planDigest: built.planDigest),
          workingDirectory: root,
          disks: ReconcilerTestDisks(snapshotValue: freeSnapshot)
        )
        XCTAssertEqual(outcome, .reconciled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journalURL.path))
      }

      // 2. Plan offset shifted past macOS.end (contained in gap, not exact start) fails closed.
      do {
        let root = try makeWorkingDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let shiftedOffset = exactFreeOffset + (1 << 20)
        let shiftedLength = Self.resizeLength - (1 << 20)
        let built = makeValidJournal(
          candidateKind: "free",
          sourceIdentifier: "disk0s2",
          candidateOffset: shiftedOffset,
          candidateLength: shiftedLength,
          planOffset: shiftedOffset,
          planLength: shiftedLength
        )
        let journalURL = try writeJournal(built.data, in: root)
        let outcome = try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
          package: makePackage(in: root, planDigest: built.planDigest),
          workingDirectory: root,
          disks: ReconcilerTestDisks(snapshotValue: freeSnapshot)
        )
        XCTAssertEqual(outcome, .leftInPlace)
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
      }
    }

    func testReturnsNotApplicableWhenJournalDoesNotExist() throws {
      let root = try makeWorkingDirectory()
      defer { try? FileManager.default.removeItem(at: root) }

      let built = makeValidResizeJournal()
      let outcome = try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
        package: makePackage(in: root, planDigest: built.planDigest),
        workingDirectory: root,
        disks: ReconcilerTestDisks(snapshotValue: nil)
      )
      XCTAssertEqual(outcome, .notApplicable)
    }

    func testLeavesJournalInPlaceWhenActiveResizeIsRunningBeforeOrAfterSnapshot() throws {
      // 1. Active before snapshot.
      do {
        let root = try makeWorkingDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let built = makeValidResizeJournal()
        let journalURL = try writeJournal(built.data, in: root)
        let disks = ReconcilerTestDisks(
          activeResizeSequence: [true],
          snapshotValue: makeUntouchedResizeSnapshot()
        )
        let outcome = try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
          package: makePackage(in: root, planDigest: built.planDigest),
          workingDirectory: root,
          disks: disks
        )
        XCTAssertEqual(outcome, .leftInPlace)
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
      }

      // 2. Clear before snapshot, becomes active by post-snapshot recheck.
      do {
        let root = try makeWorkingDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let built = makeValidResizeJournal()
        let journalURL = try writeJournal(built.data, in: root)
        let disks = ReconcilerTestDisks(
          activeResizeSequence: [false, true],
          snapshotValue: makeUntouchedResizeSnapshot()
        )
        let outcome = try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
          package: makePackage(in: root, planDigest: built.planDigest),
          workingDirectory: root,
          disks: disks
        )
        XCTAssertEqual(outcome, .leftInPlace)
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
      }
    }

    func testLeavesJournalInPlaceWhenContainerHasTrappedSpaceOrNilCeiling() throws {
      for ceiling in [Self.macOSSize - (2 << 30), nil] as [UInt64?] {
        let root = try makeWorkingDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let built = makeValidResizeJournal()
        let journalURL = try writeJournal(built.data, in: root)
        var snapshot = makeUntouchedResizeSnapshot()
        snapshot.macOSContainerCeiling = ceiling
        let disks = ReconcilerTestDisks(snapshotValue: snapshot)

        let outcome = try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
          package: makePackage(in: root, planDigest: built.planDigest),
          workingDirectory: root,
          disks: disks
        )

        XCTAssertEqual(outcome, .leftInPlace)
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
      }
    }

    func testLeavesJournalInPlaceWhenMacOSPartitionAlreadyShrank() throws {
      let root = try makeWorkingDirectory()
      defer { try? FileManager.default.removeItem(at: root) }

      let built = makeValidResizeJournal()
      let journalURL = try writeJournal(built.data, in: root)
      var snapshot = makeUntouchedResizeSnapshot()
      let shrunkSize = Self.macOSSize - Self.resizeLength
      snapshot.partitions[1].size = shrunkSize
      snapshot.macOSContainerCeiling = shrunkSize
      let disks = ReconcilerTestDisks(snapshotValue: snapshot)

      let outcome = try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
        package: makePackage(in: root, planDigest: built.planDigest),
        workingDirectory: root,
        disks: disks
      )

      XCTAssertEqual(outcome, .leftInPlace)
      XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
    }

    func testLeavesJournalInPlaceWhenExtraPartitionExists() throws {
      let root = try makeWorkingDirectory()
      defer { try? FileManager.default.removeItem(at: root) }

      let built = makeValidResizeJournal()
      let journalURL = try writeJournal(built.data, in: root)
      var snapshot = makeUntouchedResizeSnapshot()
      let shrunkSize = Self.macOSSize - 2_500_000_000
      snapshot.partitions[1].size = shrunkSize
      snapshot.macOSContainerCeiling = shrunkSize
      snapshot.partitions.insert(
        RemovalPartition(
          identifier: "disk0s4",
          uuid: UUID().uuidString,
          type: "Apple_APFS",
          offset: Self.macOSOffset + shrunkSize,
          size: 2_500_000_000,
          name: "Omarchy"
        ),
        at: 2
      )
      let disks = ReconcilerTestDisks(snapshotValue: snapshot)

      let outcome = try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
        package: makePackage(in: root, planDigest: built.planDigest),
        workingDirectory: root,
        disks: disks
      )

      XCTAssertEqual(outcome, .leftInPlace)
      XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
    }

    func testLeavesJournalInPlaceWhenTightNotchCheckpointMatchesViaProductionProbe() throws {
      // Realistic tight-notch geometry evaluated through the real
      // SystemRemovalHostSafetyProbe matcher: postNotchPartitionBytes is
      // 64 MiB (< 1 GiB) shy of Recovery, matching the live snapshot.
      let root = try makeWorkingDirectory()
      defer { try? FileManager.default.removeItem(at: root) }

      let postNotchSize = Self.macOSSize - (64 << 20)
      let checkpoint = InterruptedTightNotchCheckpoint(
        storeUUID: Self.macOSStoreUUID,
        containerUUID: Self.macOSContainerUUID,
        partitionOffset: Self.macOSOffset,
        postNotchPartitionBytes: postNotchSize,
        targetMacOSBytes: Self.macOSSize
      )
      try InstallBootSessionMarker.writeInterruptedTightNotch(checkpoint, in: root)

      var notchedSnapshot = makeUntouchedResizeSnapshot()
      notchedSnapshot.partitions[1].size = postNotchSize
      notchedSnapshot.macOSContainerCeiling = postNotchSize

      let probe = SystemRemovalHostSafetyProbe(workingDirectory: root)
      XCTAssertEqual(
        probe.interruptedTightNotchState(
          macOS: notchedSnapshot.partitions[1],
          target: Self.macOSSize,
          in: notchedSnapshot
        ),
        .matches(checkpoint)
      )

      // Construct a free-space journal matching the 64 MiB notched geometry so
      // only the production tight-notch guard blocks retirement.
      let built = makeValidJournal(
        candidateKind: "free",
        sourceIdentifier: "disk0s2",
        candidateOffset: Self.macOSOffset + postNotchSize,
        candidateLength: 64 << 20,
        planOffset: Self.macOSOffset + postNotchSize,
        planLength: 64 << 20,
        minimumInstallBytes: 32 << 20
      )
      let journalURL = try writeJournal(built.data, in: root)
      let disks = ReconcilerTestDisks(
        snapshotValue: notchedSnapshot,
        safetyProbe: probe
      )

      let outcome = try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
        package: makePackage(in: root, planDigest: built.planDigest),
        workingDirectory: root,
        disks: disks
      )

      XCTAssertEqual(outcome, .leftInPlace)
      XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))

      // Also verify an unreadable tight-notch checkpoint file fails closed.
      let unreadableRoot = try makeWorkingDirectory()
      defer { try? FileManager.default.removeItem(at: unreadableRoot) }
      let corruptFile = unreadableRoot.appendingPathComponent(
        InstallBootSessionMarker.interruptedTightNotchFileName)
      try Data("not-json".utf8).write(to: corruptFile)
      let resizeBuilt = makeValidResizeJournal()
      let resizeJournal = try writeJournal(resizeBuilt.data, in: unreadableRoot)
      let unreadableOutcome = try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
        package: makePackage(in: unreadableRoot, planDigest: resizeBuilt.planDigest),
        workingDirectory: unreadableRoot,
        disks: ReconcilerTestDisks(
          snapshotValue: makeUntouchedResizeSnapshot(),
          safetyProbe: SystemRemovalHostSafetyProbe(workingDirectory: unreadableRoot)
        )
      )
      XCTAssertEqual(unreadableOutcome, .leftInPlace)
      XCTAssertTrue(FileManager.default.fileExists(atPath: resizeJournal.path))
    }

    func testLeavesJournalInPlaceForReplaceOrRepairPlans() throws {
      let identityDigest = Self.sha256(Data("existing-install".utf8))
      let repairManifestDigest = Self.sha256(Data("repair-manifest".utf8))

      // 1. Replace or repair plans with out-of-stage apfs_preparation_started
      //    are unverifiable and fail closed at the helper boundary.
      for (kind, repairDigest) in [
        ("replace", nil as String?),
        ("repair", repairManifestDigest as String?),
      ] {
        let root = try makeWorkingDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let built = makeValidJournal(
          candidateKind: kind,
          sourceIdentifier: "disk0s4",
          candidateOffset: Self.resizeOffset,
          candidateLength: Self.resizeLength,
          planOffset: Self.resizeOffset,
          planLength: Self.resizeLength,
          identityDigest: identityDigest,
          repairManifestDigest: repairDigest
        )
        let journalURL = try writeJournal(built.data, in: root)
        let disks = ReconcilerTestDisks(snapshotValue: makeUntouchedResizeSnapshot())

        XCTAssertThrowsError(
          try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
            package: makePackage(in: root, planDigest: built.planDigest),
            workingDirectory: root,
            disks: disks
          )
        ) { error in
          XCTAssertEqual(
            error as? UncommittedAPFSJournalReconciler.RetirementError,
            .unsafeOrUnverifiableJournal
          )
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
      }
    }

    func testCandidateSpecificResumeSequencesAndInvalidStageOrdering() throws {
      let identityDigest = Self.sha256(Data("existing-install".utf8))
      let repairManifestDigest = Self.sha256(Data("repair-manifest".utf8))
      let evidenceDigest = Self.sha256(Data("{\"ok\":true}".utf8))

      // 1. Checkpointed Replace journal using `existing_removal_started` -> .notApplicable
      do {
        let root = try makeWorkingDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let built = makeValidJournal(
          candidateKind: "replace",
          sourceIdentifier: "disk0s4",
          candidateOffset: Self.resizeOffset,
          candidateLength: Self.resizeLength,
          planOffset: Self.resizeOffset,
          planLength: Self.resizeLength,
          identityDigest: identityDigest,
          trailingRecords: [
            ("event", ["name": "existing_removal_started"]),
            (
              "checkpoint",
              [
                "identifier": "existing-install-removed",
                "phase": "existing_removal",
                "evidence_digest": evidenceDigest,
              ]
            ),
          ]
        )
        let journalURL = try writeJournal(built.data, in: root)
        let outcome = try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
          package: makePackage(in: root, planDigest: built.planDigest),
          workingDirectory: root,
          disks: ReconcilerTestDisks(snapshotValue: makeUntouchedResizeSnapshot())
        )
        XCTAssertEqual(outcome, .notApplicable)
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
      }

      // 2. Checkpointed Repair journal using REPAIR_STAGES -> .notApplicable
      do {
        let root = try makeWorkingDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let built = makeValidJournal(
          candidateKind: "repair",
          sourceIdentifier: "disk0s4",
          candidateOffset: Self.resizeOffset,
          candidateLength: Self.resizeLength,
          planOffset: Self.resizeOffset,
          planLength: Self.resizeLength,
          identityDigest: identityDigest,
          repairManifestDigest: repairManifestDigest,
          trailingRecords: [
            ("event", ["name": "existing_install_validation_started"]),
            (
              "checkpoint",
              [
                "identifier": "existing-install-validated",
                "phase": "preflight",
                "evidence_digest": evidenceDigest,
              ]
            ),
          ]
        )
        let journalURL = try writeJournal(built.data, in: root)
        let outcome = try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
          package: makePackage(in: root, planDigest: built.planDigest),
          workingDirectory: root,
          disks: ReconcilerTestDisks(snapshotValue: makeUntouchedResizeSnapshot())
        )
        XCTAssertEqual(outcome, .notApplicable)
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
      }

      // 2b. Later Repair retryable interruption and full `installed` completion -> .notApplicable
      do {
        let root = try makeWorkingDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let repairRetryBuilt = makeValidJournal(
          candidateKind: "repair",
          sourceIdentifier: "disk0s4",
          candidateOffset: Self.resizeOffset,
          candidateLength: Self.resizeLength,
          planOffset: Self.resizeOffset,
          planLength: Self.resizeLength,
          identityDigest: identityDigest,
          repairManifestDigest: repairManifestDigest,
          trailingRecords: [
            ("event", ["name": "existing_install_validation_started"]),
            (
              "checkpoint",
              [
                "identifier": "existing-install-validated",
                "phase": "preflight",
                "evidence_digest": evidenceDigest,
              ]
            ),
            ("event", ["name": "repair_content_write_started"]),
            (
              "checkpoint",
              [
                "identifier": "repair-content-written",
                "phase": "stub_and_esp",
                "evidence_digest": evidenceDigest,
              ]
            ),
            ("event", ["name": "repair_readback_validation_started"]),
          ]
        )
        let retryJournalURL = try writeJournal(repairRetryBuilt.data, in: root)
        let retryOutcome = try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
          package: makePackage(in: root, planDigest: repairRetryBuilt.planDigest),
          workingDirectory: root,
          disks: ReconcilerTestDisks(snapshotValue: makeUntouchedResizeSnapshot())
        )
        XCTAssertEqual(retryOutcome, .notApplicable)
        XCTAssertTrue(FileManager.default.fileExists(atPath: retryJournalURL.path))

        let completedRoot = try makeWorkingDirectory()
        defer { try? FileManager.default.removeItem(at: completedRoot) }

        let repairCompletedBuilt = makeValidJournal(
          candidateKind: "repair",
          sourceIdentifier: "disk0s4",
          candidateOffset: Self.resizeOffset,
          candidateLength: Self.resizeLength,
          planOffset: Self.resizeOffset,
          planLength: Self.resizeLength,
          identityDigest: identityDigest,
          repairManifestDigest: repairManifestDigest,
          trailingRecords: [
            ("event", ["name": "existing_install_validation_started"]),
            (
              "checkpoint",
              [
                "identifier": "existing-install-validated",
                "phase": "preflight",
                "evidence_digest": evidenceDigest,
              ]
            ),
            ("event", ["name": "repair_content_write_started"]),
            (
              "checkpoint",
              [
                "identifier": "repair-content-written",
                "phase": "stub_and_esp",
                "evidence_digest": evidenceDigest,
              ]
            ),
            ("event", ["name": "repair_readback_validation_started"]),
            (
              "checkpoint",
              [
                "identifier": "repair-content-validated",
                "phase": "awaiting_recovery",
                "evidence_digest": evidenceDigest,
              ]
            ),
            ("event", ["name": "repair_boot_policy_authorization_started"]),
            (
              "checkpoint",
              [
                "identifier": "repair-boot-policy-authorized",
                "phase": "boot_policy",
                "evidence_digest": evidenceDigest,
              ]
            ),
            ("completion", ["outcome": "installed"]),
          ]
        )
        let completedJournalURL = try writeJournal(repairCompletedBuilt.data, in: completedRoot)
        let completedOutcome = try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
          package: makePackage(in: completedRoot, planDigest: repairCompletedBuilt.planDigest),
          workingDirectory: completedRoot,
          disks: ReconcilerTestDisks(snapshotValue: makeUntouchedResizeSnapshot())
        )
        XCTAssertEqual(completedOutcome, .notApplicable)
        XCTAssertTrue(FileManager.default.fileExists(atPath: completedJournalURL.path))
      }

      // 3. Retryable `recovery_handoff_started` interruption -> .notApplicable
      do {
        let root = try makeWorkingDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let built = makeValidJournal(
          candidateKind: "resize",
          sourceIdentifier: "disk0s2",
          candidateOffset: Self.macOSOffset,
          candidateLength: Self.macOSSize,
          planOffset: Self.resizeOffset,
          planLength: Self.resizeLength,
          trailingRecords: [
            ("event", ["name": "apfs_preparation_started"]),
            (
              "checkpoint",
              [
                "identifier": "apfs-target-prepared",
                "phase": "apfs_preparation",
                "evidence_digest": evidenceDigest,
              ]
            ),
            ("event", ["name": "stub_and_esp_started"]),
            (
              "checkpoint",
              [
                "identifier": "stub-and-esp-installed",
                "phase": "stub_and_esp",
                "evidence_digest": evidenceDigest,
              ]
            ),
            ("event", ["name": "recovery_handoff_started"]),
          ]
        )
        let journalURL = try writeJournal(built.data, in: root)
        let outcome = try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
          package: makePackage(in: root, planDigest: built.planDigest),
          workingDirectory: root,
          disks: ReconcilerTestDisks(snapshotValue: makeUntouchedResizeSnapshot())
        )
        XCTAssertEqual(outcome, .notApplicable)
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
      }

      // 4. Checkpoint without corresponding intent -> throws unsafeOrUnverifiableJournal
      do {
        let root = try makeWorkingDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let built = makeValidJournal(
          candidateKind: "resize",
          sourceIdentifier: "disk0s2",
          candidateOffset: Self.macOSOffset,
          candidateLength: Self.macOSSize,
          planOffset: Self.resizeOffset,
          planLength: Self.resizeLength,
          trailingRecords: [
            (
              "checkpoint",
              [
                "identifier": "apfs-target-prepared",
                "phase": "apfs_preparation",
                "evidence_digest": evidenceDigest,
              ]
            )
          ]
        )
        let journalURL = try writeJournal(built.data, in: root)
        XCTAssertThrowsError(
          try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
            package: makePackage(in: root, planDigest: built.planDigest),
            workingDirectory: root,
            disks: ReconcilerTestDisks(snapshotValue: makeUntouchedResizeSnapshot())
          )
        ) { error in
          XCTAssertEqual(
            error as? UncommittedAPFSJournalReconciler.RetirementError,
            .unsafeOrUnverifiableJournal
          )
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
      }

      // 5. Completion missing required checkpoints -> throws unsafeOrUnverifiableJournal
      do {
        let root = try makeWorkingDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let built = makeValidJournal(
          candidateKind: "resize",
          sourceIdentifier: "disk0s2",
          candidateOffset: Self.macOSOffset,
          candidateLength: Self.macOSSize,
          planOffset: Self.resizeOffset,
          planLength: Self.resizeLength,
          trailingRecords: [
            ("completion", ["outcome": "awaiting_recovery"])
          ]
        )
        let journalURL = try writeJournal(built.data, in: root)
        XCTAssertThrowsError(
          try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
            package: makePackage(in: root, planDigest: built.planDigest),
            workingDirectory: root,
            disks: ReconcilerTestDisks(snapshotValue: makeUntouchedResizeSnapshot())
          )
        ) { error in
          XCTAssertEqual(
            error as? UncommittedAPFSJournalReconciler.RetirementError,
            .unsafeOrUnverifiableJournal
          )
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
      }
    }

    func testRejectsForgedOrEmptyInventoryTranscript() throws {
      let root = try makeWorkingDirectory()
      defer { try? FileManager.default.removeItem(at: root) }

      let fakeDigest = String(repeating: "a", count: 64)
      let forgedLines = [
        Self.jsonLine([
          "schema_version": 1,
          "sequence": 1,
          "type": "inspection",
          "payload": ["device_identifier": Self.deviceIdentifier, "support": "supported"],
        ]),
        Self.jsonLine([
          "schema_version": 1,
          "sequence": 2,
          "type": "inventory",
          "payload": [
            "candidates": [],
            "layout_digest": "sha256:\(String(repeating: "1", count: 64))",
            "system_store_identifier": Self.storeIdentifier,
          ],
        ]),
        Self.jsonLine([
          "schema_version": 1,
          "sequence": 3,
          "type": "plan",
          "payload": [
            "candidate_kind": "resize",
            "device_identifier": Self.deviceIdentifier,
            "engine_digest": "sha256:\(String(repeating: "2", count: 64))",
            "engine_version": "0.9.2-omarchy.20261210.011d17428953",
            "layout_digest": "sha256:\(String(repeating: "1", count: 64))",
            "length_bytes": Self.resizeLength,
            "metadata_digest": "sha256:\(String(repeating: "3", count: 64))",
            "offset_bytes": Self.resizeOffset,
            "payload_digest": "sha256:\(String(repeating: "4", count: 64))",
            "plan_digest": fakeDigest,
            "required_human_steps": ["Finish setup in Recovery"],
            "source_identifier": "disk0s2",
            "store_identifier": Self.storeIdentifier,
          ],
        ]),
        Self.jsonLine([
          "schema_version": 1,
          "sequence": 4,
          "type": "event",
          "payload": ["name": "apfs_preparation_started", "plan_digest": fakeDigest],
        ]),
      ]
      let journalURL = try writeJournal(
        Data((forgedLines.joined(separator: "\n") + "\n").utf8), in: root)

      XCTAssertThrowsError(
        try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
          package: makePackage(in: root, planDigest: fakeDigest),
          workingDirectory: root,
          disks: ReconcilerTestDisks(snapshotValue: makeUntouchedResizeSnapshot())
        )
      ) { error in
        XCTAssertEqual(
          error as? UncommittedAPFSJournalReconciler.RetirementError,
          .unsafeOrUnverifiableJournal
        )
      }
      XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
    }

    func testDistinguishesCheckpointedResumeFromInterruptedCheckpointEvidence() throws {
      // 1. Journal already has an apfs-target-prepared checkpoint line + matching
      //    evidence digest (confirmed normal resume -> .notApplicable).
      do {
        let root = try makeWorkingDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let built = makeValidResizeJournal()
        let evidenceBytes = Data("{\"uuid\":\"stub\"}".utf8)
        let evidenceDigest = Self.sha256(evidenceBytes)
        var data = built.data
        let checkpointLine =
          Self.jsonLine([
            "schema_version": 1,
            "sequence": 5,
            "type": "checkpoint",
            "payload": [
              "evidence_digest": evidenceDigest,
              "identifier": "apfs-target-prepared",
              "phase": "apfs_preparation",
              "plan_digest": built.planDigest,
            ],
          ]) + "\n"
        data.append(Data(checkpointLine.utf8))
        let journalURL = try writeJournal(data, in: root)
        let companionURL = URL(fileURLWithPath: journalURL.path + ".apfs-target-prepared.evidence")
        try evidenceBytes.write(to: companionURL)

        let outcome = try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
          package: makePackage(in: root, planDigest: built.planDigest),
          workingDirectory: root,
          disks: ReconcilerTestDisks(snapshotValue: makeUntouchedResizeSnapshot())
        )
        XCTAssertEqual(outcome, .notApplicable)
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
      }

      // 2. 4-record apfs_preparation_started journal WITH orphaned
      //    `.apfs-target-prepared.evidence` (engine persisted evidence before
      //    checkpoint append failed -> ambiguous mutation state -> .leftInPlace!).
      do {
        let root = try makeWorkingDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let built = makeValidResizeJournal()
        let journalURL = try writeJournal(built.data, in: root)
        let companionURL = URL(fileURLWithPath: journalURL.path + ".apfs-target-prepared.evidence")
        try Data("{\"uuid\":\"stub\"}".utf8).write(to: companionURL)

        let outcome = try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
          package: makePackage(in: root, planDigest: built.planDigest),
          workingDirectory: root,
          disks: ReconcilerTestDisks(snapshotValue: makeUntouchedResizeSnapshot())
        )
        XCTAssertEqual(outcome, .leftInPlace)
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
      }

      // 3. Truncated 5th checkpoint line + orphaned evidence is unverifiable and
      //    throws at the helper boundary without clearing markers or executing.
      do {
        let root = try makeWorkingDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let built = makeValidResizeJournal()
        var truncated = built.data
        truncated.append(Data("{\"schema_version\":1,\"sequence\":5,\"type\":\"check".utf8))
        let journalURL = try writeJournal(truncated, in: root)
        let companionURL = URL(fileURLWithPath: journalURL.path + ".apfs-target-prepared.evidence")
        try Data("{\"uuid\":\"stub\"}".utf8).write(to: companionURL)

        XCTAssertThrowsError(
          try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
            package: makePackage(in: root, planDigest: built.planDigest),
            workingDirectory: root,
            disks: ReconcilerTestDisks(snapshotValue: makeUntouchedResizeSnapshot())
          )
        ) { error in
          XCTAssertEqual(
            error as? UncommittedAPFSJournalReconciler.RetirementError,
            .unsafeOrUnverifiableJournal
          )
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
      }
    }

    func testRejectsFIFOJournalWithoutBlocking() throws {
      let root = try makeWorkingDirectory()
      defer { try? FileManager.default.removeItem(at: root) }

      let journalsDir = root.appendingPathComponent("execution-journals", isDirectory: true)
      try FileManager.default.createDirectory(
        at: journalsDir,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      let fifoURL = journalsDir.appendingPathComponent("\(Self.bindingHex).jsonl")
      XCTAssertEqual(Darwin.mkfifo(fifoURL.path, 0o600), 0)

      let built = makeValidResizeJournal()
      XCTAssertThrowsError(
        try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
          package: makePackage(in: root, planDigest: built.planDigest),
          workingDirectory: root,
          disks: ReconcilerTestDisks(snapshotValue: makeUntouchedResizeSnapshot())
        )
      ) { error in
        XCTAssertEqual(
          error as? UncommittedAPFSJournalReconciler.RetirementError,
          .unsafeOrUnverifiableJournal
        )
      }
    }

    func testLeavesJournalInPlaceWhenAddPartitionOrUpdatePrebootIsActive() throws {
      let activeAddPartitionPS = """
          1 Mon Dec 14 10:00:00 2026 /sbin/launchd
        420 Mon Dec 14 10:05:00 2026 /usr/sbin/diskutil addPartition disk0s2 apfs Omarchy 2500000000
        """
      let activeQuietAddPartitionPS = """
          1 Mon Dec 14 10:00:00 2026 /sbin/launchd
        421 Mon Dec 14 10:05:00 2026 diskutil quiet addPartition disk0s2 apfs Omarchy 2500000000
        """
      let activeUpdatePrebootPS = """
          1 Mon Dec 14 10:00:00 2026 /sbin/launchd
        422 Mon Dec 14 10:05:00 2026 /usr/sbin/diskutil apfs updatePreboot /
        """
      let readOnlyDiskutilPS = """
          1 Mon Dec 14 10:00:00 2026 /sbin/launchd
        423 Mon Dec 14 10:05:00 2026 /usr/sbin/diskutil list -plist
        424 Mon Dec 14 10:05:00 2026 /usr/sbin/diskutil apfs resizeContainer disk0s2 limits
        """

      let shrunkMacOSSize = Self.macOSSize - Self.resizeLength
      let exactFreeOffset = Self.macOSOffset + shrunkMacOSSize
      let freeSnapshot = RemovalSnapshot(
        disk: Self.storeIdentifier,
        devicePath: "/dev/\(Self.storeIdentifier)",
        diskSize: Self.diskSize,
        macOSStoreUUID: Self.macOSStoreUUID,
        macOSContainerUUID: Self.macOSContainerUUID,
        partitions: [
          RemovalPartition(
            identifier: "disk0s1", uuid: Self.iscUUID, type: "Apple_APFS_ISC",
            offset: Self.iscOffset, size: Self.iscSize, name: ""),
          RemovalPartition(
            identifier: "disk0s2", uuid: Self.macOSStoreUUID, type: "Apple_APFS",
            offset: Self.macOSOffset, size: shrunkMacOSSize, name: ""),
          RemovalPartition(
            identifier: "disk0s3", uuid: Self.recoveryUUID, type: "Apple_APFS_Recovery",
            offset: Self.recoveryOffset, size: Self.recoverySize, name: ""),
        ],
        containers: [
          RemovalContainer(
            uuid: Self.macOSContainerUUID,
            storeUUID: Self.macOSStoreUUID,
            volumes: [
              RemovalVolume(uuid: UUID().uuidString, name: "Macintosh HD", roles: ["System"])
            ]
          )
        ],
        macOSContainerCeiling: shrunkMacOSSize
      )

      for psOutput in [activeAddPartitionPS, activeQuietAddPartitionPS, activeUpdatePrebootPS] {
        let root = try makeWorkingDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let built = makeValidJournal(
          candidateKind: "free",
          sourceIdentifier: "disk0s2",
          candidateOffset: exactFreeOffset,
          candidateLength: Self.resizeLength,
          planOffset: exactFreeOffset,
          planLength: Self.resizeLength
        )
        let journalURL = try writeJournal(built.data, in: root)
        let detector = ActiveAPFSResizeDetector(runPS: { psOutput })
        XCTAssertFalse(detector.hasActiveResizeProcess())
        XCTAssertTrue(detector.hasActiveAPFSPreparationProcess())

        let probe = SystemRemovalHostSafetyProbe(
          workingDirectory: root,
          activeResizeDetector: detector
        )
        let outcome = try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
          package: makePackage(in: root, planDigest: built.planDigest),
          workingDirectory: root,
          disks: ReconcilerTestDisks(
            snapshotValue: freeSnapshot,
            safetyProbe: probe
          )
        )
        XCTAssertEqual(outcome, .leftInPlace)
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
      }

      // Benign read-only diskutil commands must still allow free-space retirement.
      do {
        let root = try makeWorkingDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let built = makeValidJournal(
          candidateKind: "free",
          sourceIdentifier: "disk0s2",
          candidateOffset: exactFreeOffset,
          candidateLength: Self.resizeLength,
          planOffset: exactFreeOffset,
          planLength: Self.resizeLength
        )
        let journalURL = try writeJournal(built.data, in: root)
        let detector = ActiveAPFSResizeDetector(runPS: { readOnlyDiskutilPS })
        XCTAssertFalse(detector.hasActiveAPFSPreparationProcess())

        let probe = SystemRemovalHostSafetyProbe(
          workingDirectory: root,
          activeResizeDetector: detector
        )
        let outcome = try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
          package: makePackage(in: root, planDigest: built.planDigest),
          workingDirectory: root,
          disks: ReconcilerTestDisks(
            snapshotValue: freeSnapshot,
            safetyProbe: probe
          )
        )
        XCTAssertEqual(outcome, .reconciled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journalURL.path))
      }
    }

    func testEmptyZeroByteJournalReturnsNotApplicableAndRecordsBootMarkerInSubmit() async throws {
      let fixture = try makeSubmitFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }

      let emptyJournal = try writeJournal(
        Data(),
        filename: "\(fixture.bindingHex).jsonl",
        in: fixture.destination
      )
      XCTAssertEqual(
        try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
          package: makePackage(
            in: fixture.destination,
            planDigest: fixture.planDigest,
            bindingDigest: "sha256:\(fixture.bindingHex)"
          ),
          workingDirectory: fixture.destination,
          disks: ReconcilerTestDisks(snapshotValue: nil)
        ),
        .notApplicable
      )

      let expectedBootUUID = "11223344-5566-7788-99AA-BBCCDDEEFF00"
      let sawBootMarkerAtExec = LockedFlag()
      let server = ClosedEngineHelperServer(
        workingDirectory: fixture.destination,
        executor: SubmitCheckExecutor {
          let marker = InstallBootSessionMarker.read(in: fixture.destination)
          sawBootMarkerAtExec.set(marker == .present(expectedBootUUID))
          return fixture.transcript
        },
        credentialValidator: ReconcilerAcceptingCredentials(),
        removalDisks: ReconcilerTestDisks(snapshotValue: nil),
        removalAdminValidator: { _ in },
        currentBootSessionUUID: { expectedBootUUID }
      )
      let handle = try openDirectory(fixture.stagedPackage)
      defer { try? handle.close() }

      _ = try await server.submit(
        packageDirectory: handle,
        authorization: try MachineOwnerAuthorization(
          username: "owner", password: Data("password".utf8)),
        operation: .install
      )
      XCTAssertTrue(
        sawBootMarkerAtExec.value,
        "Empty 0-byte journal retry must record current boot-session UUID before executor runs"
      )
      XCTAssertTrue(FileManager.default.fileExists(atPath: emptyJournal.path))
    }

    func testHelperSubmitPreservesRecoveryEvidenceOnOrphanedCheckpointEvidence() async throws {
      let fixture = try makeSubmitFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }

      let journalURL = try writeJournal(
        fixture.uncommittedJournal,
        filename: "\(fixture.bindingHex).jsonl",
        in: fixture.destination
      )
      let evidenceURL = URL(fileURLWithPath: journalURL.path + ".apfs-target-prepared.evidence")
      try Data("{\"uuid\":\"stub\"}".utf8).write(to: evidenceURL)

      let priorBootUUID = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
      try InstallBootSessionMarker.write(uuid: priorBootUUID, in: fixture.destination)
      let observation = TrappedSpaceObservation(
        bootSessionUUID: priorBootUUID,
        storeUUID: Self.macOSStoreUUID,
        containerUUID: Self.macOSContainerUUID,
        partitionOffset: Self.macOSOffset,
        partitionBytes: Self.macOSSize,
        containerCeilingBytes: Self.macOSSize - (2 << 30),
        observedAtUnixSeconds: Date().timeIntervalSince1970 - 600
      )
      try InstallBootSessionMarker.writeTrappedObservation(observation, in: fixture.destination)

      let server = ClosedEngineHelperServer(
        workingDirectory: fixture.destination,
        executor: SubmitCheckExecutor {
          throw PinnedAsahiEngineExecutionError.engineFailed(
            EngineFailureReport(
              notice: EngineFailureNotice(
                reason: .unclassified,
                exitStatus: 1,
                diskUnchanged: false,
                summary: "AmbiguousMutationState"
              ),
              redactedStandardErrorTail: "AmbiguousMutationState"
            )
          )
        },
        credentialValidator: ReconcilerAcceptingCredentials(),
        removalDisks: ReconcilerTestDisks(snapshotValue: makeUntouchedResizeSnapshot()),
        removalAdminValidator: { _ in },
        currentBootSessionUUID: { "FFFFFFFF-1111-2222-3333-444444444444" }
      )
      let handle = try openDirectory(fixture.stagedPackage)
      defer { try? handle.close() }

      do {
        _ = try await server.submit(
          packageDirectory: handle,
          authorization: try MachineOwnerAuthorization(
            username: "owner", password: Data("password".utf8)),
          operation: .install
        )
        XCTFail("Expected ambiguous orphaned-evidence journal to refuse and propagate engine error")
      } catch is PinnedAsahiEngineExecutionError {
        // Expected.
      }

      XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
      XCTAssertEqual(
        InstallBootSessionMarker.read(in: fixture.destination),
        .present(priorBootUUID)
      )
      if case .present(let keptObs, _) = InstallBootSessionMarker.readTrappedObservation(
        in: fixture.destination)
      {
        XCTAssertEqual(keptObs, observation)
      } else {
        XCTFail("Trapped-space observation must survive orphaned-evidence refusal")
      }
    }

    func testHelperSubmitBlocksEmptyJournalWithOrphanedEvidenceAndPreservesMarkers() async throws {
      let fixture = try makeSubmitFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }

      let emptyJournal = try writeJournal(
        Data(),
        filename: "\(fixture.bindingHex).jsonl",
        in: fixture.destination
      )
      let evidenceURL = URL(fileURLWithPath: emptyJournal.path + ".apfs-target-prepared.evidence")
      try Data("{\"uuid\":\"stub\"}".utf8).write(to: evidenceURL)

      let priorBootUUID = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
      try InstallBootSessionMarker.write(uuid: priorBootUUID, in: fixture.destination)
      let observation = TrappedSpaceObservation(
        bootSessionUUID: priorBootUUID,
        storeUUID: Self.macOSStoreUUID,
        containerUUID: Self.macOSContainerUUID,
        partitionOffset: Self.macOSOffset,
        partitionBytes: Self.macOSSize,
        containerCeilingBytes: Self.macOSSize - (2 << 30),
        observedAtUnixSeconds: Date().timeIntervalSince1970 - 600
      )
      try InstallBootSessionMarker.writeTrappedObservation(observation, in: fixture.destination)
      let tightCheckpoint = InterruptedTightNotchCheckpoint(
        storeUUID: Self.macOSStoreUUID,
        containerUUID: Self.macOSContainerUUID,
        partitionOffset: Self.macOSOffset,
        postNotchPartitionBytes: Self.macOSSize - (64 << 20),
        targetMacOSBytes: Self.macOSSize
      )
      try InstallBootSessionMarker.writeInterruptedTightNotch(
        tightCheckpoint, in: fixture.destination)

      let executorCalled = LockedFlag()
      let server = ClosedEngineHelperServer(
        workingDirectory: fixture.destination,
        executor: SubmitCheckExecutor {
          executorCalled.set(true)
          return fixture.transcript
        },
        credentialValidator: ReconcilerAcceptingCredentials(),
        removalDisks: ReconcilerTestDisks(snapshotValue: makeUntouchedResizeSnapshot()),
        removalAdminValidator: { _ in },
        currentBootSessionUUID: { "FFFFFFFF-1111-2222-3333-444444444444" }
      )
      let handle = try openDirectory(fixture.stagedPackage)
      defer { try? handle.close() }

      do {
        _ = try await server.submit(
          packageDirectory: handle,
          authorization: try MachineOwnerAuthorization(
            username: "owner", password: Data("password".utf8)),
          operation: .install
        )
        XCTFail("Empty journal with orphaned evidence must fail closed at the helper boundary")
      } catch {
        XCTAssertEqual(error as? ClosedEngineHelperError, .earlierInstallRecordUncleared)
      }
      XCTAssertFalse(executorCalled.value)
      XCTAssertEqual(
        InstallBootSessionMarker.read(in: fixture.destination),
        .present(priorBootUUID)
      )
      if case .present(let keptObs, _) = InstallBootSessionMarker.readTrappedObservation(
        in: fixture.destination)
      {
        XCTAssertEqual(keptObs, observation)
      } else {
        XCTFail("Trapped-space observation must survive helper-level refusal")
      }
      XCTAssertEqual(
        InstallBootSessionMarker.readInterruptedTightNotch(in: fixture.destination),
        .present(tightCheckpoint)
      )
    }

    func testHelperSubmitFailsClosedIfBootMarkerWriteFailsAfterReconciliation() async throws {
      let fixture = try makeSubmitFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }

      let journalURL = try writeJournal(
        fixture.uncommittedJournal,
        filename: "\(fixture.bindingHex).jsonl",
        in: fixture.destination
      )
      // Block writing last-install-boot-session with a directory of the same name.
      let blockingDir = fixture.destination.appendingPathComponent(
        InstallBootSessionMarker.fileName, isDirectory: true)
      try FileManager.default.createDirectory(at: blockingDir, withIntermediateDirectories: false)

      let executorCalled = LockedFlag()
      let server = ClosedEngineHelperServer(
        workingDirectory: fixture.destination,
        executor: SubmitCheckExecutor {
          executorCalled.set(true)
          return fixture.transcript
        },
        credentialValidator: ReconcilerAcceptingCredentials(),
        removalDisks: ReconcilerTestDisks(snapshotValue: makeUntouchedResizeSnapshot()),
        removalAdminValidator: { _ in },
        currentBootSessionUUID: { "11223344-5566-7788-99AA-BBCCDDEEFF00" }
      )
      let handle = try openDirectory(fixture.stagedPackage)
      defer { try? handle.close() }

      do {
        _ = try await server.submit(
          packageDirectory: handle,
          authorization: try MachineOwnerAuthorization(
            username: "owner", password: Data("password".utf8)),
          operation: .install
        )
        XCTFail("Boot marker write failure after reconciliation must fail closed")
      } catch {
        XCTAssertEqual(error as? ClosedEngineHelperError, .bootSessionUnavailable)
      }
      XCTAssertFalse(executorCalled.value)
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: journalURL.path),
        "Reconciliation committed retirement before boot-marker write failed"
      )
      let retiredDir = fixture.destination.appendingPathComponent(
        "retired-execution-journals", isDirectory: true)
      let archivedDirs = try FileManager.default.contentsOfDirectory(
        at: retiredDir, includingPropertiesForKeys: nil)
      XCTAssertEqual(archivedDirs.count, 1)
      XCTAssertEqual(
        try Data(contentsOf: archivedDirs[0].appendingPathComponent("\(fixture.bindingHex).jsonl")),
        fixture.uncommittedJournal
      )
    }

    func testLeavesJournalInPlaceOnPlanDigestMismatchStoreMismatchOrSnapshotFailure() throws {
      let built = makeValidResizeJournal()

      // 1. Plan digest mismatch
      do {
        let root = try makeWorkingDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let journalURL = try writeJournal(built.data, in: root)
        let wrongPlanDigest = String(repeating: "f", count: 64)
        let outcome = try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
          package: makePackage(in: root, planDigest: wrongPlanDigest),
          workingDirectory: root,
          disks: ReconcilerTestDisks(snapshotValue: makeUntouchedResizeSnapshot())
        )
        XCTAssertEqual(outcome, .leftInPlace)
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
      }

      // 2. Store identifier mismatch
      do {
        let root = try makeWorkingDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let journalURL = try writeJournal(built.data, in: root)
        let outcome = try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
          package: makePackage(
            in: root, planDigest: built.planDigest, storeIdentifier: "disk1"),
          workingDirectory: root,
          disks: ReconcilerTestDisks(snapshotValue: makeUntouchedResizeSnapshot())
        )
        XCTAssertEqual(outcome, .leftInPlace)
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
      }

      // 3. Snapshot throws
      do {
        let root = try makeWorkingDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let journalURL = try writeJournal(built.data, in: root)
        let outcome = try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
          package: makePackage(in: root, planDigest: built.planDigest),
          workingDirectory: root,
          disks: ReconcilerTestDisks(snapshotValue: nil)
        )
        XCTAssertEqual(outcome, .leftInPlace)
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
      }
    }

    func testRejectsGroupReadableOrSymlinkJournalAndSymlinkPerformanceCompanion() throws {
      let built = makeValidResizeJournal()

      // 1. Group-readable journal (0o640) throws unverifiable error at helper boundary.
      do {
        let root = try makeWorkingDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let journalURL = try writeJournal(built.data, in: root, permissions: 0o640)
        XCTAssertThrowsError(
          try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
            package: makePackage(in: root, planDigest: built.planDigest),
            workingDirectory: root,
            disks: ReconcilerTestDisks(snapshotValue: makeUntouchedResizeSnapshot())
          )
        ) { error in
          XCTAssertEqual(
            error as? UncommittedAPFSJournalReconciler.RetirementError,
            .unsafeOrUnverifiableJournal
          )
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
      }

      // 2. Symlinked journal throws unverifiable error at helper boundary.
      do {
        let root = try makeWorkingDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let target = root.appendingPathComponent("outside.jsonl")
        try built.data.write(to: target)
        let journalsDir = root.appendingPathComponent("execution-journals", isDirectory: true)
        try FileManager.default.createDirectory(
          at: journalsDir,
          withIntermediateDirectories: false,
          attributes: [.posixPermissions: 0o700]
        )
        let symlink = journalsDir.appendingPathComponent("\(Self.bindingHex).jsonl")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: target)

        XCTAssertThrowsError(
          try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
            package: makePackage(in: root, planDigest: built.planDigest),
            workingDirectory: root,
            disks: ReconcilerTestDisks(snapshotValue: makeUntouchedResizeSnapshot())
          )
        ) { error in
          XCTAssertEqual(
            error as? UncommittedAPFSJournalReconciler.RetirementError,
            .unsafeOrUnverifiableJournal
          )
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
      }

      // 3. Symlinked performance companion throws during atomic retirement without moving journal,
      //    and removing the bad companion lets a subsequent retry retire cleanly.
      do {
        let root = try makeWorkingDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let journalURL = try writeJournal(built.data, in: root)
        let outside = root.appendingPathComponent("outside-perf.jsonl")
        try Data("{}".utf8).write(to: outside)
        let symlinkPerf = URL(
          fileURLWithPath: journalURL.path
            + UncommittedAPFSJournalReconciler.performanceCompanionSuffix)
        try FileManager.default.createSymbolicLink(at: symlinkPerf, withDestinationURL: outside)

        XCTAssertThrowsError(
          try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
            package: makePackage(in: root, planDigest: built.planDigest),
            workingDirectory: root,
            disks: ReconcilerTestDisks(snapshotValue: makeUntouchedResizeSnapshot())
          )
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))

        try FileManager.default.removeItem(at: symlinkPerf)
        let retryOutcome = try UncommittedAPFSJournalReconciler.reconcileIfUnchanged(
          package: makePackage(in: root, planDigest: built.planDigest),
          workingDirectory: root,
          disks: ReconcilerTestDisks(snapshotValue: makeUntouchedResizeSnapshot())
        )
        XCTAssertEqual(retryOutcome, .reconciled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journalURL.path))
      }
    }

    func testHelperSubmitRetiresStaleJournalWithPerformanceLogAndGuardsBootAndRecoveryEvidence()
      async throws
    {
      let fixture = try makeSubmitFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }

      let journalURL = try writeJournal(
        fixture.uncommittedJournal,
        filename: "\(fixture.bindingHex).jsonl",
        in: fixture.destination
      )
      let perfURL = URL(
        fileURLWithPath: journalURL.path
          + UncommittedAPFSJournalReconciler.performanceCompanionSuffix)
      try Data("{\"stage\":\"prepare_target\"}\n".utf8).write(to: perfURL)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: perfURL.path)

      // 1. Unavailable boot-session UUID must fail before retiring the journal.
      do {
        let server = ClosedEngineHelperServer(
          workingDirectory: fixture.destination,
          executor: SubmitCheckExecutor { fixture.transcript },
          credentialValidator: ReconcilerAcceptingCredentials(),
          removalDisks: ReconcilerTestDisks(snapshotValue: makeUntouchedResizeSnapshot()),
          removalAdminValidator: { _ in },
          currentBootSessionUUID: { nil }
        )
        let handle = try openDirectory(fixture.stagedPackage)
        defer { try? handle.close() }
        do {
          _ = try await server.submit(
            packageDirectory: handle,
            authorization: try MachineOwnerAuthorization(
              username: "owner", password: Data("password".utf8)),
            operation: .install
          )
          XCTFail("Missing boot session UUID must fail closed before reconciliation")
        } catch {
          XCTAssertEqual(error as? ClosedEngineHelperError, .bootSessionUnavailable)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
      }

      // 2. When reconciliation refuses (trapped space / tight-notch), prior
      //    recovery markers must survive untouched.
      do {
        let priorBootUUID = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
        try InstallBootSessionMarker.write(uuid: priorBootUUID, in: fixture.destination)
        let observation = TrappedSpaceObservation(
          bootSessionUUID: priorBootUUID,
          storeUUID: Self.macOSStoreUUID,
          containerUUID: Self.macOSContainerUUID,
          partitionOffset: Self.macOSOffset,
          partitionBytes: Self.macOSSize,
          containerCeilingBytes: Self.macOSSize - (2 << 30),
          observedAtUnixSeconds: Date().timeIntervalSince1970 - 600
        )
        try InstallBootSessionMarker.writeTrappedObservation(observation, in: fixture.destination)
        let tightCheckpoint = InterruptedTightNotchCheckpoint(
          storeUUID: Self.macOSStoreUUID,
          containerUUID: Self.macOSContainerUUID,
          partitionOffset: Self.macOSOffset,
          postNotchPartitionBytes: Self.macOSSize - (64 << 20),
          targetMacOSBytes: Self.macOSSize
        )
        try InstallBootSessionMarker.writeInterruptedTightNotch(
          tightCheckpoint, in: fixture.destination)

        var trappedSnapshot = makeUntouchedResizeSnapshot()
        trappedSnapshot.macOSContainerCeiling = Self.macOSSize - (2 << 30)
        let server = ClosedEngineHelperServer(
          workingDirectory: fixture.destination,
          executor: SubmitCheckExecutor {
            throw PinnedAsahiEngineExecutionError.engineFailed(
              EngineFailureReport(
                notice: EngineFailureNotice(
                  reason: .unclassified,
                  exitStatus: 1,
                  diskUnchanged: false,
                  summary: "AmbiguousMutationState: apfs_preparation_started"
                ),
                redactedStandardErrorTail: "AmbiguousMutationState"
              )
            )
          },
          credentialValidator: ReconcilerAcceptingCredentials(),
          removalDisks: ReconcilerTestDisks(snapshotValue: trappedSnapshot),
          removalAdminValidator: { _ in },
          currentBootSessionUUID: { "FFFFFFFF-1111-2222-3333-444444444444" }
        )
        let handle = try openDirectory(fixture.stagedPackage)
        defer { try? handle.close() }
        do {
          _ = try await server.submit(
            packageDirectory: handle,
            authorization: try MachineOwnerAuthorization(
              username: "owner", password: Data("password".utf8)),
            operation: .install
          )
          XCTFail("Expected trapped-space refusal to keep journal and propagate engine error")
        } catch is PinnedAsahiEngineExecutionError {
          // Expected.
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
        XCTAssertEqual(
          InstallBootSessionMarker.read(in: fixture.destination),
          .present(priorBootUUID)
        )
        if case .present(let keptObs, _) = InstallBootSessionMarker.readTrappedObservation(
          in: fixture.destination)
        {
          XCTAssertEqual(keptObs, observation)
        } else {
          XCTFail("Trapped-space observation must be preserved on reconciliation refusal")
        }
        XCTAssertEqual(
          InstallBootSessionMarker.readInterruptedTightNotch(in: fixture.destination),
          .present(tightCheckpoint)
        )
        // Clean up the recovery markers for the next sub-case.
        try InstallBootSessionMarker.clearTrappedObservation(in: fixture.destination)
        try InstallBootSessionMarker.clearInterruptedTightNotch(in: fixture.destination)
      }

      // 3. Retirement I/O failure fails closed with earlierInstallRecordUncleared
      //    and never invokes executor.
      do {
        let retiredCollision = fixture.destination.appendingPathComponent(
          "retired-execution-journals", isDirectory: false)
        try Data("blocking file".utf8).write(to: retiredCollision)
        let blockedExecutorCalled = LockedFlag()
        let blockedServer = ClosedEngineHelperServer(
          workingDirectory: fixture.destination,
          executor: SubmitCheckExecutor {
            blockedExecutorCalled.set(true)
            return fixture.transcript
          },
          credentialValidator: ReconcilerAcceptingCredentials(),
          removalDisks: ReconcilerTestDisks(snapshotValue: makeUntouchedResizeSnapshot()),
          removalAdminValidator: { _ in }
        )
        let blockedHandle = try openDirectory(fixture.stagedPackage)
        defer { try? blockedHandle.close() }
        do {
          _ = try await blockedServer.submit(
            packageDirectory: blockedHandle,
            authorization: try MachineOwnerAuthorization(
              username: "owner", password: Data("password".utf8)),
            operation: .install
          )
          XCTFail("Retirement I/O failure must fail closed")
        } catch {
          XCTAssertEqual(error as? ClosedEngineHelperError, .earlierInstallRecordUncleared)
        }
        XCTAssertFalse(blockedExecutorCalled.value)
        try FileManager.default.removeItem(at: retiredCollision)
      }

      // 4. Untouched disk reconciles both journal and .performance.jsonl before executor runs.
      let observedCleanAtExec = LockedFlag()
      let executor = SubmitCheckExecutor {
        let journalGone = !FileManager.default.fileExists(atPath: journalURL.path)
        let perfGone = !FileManager.default.fileExists(atPath: perfURL.path)
        observedCleanAtExec.set(journalGone && perfGone)
        return fixture.transcript
      }
      let server = ClosedEngineHelperServer(
        workingDirectory: fixture.destination,
        executor: executor,
        credentialValidator: ReconcilerAcceptingCredentials(),
        removalDisks: ReconcilerTestDisks(snapshotValue: makeUntouchedResizeSnapshot()),
        removalAdminValidator: { _ in }
      )
      let handle = try openDirectory(fixture.stagedPackage)
      defer { try? handle.close() }

      let result = try await server.submit(
        packageDirectory: handle,
        authorization: try MachineOwnerAuthorization(
          username: "owner", password: Data("password".utf8)),
        operation: .install
      )
      XCTAssertEqual(result, fixture.transcript)
      XCTAssertTrue(
        observedCleanAtExec.value,
        "Stale journal and .performance.jsonl must be retired before executor runs"
      )
    }

    func testHelperSubmitDoesNotReconcileOnRetryRecoveryAuthorization() async throws {
      let fixture = try makeSubmitFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }

      let journalURL = try writeJournal(
        fixture.uncommittedJournal,
        filename: "\(fixture.bindingHex).jsonl",
        in: fixture.destination
      )

      let observedJournalStillPresent = LockedFlag()
      let executor = SubmitCheckExecutor {
        let exists = FileManager.default.fileExists(atPath: journalURL.path)
        observedJournalStillPresent.set(exists)
        return fixture.transcript
      }
      let server = ClosedEngineHelperServer(
        workingDirectory: fixture.destination,
        executor: executor,
        credentialValidator: ReconcilerAcceptingCredentials(),
        removalDisks: ReconcilerTestDisks(snapshotValue: makeUntouchedResizeSnapshot()),
        removalAdminValidator: { _ in }
      )
      let handle = try openDirectory(fixture.stagedPackage)
      defer { try? handle.close() }

      _ = try await server.submit(
        packageDirectory: handle,
        authorization: try MachineOwnerAuthorization(
          username: "owner", password: Data("password".utf8)),
        operation: .retryRecoveryAuthorization
      )
      XCTAssertTrue(
        observedJournalStillPresent.value,
        "retryRecoveryAuthorization must never retire execution journals"
      )
    }

    // MARK: - Helpers

    private struct BuiltJournal {
      let data: Data
      let planDigest: String
      let layoutDigest: String
      let engineDigest: String
      let metadataDigest: String
      let payloadDigest: String
      let engineVersion: String
      let requiredHumanSteps: [String]
    }

    private func makeWorkingDirectory() throws -> URL {
      let url = FileManager.default.temporaryDirectory
        .appendingPathComponent(
          "uncommitted-apfs-reconciler-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(
        at: url,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      return url
    }

    private func writeJournal(
      _ data: Data,
      filename: String = "\(bindingHex).jsonl",
      in workingDirectory: URL,
      permissions: Int = 0o600
    ) throws -> URL {
      let dir = workingDirectory.appendingPathComponent("execution-journals", isDirectory: true)
      if !FileManager.default.fileExists(atPath: dir.path) {
        try FileManager.default.createDirectory(
          at: dir,
          withIntermediateDirectories: false,
          attributes: [.posixPermissions: 0o700]
        )
      }
      let url = dir.appendingPathComponent(filename)
      try data.write(to: url)
      try FileManager.default.setAttributes(
        [.posixPermissions: permissions], ofItemAtPath: url.path)
      return url
    }

    private func makeValidResizeJournal() -> BuiltJournal {
      makeValidJournal(
        candidateKind: "resize",
        sourceIdentifier: "disk0s2",
        candidateOffset: Self.macOSOffset,
        candidateLength: Self.macOSSize,
        planOffset: Self.resizeOffset,
        planLength: Self.resizeLength
      )
    }

    private func makeValidJournal(
      deviceIdentifier: String = deviceIdentifier,
      storeIdentifier: String = storeIdentifier,
      candidateKind: String,
      sourceIdentifier: String,
      candidateOffset: UInt64,
      candidateLength: UInt64,
      planOffset: UInt64,
      planLength: UInt64,
      engineDigest: String = sha256(Data("engine-a".utf8)),
      metadataDigest: String = sha256(Data("metadata".utf8)),
      payloadDigest: String = sha256(Data("payload-a".utf8)),
      engineVersion: String = "v0.9.2-omarchy.20261210.011d17428953",
      requiredHumanSteps: [String] = ["enterOneTrueRecovery", "authenticateMachineOwner"],
      identityDigest: String? = nil,
      repairManifestDigest: String? = nil,
      minimumInstallBytes: UInt64? = nil,
      trailingRecords: [(type: String, payload: [String: Any])]? = nil
    ) -> BuiltJournal {
      var layoutFields = [
        storeIdentifier, candidateKind, sourceIdentifier,
        String(candidateOffset), String(candidateLength),
      ]
      if ["repair", "replace"].contains(candidateKind), let identityDigest {
        layoutFields.append(identityDigest)
      }
      let layoutDigest = Self.lengthPrefixedDigest(layoutFields, prefix: "sha256:")

      var planFields = [
        deviceIdentifier, storeIdentifier, layoutDigest, candidateKind, sourceIdentifier,
        String(planOffset), String(planLength), engineVersion,
        engineDigest, metadataDigest, payloadDigest,
      ]
      if let repairManifestDigest {
        planFields.append(repairManifestDigest)
      }
      planFields.append(requiredHumanSteps.joined(separator: ","))
      let planDigest = Self.lengthPrefixedDigest(planFields, prefix: "")

      var candidateObj: [String: Any] = [
        "kind": candidateKind,
        "source_identifier": sourceIdentifier,
        "offset_bytes": candidateOffset,
        "length_bytes": candidateLength,
        "minimum_install_bytes": minimumInstallBytes
          ?? (candidateKind == "repair" ? candidateLength : 67_501_226_240),
        "minimum_container_bytes": candidateKind == "resize" ? 100_000_000_000 : 0,
      ]
      if let identityDigest {
        candidateObj["identity_digest"] = identityDigest
      }

      var planPayload: [String: Any] = [
        "candidate_kind": candidateKind,
        "device_identifier": deviceIdentifier,
        "engine_digest": engineDigest,
        "engine_version": engineVersion,
        "layout_digest": layoutDigest,
        "length_bytes": planLength,
        "metadata_digest": metadataDigest,
        "offset_bytes": planOffset,
        "payload_digest": payloadDigest,
        "plan_digest": planDigest,
        "required_human_steps": requiredHumanSteps,
        "source_identifier": sourceIdentifier,
        "store_identifier": storeIdentifier,
      ]
      if let repairManifestDigest {
        planPayload["repair_manifest_digest"] = repairManifestDigest
      }

      var lines = [
        Self.jsonLine([
          "schema_version": 1,
          "sequence": 1,
          "type": "inspection",
          "payload": [
            "device_identifier": deviceIdentifier,
            "support": "supported",
          ],
        ]),
        Self.jsonLine([
          "schema_version": 1,
          "sequence": 2,
          "type": "inventory",
          "payload": [
            "candidates": [candidateObj],
            "layout_digest": layoutDigest,
            "system_store_identifier": storeIdentifier,
          ],
        ]),
        Self.jsonLine([
          "schema_version": 1,
          "sequence": 3,
          "type": "plan",
          "payload": planPayload,
        ]),
      ]
      let tail =
        trailingRecords ?? [
          ("event", ["name": "apfs_preparation_started"])
        ]
      for (offset, item) in tail.enumerated() {
        var payload = item.payload
        payload["plan_digest"] = planDigest
        lines.append(
          Self.jsonLine([
            "schema_version": 1,
            "sequence": 4 + offset,
            "type": item.type,
            "payload": payload,
          ]))
      }
      let data = Data((lines.joined(separator: "\n") + "\n").utf8)
      // Assert every fixture built here is accepted by the real EngineTranscriptDecoder.
      XCTAssertNoThrow(try EngineTranscriptDecoder().decode(data))
      return BuiltJournal(
        data: data,
        planDigest: planDigest,
        layoutDigest: layoutDigest,
        engineDigest: engineDigest,
        metadataDigest: metadataDigest,
        payloadDigest: payloadDigest,
        engineVersion: engineVersion,
        requiredHumanSteps: requiredHumanSteps
      )
    }

    private func makeUntouchedResizeSnapshot() -> RemovalSnapshot {
      RemovalSnapshot(
        disk: Self.storeIdentifier,
        devicePath: "/dev/\(Self.storeIdentifier)",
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
            identifier: "disk0s3", uuid: Self.recoveryUUID, type: "Apple_APFS_Recovery",
            offset: Self.recoveryOffset, size: Self.recoverySize, name: ""),
        ],
        containers: [
          RemovalContainer(
            uuid: Self.macOSContainerUUID,
            storeUUID: Self.macOSStoreUUID,
            volumes: [
              RemovalVolume(uuid: UUID().uuidString, name: "Macintosh HD", roles: ["System"])
            ]
          )
        ],
        macOSContainerCeiling: Self.macOSSize
      )
    }

    private func makePackage(
      in workingDirectory: URL,
      planDigest: String,
      deviceIdentifier: String = deviceIdentifier,
      storeIdentifier: String = storeIdentifier,
      bindingDigest: String = bindingDigest
    ) -> ImportedEngineHandoffPackage {
      let pkg = workingDirectory.appendingPathComponent(
        "pkg-\(UUID().uuidString)", isDirectory: true)
      return ImportedEngineHandoffPackage(
        packageURL: pkg,
        manifestURL: pkg.appendingPathComponent("manifest.json"),
        requestURL: pkg.appendingPathComponent("request.json"),
        identityURL: pkg.appendingPathComponent("identity.json"),
        engineURL: pkg.appendingPathComponent("engine.tgz"),
        metadataURL: pkg.appendingPathComponent("installer_data.json"),
        payloadURL: pkg.appendingPathComponent("payload.zip"),
        bindingDigest: bindingDigest,
        planDigest: planDigest,
        deviceIdentifier: deviceIdentifier,
        storeIdentifier: storeIdentifier
      )
    }

    private struct SubmitFixture {
      let root: URL
      let destination: URL
      let stagedPackage: URL
      let uncommittedJournal: Data
      let transcript: Data
      let bindingHex: String
      let planDigest: String
      let deviceIdentifier: String
      let storeIdentifier: String
    }

    private func makeSubmitFixture() throws -> SubmitFixture {
      let root = try makeWorkingDirectory()
      let source = root.appendingPathComponent("source", isDirectory: true)
      let destination = root.appendingPathComponent("helper-work", isDirectory: true)
      try FileManager.default.createDirectory(
        at: source, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      try FileManager.default.createDirectory(
        at: destination, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

      let engineData = Data("engine-a".utf8)
      let metadataData = Data("metadata".utf8)
      let payloadData = Data("payload-a".utf8)
      let restoreImage = Data("signed decoder".utf8)
      let engineDigest = Self.sha256(engineData)
      let metadataDigest = Self.sha256(metadataData)
      let payloadDigest = Self.sha256(payloadData)
      let restoreDigest = Self.sha256(restoreImage)
      try writePrivate(engineData, to: source.appendingPathComponent("engine.tar.gz"))
      try writePrivate(metadataData, to: source.appendingPathComponent("installer-data.json"))
      try writePrivate(payloadData, to: source.appendingPathComponent("omarchy.img.zst"))
      try writePrivate(
        restoreImage, to: source.appendingPathComponent(RestoreImageHelper.fileName))

      let built = makeValidJournal(
        candidateKind: "resize",
        sourceIdentifier: "disk0s2",
        candidateOffset: Self.macOSOffset,
        candidateLength: Self.macOSSize,
        planOffset: Self.resizeOffset,
        planLength: Self.resizeLength,
        engineDigest: engineDigest,
        metadataDigest: metadataDigest,
        payloadDigest: payloadDigest
      )
      let bindingDigest = Self.sha256(Data("binding-\(UUID().uuidString)".utf8))
      let bindingHex = String(bindingDigest.dropFirst("sha256:".count))

      let manifestObj: [String: Any] = [
        "format": 1,
        "binding_digest": bindingDigest,
        "request_file": "request.json",
        "identity_file": "identity.json",
        "engine": [
          "file_name": "engine.tar.gz",
          "digest": engineDigest,
          "size_bytes": engineData.count,
        ],
        "metadata": [
          "file_name": "installer-data.json",
          "digest": metadataDigest,
          "size_bytes": metadataData.count,
        ],
        "payload": [
          "file_name": "omarchy.img.zst",
          "digest": payloadDigest,
          "size_bytes": payloadData.count,
        ],
        "restore_image": [
          "file_name": RestoreImageHelper.fileName,
          "digest": restoreDigest,
          "size_bytes": restoreImage.count,
        ],
      ]
      let requestObj: [String: Any] = [
        "format": 1,
        "operation": "install",
        "plan_digest": built.planDigest,
        "device_identifier": Self.deviceIdentifier,
        "store_identifier": Self.storeIdentifier,
        "layout_digest": built.layoutDigest,
        "candidate_kind": "resize",
        "source_identifier": "disk0s2",
        "offset_bytes": Self.resizeOffset,
        "length_bytes": Self.resizeLength,
        "engine_version": built.engineVersion,
        "required_human_steps": built.requiredHumanSteps,
      ]
      let identityObj: [String: Any] = [
        "format": 1,
        "binding_digest": bindingDigest,
        "trust_root_fingerprint": Self.sha256(Data("root".utf8)),
        "catalog_sequence": 40,
        "catalog_payload_digest": Self.sha256(Data("catalog".utf8)),
        "plan_digest": built.planDigest,
        "engine_digest": engineDigest,
        "metadata_digest": metadataDigest,
        "payload_digest": payloadDigest,
      ]
      try writePrivate(
        try JSONSerialization.data(withJSONObject: manifestObj, options: [.sortedKeys]),
        to: source.appendingPathComponent("manifest.json")
      )
      try writePrivate(
        try JSONSerialization.data(withJSONObject: requestObj, options: [.sortedKeys]),
        to: source.appendingPathComponent("request.json")
      )
      try writePrivate(
        try JSONSerialization.data(withJSONObject: identityObj, options: [.sortedKeys]),
        to: source.appendingPathComponent("identity.json")
      )

      var completedLines = built.data.split(separator: 0x0A).dropLast().map {
        String(decoding: $0, as: UTF8.self)
      }
      completedLines.append(
        Self.jsonLine([
          "schema_version": 1,
          "sequence": 4,
          "type": "completion",
          "payload": [
            "plan_digest": built.planDigest,
            "outcome": "awaiting_recovery",
          ],
        ]))
      let transcript = Data((completedLines.joined(separator: "\n") + "\n").utf8)
      return SubmitFixture(
        root: root,
        destination: destination,
        stagedPackage: source,
        uncommittedJournal: built.data,
        transcript: transcript,
        bindingHex: bindingHex,
        planDigest: built.planDigest,
        deviceIdentifier: Self.deviceIdentifier,
        storeIdentifier: Self.storeIdentifier
      )
    }

    private func openDirectory(_ url: URL) throws -> FileHandle {
      let descriptor = Darwin.open(
        url.path,
        O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
      )
      guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
      return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    private func writePrivate(_ data: Data, to url: URL) throws {
      try data.write(to: url, options: .withoutOverwriting)
      try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: url.path)
    }

    private static func sha256(_ data: Data) -> String {
      SHA256Digest(hashing: data).rawValue
    }

    private static func lengthPrefixedDigest(_ fields: [String], prefix: String) -> String {
      let canonical = fields.map { "\($0.utf8.count):\($0)" }.joined(separator: "|")
      let hex = SHA256Digest(hashing: Data(canonical.utf8)).hexadecimal
      return prefix + hex
    }

    private static func jsonLine(_ object: [String: Any]) -> String {
      let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
      return String(decoding: data, as: UTF8.self)
    }
  }

  private final class ReconcilerTestDisks: RemovalDiskOperating, @unchecked Sendable {
    private let lock = NSLock()
    private var activeResizeSequence: [Bool]
    private var activeResizeIndex = 0
    private let snapshotValue: RemovalSnapshot?
    private let tightNotchState: InterruptedTightNotchMatchState
    private let safetyProbe: (any RemovalHostSafetyProbing)?

    init(
      activeResizeSequence: [Bool] = [false],
      snapshotValue: RemovalSnapshot?,
      tightNotchState: InterruptedTightNotchMatchState = .absent,
      safetyProbe: (any RemovalHostSafetyProbing)? = nil
    ) {
      self.activeResizeSequence = activeResizeSequence
      self.snapshotValue = snapshotValue
      self.tightNotchState = tightNotchState
      self.safetyProbe = safetyProbe
    }

    func hasActiveResizeProcess() -> Bool {
      lock.withLock {
        guard !activeResizeSequence.isEmpty else { return false }
        let idx = min(activeResizeIndex, activeResizeSequence.count - 1)
        activeResizeIndex += 1
        return activeResizeSequence[idx]
      }
    }

    func hasActiveAPFSPreparationProcess() -> Bool {
      if let safetyProbe {
        return safetyProbe.hasActiveAPFSPreparationProcess()
      }
      return hasActiveResizeProcess()
    }

    func interruptedTightNotchState(
      macOS: RemovalPartition,
      target: UInt64,
      in snapshot: RemovalSnapshot
    ) -> InterruptedTightNotchMatchState {
      if let safetyProbe {
        return safetyProbe.interruptedTightNotchState(
          macOS: macOS,
          target: target,
          in: snapshot
        )
      }
      return tightNotchState
    }

    func snapshot() throws -> RemovalSnapshot {
      guard let snapshotValue else {
        throw RemovalFailure(message: "snapshot unavailable")
      }
      return snapshotValue
    }

    func evidence(for installation: RemovalInstallation, disk: String) throws -> RemovalEvidence {
      _ = (installation, disk)
      throw RemovalFailure(message: "unused")
    }

    func startup(_ snapshot: RemovalSnapshot) throws -> RemovalStartup {
      _ = snapshot
      return .macOS
    }

    func setMacOSStartup(
      _ snapshot: RemovalSnapshot, nextOnly: Bool, authorization: MachineOwnerAuthorization
    ) throws {
      _ = (snapshot, nextOnly, authorization)
      throw RemovalFailure(message: "unused")
    }

    func growLimit(_ macOS: RemovalPartition, disk: String) throws -> UInt64 {
      _ = (macOS, disk)
      throw RemovalFailure(message: "unused")
    }

    func deleteContainer(_ stub: RemovalPartition, disk: String) throws {
      _ = (stub, disk)
      throw RemovalFailure(message: "unused")
    }

    func erasePartition(_ partition: RemovalPartition, disk: String) throws {
      _ = (partition, disk)
      throw RemovalFailure(message: "unused")
    }

    func growContainer(
      _ macOS: RemovalPartition, expectedContainerUUID: String, expectedCeiling: UInt64?,
      disk: String
    ) throws {
      _ = (macOS, expectedContainerUUID, expectedCeiling, disk)
      throw RemovalFailure(message: "unused")
    }
  }

  private struct ReconcilerAcceptingCredentials: MachineOwnerCredentialValidating {
    func validate(_ authorization: MachineOwnerAuthorization) throws {
      _ = authorization
    }
  }

  private struct SubmitCheckExecutor: ImportedEngineHandoffExecuting {
    let onExecute: @Sendable () async throws -> Data

    func execute(
      _ package: ImportedEngineHandoffPackage,
      authorization: MachineOwnerAuthorization,
      operation: EngineHandoffOperation
    ) async throws -> Data {
      _ = (package, authorization, operation)
      return try await onExecute()
    }
  }

  private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false

    var value: Bool { lock.withLock { _value } }
    func set(_ newValue: Bool) { lock.withLock { _value = newValue } }
  }
#endif
