#if os(macOS)
  import Foundation
  import XCTest

  @testable import OmarchyAppleInstallerTrustCore

  final class MacHostInspectionTests: XCTestCase {
    func testSupportedM1InspectionRemainsCatalogGated() throws {
      let inspector = makeInspector(target: "J314s")

      let result = try inspector.inspect()

      XCTAssertEqual(result.identity.model, "MacBookPro18,3")
      XCTAssertEqual(result.identity.chip, "Apple M1 Pro")
      XCTAssertEqual(result.identity.deviceIdentifier, "apple,j314s")
      XCTAssertEqual(result.eligibility, .requiresSignedCatalog)
      XCTAssertEqual(result.macOSVersion, "Version 15.6 (Build 24G84)")
      XCTAssertEqual(result.powerSource, .ac)
      XCTAssertTrue(result.fileVaultEnabled)
      XCTAssertEqual(result.storage.containerIdentifier, "disk3")
      XCTAssertEqual(result.storage.physicalStoreIdentifier, "disk0s2")
      XCTAssertEqual(result.storage.shrinkableBytes, 400)
      XCTAssertEqual(result.storage.physicalStoreSizeBytes, 1_000)
      XCTAssertEqual(result.storage.containerCeilingBytes, 1_000)
      XCTAssertEqual(result.storage.trappedContainerBytes, 0)
    }

    func testTrappedContainerDetectionCoversExactParityAndBoundaries() throws {
      let exact = try makeInspector(
        target: "J314s",
        containerSize: 994_662_584_320,
        containerCeiling: 994_662_584_320,
        physicalStoreSize: 994_662_584_320,
        freeBytes: 400_000_000_000,
        minimumBytes: 300_000_000_000
      ).inspect()
      XCTAssertEqual(exact.storage.trappedContainerBytes, 0)

      let singleBlock = try makeInspector(
        target: "J314s",
        containerSize: 994_662_580_224,
        containerCeiling: 994_662_580_224,
        physicalStoreSize: 994_662_584_320,
        freeBytes: 400_000_000_000,
        minimumBytes: 300_000_000_000
      ).inspect()
      XCTAssertEqual(singleBlock.storage.trappedContainerBytes, 4_096)

      let sub1GiB = try makeInspector(
        target: "J314s",
        containerSize: 994_138_296_320,
        containerCeiling: 994_138_296_320,
        physicalStoreSize: 994_662_584_320,
        freeBytes: 400_000_000_000,
        minimumBytes: 300_000_000_000
      ).inspect()
      XCTAssertEqual(sub1GiB.storage.trappedContainerBytes, 500 * 1_048_576)

      let issue196 = try makeInspector(
        target: "J314s",
        containerSize: 842_663_104_512,
        containerCeiling: 842_663_104_512,
        physicalStoreSize: 994_662_584_320,
        freeBytes: 250_000_000_000,
        minimumBytes: 600_000_000_000
      ).inspect()
      XCTAssertEqual(issue196.storage.trappedContainerBytes, 151_999_479_808)
      XCTAssertEqual(issue196.storage.containerCeilingBytes, 842_663_104_512)
      XCTAssertEqual(issue196.storage.physicalStoreSizeBytes, 994_662_584_320)
    }

    func testTrappedContainerUsesCapacityCeilingEvenWhenAPFSContainerSizeDiffers() throws {
      let result = try makeInspector(
        target: "J314s",
        containerSize: 994_662_584_320,
        containerCeiling: 842_663_104_512,
        physicalStoreSize: 994_662_584_320,
        freeBytes: 250_000_000_000,
        minimumBytes: 600_000_000_000
      ).inspect()
      XCTAssertEqual(result.storage.trappedContainerBytes, 151_999_479_808)
    }

    func testTrappedContainerAcceptsMinimumSizePreferredEqualToPhysicalStoreAboveCeiling() throws {
      // Observed on real macOS 27.2.1 when a trapped container is near full:
      // MinimumSizePreferred clamps to PhysicalStore.Size (P > C == APFSContainerSize).
      let result = try makeInspector(
        target: "J416c",
        containerSize: 8_000_000_000,
        containerCeiling: 8_000_000_000,
        physicalStoreSize: 10_790_264_832,
        freeBytes: 672_407_552,
        minimumBytes: 10_790_264_832
      ).inspect()
      XCTAssertEqual(result.storage.trappedContainerBytes, 2_790_264_832)
      XCTAssertEqual(result.storage.shrinkableBytes, 0)

      // Non-trapped inconsistent report (P == C == 10 GB, APFSContainerSize == 8 GB,
      // MinimumSizePreferred == 10 GB) MUST still fail closed.
      let inconsistentNonTrapped = makeInspector(
        target: "J416c",
        containerSize: 8_000_000_000,
        containerCeiling: 10_000_000_000,
        physicalStoreSize: 10_000_000_000,
        freeBytes: 2_000_000_000,
        minimumBytes: 10_000_000_000
      )
      XCTAssertThrowsError(try inconsistentNonTrapped.inspect()) {
        XCTAssertEqual(
          $0 as? AppleSiliconHostInspectionError,
          .unsupportedStorage("invalid-apfs-size-relationship")
        )
      }
    }

    func testPhysicalStoreSmallerThanCeilingOrInvalidStoreInfoFailsClosed() {
      let inverted = makeInspector(
        target: "J314s",
        containerSize: 1_000,
        containerCeiling: 1_000,
        physicalStoreSize: 900,
        freeBytes: 500,
        minimumBytes: 600
      )
      XCTAssertThrowsError(try inverted.inspect()) {
        XCTAssertEqual(
          $0 as? AppleSiliconHostInspectionError,
          .unsupportedStorage("invalid-apfs-size-relationship")
        )
      }

      let missingSize = makeInspector(
        target: "J314s",
        physicalStoreOverride: propertyList(["DeviceIdentifier": "disk0s2"])
      )
      XCTAssertThrowsError(try missingSize.inspect()) {
        XCTAssertEqual(
          $0 as? AppleSiliconHostInspectionError,
          .invalidCommandResponse("diskutil.Size")
        )
      }

      let nonNumericSize = makeInspector(
        target: "J314s",
        physicalStoreOverride: propertyList(["Size": "994662584320"])
      )
      XCTAssertThrowsError(try nonNumericSize.inspect()) {
        XCTAssertEqual(
          $0 as? AppleSiliconHostInspectionError,
          .invalidCommandResponse("diskutil.Size")
        )
      }

      let zeroSize = makeInspector(
        target: "J314s",
        physicalStoreSize: 0
      )
      XCTAssertThrowsError(try zeroSize.inspect()) {
        XCTAssertEqual(
          $0 as? AppleSiliconHostInspectionError,
          .unsupportedStorage("invalid-apfs-size-relationship")
        )
      }

      let failedStoreInfo = makeInspector(
        target: "J314s",
        physicalStoreFails: true
      )
      XCTAssertThrowsError(try failedStoreInfo.inspect()) {
        XCTAssertEqual(
          $0 as? AppleSiliconHostInspectionError,
          .commandFailed("diskutil-info-physical-store", 1)
        )
      }
    }

    func testTrappedTopologyDistinguishesDirectTrailingGapMiddlePartitionsAndUnreadable() {
      let threePartList = propertyList([
        "AllDisksAndPartitions": [
          [
            "DeviceIdentifier": "disk0",
            "Partitions": [
              ["DeviceIdentifier": "disk0s1", "Content": "Apple_APFS_ISC"],
              ["DeviceIdentifier": "disk0s2", "Content": "Apple_APFS"],
              ["DeviceIdentifier": "disk0s3", "Content": "Apple_APFS_Recovery"],
            ],
          ]
        ]
      ])

      let directNoGap = makeInspector(
        target: "J314s",
        internalDisks: threePartList,
        partitionInfos: [
          "disk0s2": propertyList([
            "DeviceIdentifier": "disk0s2",
            "PartitionMapPartitionOffset": 524_312_576,
            "Size": 994_662_584_320,
          ]),
          "disk0s3": propertyList([
            "DeviceIdentifier": "disk0s3",
            "PartitionMapPartitionOffset": 524_312_576 + 994_662_584_320,
            "Size": 5_368_709_120,
          ]),
        ]
      )
      XCTAssertEqual(
        directNoGap.trappedTopology(physicalStoreIdentifier: "disk0s2"),
        .directToRecovery(trailingFreeBytes: 0)
      )

      let directWith2GiBGap = makeInspector(
        target: "J314s",
        internalDisks: threePartList,
        partitionInfos: [
          "disk0s2": propertyList([
            "DeviceIdentifier": "disk0s2",
            "PartitionMapPartitionOffset": 524_312_576,
            "Size": 500_000_000_000,
          ]),
          "disk0s3": propertyList([
            "DeviceIdentifier": "disk0s3",
            "PartitionMapPartitionOffset": 524_312_576 + 500_000_000_000 + (2 << 30),
            "Size": 5_368_709_120,
          ]),
        ]
      )
      XCTAssertEqual(
        directWith2GiBGap.trappedTopology(physicalStoreIdentifier: "disk0s2"),
        .directToRecovery(trailingFreeBytes: 2 << 30)
      )

      let withOmarchy = makeInspector(
        target: "J314s",
        internalDisks: propertyList([
          "AllDisksAndPartitions": [
            [
              "DeviceIdentifier": "disk0",
              "Partitions": [
                ["DeviceIdentifier": "disk0s1", "Content": "Apple_APFS_ISC"],
                ["DeviceIdentifier": "disk0s2", "Content": "Apple_APFS"],
                ["DeviceIdentifier": "disk0s3", "Content": "Apple_APFS"],
                ["DeviceIdentifier": "disk0s4", "Content": "EFI"],
                ["DeviceIdentifier": "disk0s5", "Content": "Apple_APFS_Recovery"],
              ],
            ]
          ]
        ])
      )
      XCTAssertEqual(
        withOmarchy.trappedTopology(physicalStoreIdentifier: "disk0s2"),
        .middlePartitionsPresent
      )

      let extraAfterRecovery = makeInspector(
        target: "J314s",
        internalDisks: propertyList([
          "AllDisksAndPartitions": [
            [
              "DeviceIdentifier": "disk0",
              "Partitions": [
                ["DeviceIdentifier": "disk0s1", "Content": "Apple_APFS_ISC"],
                ["DeviceIdentifier": "disk0s2", "Content": "Apple_APFS"],
                ["DeviceIdentifier": "disk0s3", "Content": "Apple_APFS_Recovery"],
                ["DeviceIdentifier": "disk0s4", "Content": "Linux Filesystem"],
              ],
            ]
          ]
        ])
      )
      XCTAssertEqual(
        extraAfterRecovery.trappedTopology(physicalStoreIdentifier: "disk0s2"),
        .unexpectedLayout
      )

      let missingRecoveryIdentifier = makeInspector(
        target: "J314s",
        internalDisks: propertyList([
          "AllDisksAndPartitions": [
            [
              "DeviceIdentifier": "disk0",
              "Partitions": [
                ["DeviceIdentifier": "disk0s1", "Content": "Apple_APFS_ISC"],
                ["DeviceIdentifier": "disk0s2", "Content": "Apple_APFS"],
                ["Content": "Apple_APFS_Recovery"],
              ],
            ]
          ]
        ])
      )
      XCTAssertEqual(
        missingRecoveryIdentifier.trappedTopology(physicalStoreIdentifier: "disk0s2"),
        .unreadable
      )

      let failedList = makeInspector(target: "J314s", internalDisks: nil)
      XCTAssertEqual(
        failedList.trappedTopology(physicalStoreIdentifier: "disk0s2"),
        .unreadable
      )

      let missingRecoveryOffset = makeInspector(
        target: "J314s",
        internalDisks: threePartList,
        partitionInfos: [
          "disk0s2": propertyList([
            "DeviceIdentifier": "disk0s2",
            "PartitionMapPartitionOffset": 524_312_576,
            "Size": 500_000_000_000,
          ])
        ]
      )
      XCTAssertEqual(
        missingRecoveryOffset.trappedTopology(physicalStoreIdentifier: "disk0s2"),
        .unreadable
      )
    }

    func testReadOnlyCommandRunnerTerminatesWedgedAndChattySubprocessesWithinTimeout() throws {
      let runner = FoundationReadOnlyMacCommandRunner(timeout: 0.3)

      let sleepStart = Date()
      XCTAssertThrowsError(
        try runner.runExecutable("/bin/sleep", arguments: ["30"], auditName: "test-sleep")
      ) { error in
        XCTAssertEqual(
          error as? AppleSiliconHostInspectionError,
          .commandTimedOut("test-sleep", 0.3)
        )
      }
      XCTAssertLessThan(Date().timeIntervalSince(sleepStart), 1.5)

      let yesStart = Date()
      XCTAssertThrowsError(
        try runner.runExecutable("/usr/bin/yes", arguments: [], auditName: "test-yes")
      ) { error in
        XCTAssertEqual(
          error as? AppleSiliconHostInspectionError,
          .commandTimedOut("test-yes", 0.3)
        )
      }
      XCTAssertLessThan(Date().timeIntervalSince(yesStart), 1.5)

      let fastOutput = try runner.runExecutable(
        "/bin/echo", arguments: ["ok"], auditName: "test-echo"
      )
      XCTAssertEqual(String(decoding: fastOutput, as: UTF8.self), "ok\n")
    }

    func testNeoInspectionRemainsCatalogGated() throws {
      let result = try makeInspector(model: "Mac17,5", chip: "Apple A18 Pro", target: "J700")
        .inspect()
      XCTAssertEqual(result.identity.deviceIdentifier, "apple,j700")
      XCTAssertEqual(result.identity.chip, "Apple A18 Pro")
      XCTAssertEqual(result.eligibility, .requiresSignedCatalog)
    }

    func testM4InspectionRemainsCatalogGated() throws {
      let inspector = makeInspector(
        model: "Mac16,8",
        chip: "Apple M4 Pro",
        target: "J614s"
      )

      let result = try inspector.inspect()

      XCTAssertEqual(result.identity.deviceIdentifier, "apple,j614s")
      XCTAssertEqual(result.eligibility, .requiresSignedCatalog)
    }

    func testUnsafeContainerIdentifierStopsBeforeLimitsQuery() {
      let commands = FixtureReadOnlyCommandRunner(
        root: propertyList([
          "APFSContainerReference": "disk3;eraseDisk"
        ]),
        limits: Data(),
        apfsList: Data(),
        physicalStore: Data(),
        internalDisks: nil,
        power: Data("Now drawing from 'AC Power'\n".utf8)
      )
      let inspector = AppleSiliconHostInspector(
        hardware: FixtureHardwarePropertyReader(values: [
          "hw.model": "MacBookPro18,3",
          "machdep.cpu.brand_string": "Apple M1 Pro",
          "hw.targettype": "J314s",
        ]),
        commands: commands,
        operatingSystem: FixtureOperatingSystemVersionReader()
      )

      XCTAssertThrowsError(try inspector.inspect()) {
        XCTAssertEqual(
          $0 as? AppleSiliconHostInspectionError,
          .unsafeContainerIdentifier("disk3;eraseDisk")
        )
      }
    }

    func testInvalidTargetTypeFailsClosed() {
      let inspector = makeInspector(target: "J314s;touch")

      XCTAssertThrowsError(try inspector.inspect()) {
        XCTAssertEqual(
          $0 as? AppleSiliconHostInspectionError,
          .invalidHardwareProperty("hw.targettype")
        )
      }
    }

    func testLiveInspectionIsReadOnlyAndReturnsCoherentHostState() throws {
      let model = try SysctlHardwarePropertyReader().string(named: "hw.model")
      try XCTSkipIf(
        model.hasPrefix("VirtualMac"),
        "Physical Mac identity and internal-storage checks require real Apple Silicon hardware."
      )
      let result = try AppleSiliconHostInspector().inspect()

      XCTAssertTrue(result.identity.model.hasPrefix("Mac"))
      if result.identity.deviceIdentifier == "apple,j700" {
        XCTAssertEqual(result.identity.chip, "Apple A18 Pro")
      } else {
        XCTAssertTrue(result.identity.chip.hasPrefix("Apple M"))
      }
      XCTAssertTrue(result.identity.deviceIdentifier.hasPrefix("apple,"))
      XCTAssertFalse(result.macOSVersion.isEmpty)
      XCTAssertTrue(result.storage.isInternal)
      XCTAssertGreaterThan(result.storage.containerSizeBytes, 0)
      XCTAssertLessThanOrEqual(
        result.storage.minimumPreferredSizeBytes,
        result.storage.containerSizeBytes
      )
    }

    private func makeInspector(
      model: String = "MacBookPro18,3",
      chip: String = "Apple M1 Pro",
      target: String,
      containerSize: UInt64 = 1_000,
      containerCeiling: UInt64? = nil,
      physicalStoreSize: UInt64? = nil,
      freeBytes: UInt64 = 500,
      minimumBytes: UInt64 = 600,
      physicalStoreOverride: Data? = nil,
      physicalStoreFails: Bool = false,
      internalDisks: Data? = nil,
      partitionInfos: [String: Data] = [:]
    ) -> AppleSiliconHostInspector {
      let ceiling = containerCeiling ?? containerSize
      let storeSize = physicalStoreSize ?? containerSize
      let storePlist =
        physicalStoreOverride
        ?? propertyList([
          "DeviceIdentifier": "disk0s2",
          "Size": storeSize,
        ])
      return AppleSiliconHostInspector(
        hardware: FixtureHardwarePropertyReader(values: [
          "hw.model": model,
          "machdep.cpu.brand_string": chip,
          "hw.targettype": target,
        ]),
        commands: FixtureReadOnlyCommandRunner(
          root: propertyList([
            "APFSContainerReference": "disk3",
            "APFSPhysicalStores": [["APFSPhysicalStore": "disk0s2"]],
            "APFSContainerSize": containerSize,
            "APFSContainerFree": freeBytes,
            "Internal": true,
            "FileVault": true,
          ]),
          limits: propertyList(["MinimumSizePreferred": minimumBytes]),
          apfsList: propertyList([
            "Containers": [
              [
                "ContainerReference": "disk3",
                "CapacityCeiling": ceiling,
              ]
            ]
          ]),
          physicalStore: physicalStoreFails ? nil : storePlist,
          partitionInfos: partitionInfos,
          internalDisks: internalDisks,
          power: Data("Now drawing from 'AC Power'\n".utf8)
        ),
        operatingSystem: FixtureOperatingSystemVersionReader()
      )
    }
  }

  final class APFSSnapshotInspectorTests: XCTestCase {
    func testLimitingTimeMachineSnapshotSurvivesAnotherVolumeQueryFailure() {
      let commands = snapshotRunner(
        volumes: ["disk9s1", "disk9s5"],
        snapshots: [
          "disk9s5": propertyList([
            "Snapshots": [
              [
                "SnapshotName": "com.apple.TimeMachine.2000-01-01-000000.local",
                "LimitingContainerShrink": true,
                "Purgeable": true,
              ]
            ]
          ])
        ]
      )

      XCTAssertEqual(
        APFSSnapshotInspector(commands: commands).constraint(in: storage()),
        .timeMachine
      )
    }

    func testSystemConstraintDoesNotBlameUnrelatedTimeMachineSnapshot() {
      let commands = snapshotRunner(snapshots: [
        "disk9s5": propertyList([
          "Snapshots": [
            [
              "SnapshotName": "com.apple.TimeMachine.2000-01-01-000000.local",
              "LimitingContainerShrink": false,
            ],
            [
              "SnapshotName": "com.apple.os.update-synthetic",
              "LimitingContainerShrink": true,
            ],
          ]
        ])
      ])

      XCTAssertEqual(
        APFSSnapshotInspector(commands: commands).constraint(in: storage()),
        .other
      )
    }

    func testSnapshotPresenceOrMalformedLimitFlagDoesNotProveAConstraint() {
      let commands = snapshotRunner(snapshots: [
        "disk9s5": propertyList([
          "Snapshots": [
            ["SnapshotName": "com.apple.TimeMachine.2000-01-01-000000.local"],
            [
              "SnapshotName": "com.apple.TimeMachine.2000-01-02-000000.local",
              "LimitingContainerShrink": 1,
            ],
            [
              "SnapshotName": "com.apple.TimeMachine.2000-01-03-000000.local",
              "LimitingContainerShrink": "true",
            ],
          ]
        ])
      ])

      XCTAssertNil(APFSSnapshotInspector(commands: commands).constraint(in: storage()))
    }

    func testLimitingSnapshotWithUnknownNameUsesGeneralDiagnosis() {
      let commands = snapshotRunner(snapshots: [
        "disk9s5": propertyList([
          "Snapshots": [
            [
              "SnapshotName": "com.apple.TimeMachine.synthetic.backup",
              "LimitingContainerShrink": true,
            ]
          ]
        ])
      ])

      XCTAssertEqual(
        APFSSnapshotInspector(commands: commands).constraint(in: storage()),
        .other
      )
    }

    func testFailedOrUnsupportedQueriesLeaveDiagnosisUnknown() {
      let runners = [
        SnapshotCommandRunner(volumes: nil, snapshots: [:]),
        SnapshotCommandRunner(volumes: Data("unsupported".utf8), snapshots: [:]),
        snapshotRunner(snapshots: [:]),
        snapshotRunner(snapshots: ["disk9s5": Data("invalid plist".utf8)]),
        snapshotRunner(snapshots: ["disk9s5": propertyList([:])]),
      ]

      for commands in runners {
        XCTAssertNil(APFSSnapshotInspector(commands: commands).constraint(in: storage()))
      }
    }

    func testExternalOrDifferentContainerCannotSupplySnapshotEvidence() {
      let snapshots = [
        "disk9s5": propertyList([
          "Snapshots": [["LimitingContainerShrink": true]]
        ])
      ]
      let commands = snapshotRunner(snapshots: snapshots)
      XCTAssertNil(
        APFSSnapshotInspector(commands: commands).constraint(in: storage(isInternal: false))
      )
      let otherContainer = snapshotRunner(container: "disk8", snapshots: snapshots)
      XCTAssertNil(
        APFSSnapshotInspector(commands: otherContainer).constraint(in: storage())
      )
    }

    func testUnsafeVolumeIdentifierIsRejectedBeforeSnapshotQuery() {
      for unsafe in ["disk", "disk9", "disk9s", "diskss5", "disk9s5;eraseDisk"] {
        let commands = snapshotRunner(
          volumes: [unsafe],
          snapshots: [
            unsafe: propertyList(["Snapshots": [["LimitingContainerShrink": true]]])
          ]
        )

        XCTAssertNil(APFSSnapshotInspector(commands: commands).constraint(in: storage()))
      }

    }

    private func storage(isInternal: Bool = true) -> APFSStorageInspection {
      APFSStorageInspection(
        containerIdentifier: "disk9",
        physicalStoreIdentifier: "disk0s2",
        isInternal: isInternal,
        containerSizeBytes: 1_000,
        containerFreeBytes: 200,
        minimumPreferredSizeBytes: 1_000
      )
    }

    private func snapshotRunner(
      container: String = "disk9",
      volumes: [String] = ["disk9s5"],
      snapshots: [String: Data]
    ) -> SnapshotCommandRunner {
      SnapshotCommandRunner(
        volumes: propertyList([
          "Containers": [
            [
              "ContainerReference": container,
              "Volumes": volumes.map { ["DeviceIdentifier": $0] },
            ]
          ]
        ]),
        snapshots: snapshots
      )
    }
  }

  private struct SnapshotCommandRunner: ReadOnlyMacCommandRunning {
    let volumes: Data?
    let snapshots: [String: Data]

    func run(_ command: ReadOnlyMacCommand) throws -> Data {
      let response: Data?
      switch command {
      case .apfsVolumes:
        response = volumes
      case .apfsSnapshots(let volume):
        response = snapshots[volume.rawValue]
      default:
        XCTFail("Snapshot diagnostics must use only APFS list and listSnapshots.")
        response = nil
      }
      guard let response else {
        throw AppleSiliconHostInspectionError.commandFailed(command.auditName, 1)
      }
      return response
    }
  }

  private struct FixtureHardwarePropertyReader: HardwarePropertyReading {
    let values: [String: String]

    func string(named name: String) throws -> String {
      guard let value = values[name] else {
        throw AppleSiliconHostInspectionError.hardwarePropertyUnavailable(name)
      }
      return value
    }
  }

  private struct FixtureReadOnlyCommandRunner: ReadOnlyMacCommandRunning {
    let root: Data
    let limits: Data
    let apfsList: Data
    let physicalStore: Data?
    var partitionInfos: [String: Data] = [:]
    let internalDisks: Data?
    let power: Data

    func run(_ command: ReadOnlyMacCommand) throws -> Data {
      switch command {
      case .rootDiskInfo:
        root
      case .apfsResizeLimits:
        limits
      case .apfsVolumes:
        apfsList
      case .physicalStoreInfo(let identifier):
        if let specific = partitionInfos[identifier.rawValue] {
          specific
        } else if partitionInfos.isEmpty, let physicalStore {
          physicalStore
        } else {
          throw AppleSiliconHostInspectionError.commandFailed(command.auditName, 1)
        }
      case .internalPhysicalDisks:
        if let internalDisks {
          internalDisks
        } else {
          throw AppleSiliconHostInspectionError.commandFailed(command.auditName, 1)
        }
      case .apfsSnapshots:
        throw AppleSiliconHostInspectionError.commandFailed(command.auditName, 1)
      case .powerSource:
        power
      }
    }
  }

  private struct FixtureOperatingSystemVersionReader:
    OperatingSystemVersionReading
  {
    func versionString() -> String {
      "Version 15.6 (Build 24G84)"
    }
  }

  private func propertyList(_ values: [String: Any]) -> Data {
    try! PropertyListSerialization.data(
      fromPropertyList: values,
      format: .xml,
      options: 0
    )
  }
#endif
