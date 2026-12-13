#if os(macOS)
  import Foundation
  import XCTest
  @testable import OmarchyAppleInstallerTrustCore

  final class OmarchyRemovalTests: XCTestCase {
    typealias F = RemovalFixtures

    // MARK: Recognised layouts

    func testConvergedLayoutFromM2ReturnsAllFourPartitionsToMacOS() throws {
      let plan = try OmarchyRemovalPlan(disks: FakeRemovalDisk())
      XCTAssertEqual(plan.kind, .installation)
      XCTAssertEqual(plan.installation?.name, "Omarchy")
      XCTAssertEqual(
        plan.members.map(\.uuid),
        [F.convergedInstall.stub, F.convergedInstall.esp] + F.convergedInstall.linux)
      XCTAssertEqual(plan.reclaimBytes, 319_999_180_800)
      XCTAssertEqual(plan.targetMacOSBytes, 994_662_584_320)
    }

    func testANeoInstallWithItsMacos26StubIsRecognised() throws {
      let disk = FakeRemovalDisk(F.neoMacos26(), install: F.convergedInstall)
      let plan = try OmarchyRemovalPlan(disks: disk)
      XCTAssertEqual(plan.kind, .installation)
      XCTAssertEqual(
        plan.members.map(\.uuid),
        [F.convergedInstall.stub, F.convergedInstall.esp] + F.convergedInstall.linux)
    }

    func testANeoStubBootingAurorasJ700Stage1IsRecognised() throws {
      let disk = FakeRemovalDisk(F.neoMacos26(), install: F.convergedInstall)
      disk.files!.stubBootObject = Self.auroraStage1(esp: F.convergedInstall.esp.lowercased())
      let plan = try OmarchyRemovalPlan(disks: disk)
      XCTAssertEqual(plan.kind, .installation)
      XCTAssertEqual(
        plan.members.map(\.uuid),
        [F.convergedInstall.stub, F.convergedInstall.esp] + F.convergedInstall.linux)
    }

    /// aura's Mach-O fileset boot object (build/aura-boot.macho) as the engine's
    /// install_macho_stage1 fills it for an execute-window Mac: the Mach-O header,
    /// aura's version marker and the same config block as the J700 Stage 1.
    static func auraBootObject(
      esp: String, filetype: UInt32 = 12, marker: String = "##aura_ver##1.0.0b13-g703a0a92"
    ) -> Data {
      func le(_ value: UInt32) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
      }
      var image = Data(le(0xFEED_FACF) + le(0x0100_000C) + le(0xC000_0002) + le(filetype))
      image.append(Data(count: 16))
      image.append(Data(" aura \(marker)\0 ".utf8))
      let neo = auroraStage1(esp: esp)
      let start = neo.range(of: Data("AURORA-S1-CFG01\0".utf8))!.lowerBound
      image.append(neo[start...])
      return image
    }

    func testAnExecuteWindowStubBootingAurasMachOBootObjectIsRecognised() throws {
      // An M4 (J616s) install enrolls aura-boot.macho, not m1n1.
      let disk = FakeRemovalDisk(F.neoMacos26(), install: F.convergedInstall)
      disk.files!.stubBootObject = Self.auraBootObject(esp: F.convergedInstall.esp.lowercased())
      let plan = try OmarchyRemovalPlan(disks: disk)
      XCTAssertEqual(plan.kind, .installation)
      XCTAssertEqual(
        plan.members.map(\.uuid),
        [F.convergedInstall.stub, F.convergedInstall.esp] + F.convergedInstall.linux)
    }

    func testAnAuraBootObjectMustNameThisESP() {
      assertRejectedAuroraStage1(Self.auraBootObject(esp: F.id(77).lowercased()))
    }

    func testAForeignObjectIsStillRefused() {
      let esp = F.convergedInstall.esp.lowercased()
      for (name, object) in [
        // A Mach-O that is not a fileset, or carries no aura marker.
        ("a Mach-O executable", Self.auraBootObject(esp: esp, filetype: 2)),
        (
          "a fileset without aura's marker",
          Self.auraBootObject(esp: esp, marker: "##other_ver##1")
        ),
        // aura's marker and config block, but not a Mach-O.
        ("a raw image with aura's marker", Self.auraBootObject(esp: esp).dropFirst(32)),
      ] {
        let disk = FakeRemovalDisk(F.neoMacos26(), install: F.convergedInstall)
        disk.files!.stubBootObject = Data(object)
        XCTAssertThrowsError(try OmarchyRemovalPlan(disks: disk), name) { error in
          XCTAssertTrue(
            (error as? RemovalFailure)?.message.contains(
              "the boot object in its startup container isn’t m1n1 or aura’s Mach-O boot object"
            ) ?? false,
            "\(name): \(error)")
        }
      }
    }

    func testAnAuroraStage1MustNameThisESP() {
      assertRejectedAuroraStage1(Self.auroraStage1(esp: F.id(77).lowercased()))
    }

    func testAnAuroraStage1MustHaveAValidCRC() {
      assertRejectedAuroraStage1(
        Self.auroraStage1(esp: F.convergedInstall.esp.lowercased(), corruptCRC: true))
    }

    func testAnAuroraStage1MustUseASupportedConfigVersion() {
      assertRejectedAuroraStage1(
        Self.auroraStage1(esp: F.convergedInstall.esp.lowercased(), version: 2))
    }

    func testAnAuroraStage1MustContainExactlyOneConfigBlock() {
      let image = Self.auroraStage1(esp: F.convergedInstall.esp.lowercased())
      assertRejectedAuroraStage1(image + image)
    }

    private func assertRejectedAuroraStage1(
      _ bootObject: Data, file: StaticString = #filePath, line: UInt = #line
    ) {
      let disk = FakeRemovalDisk(F.neoMacos26(), install: F.convergedInstall)
      disk.files!.stubBootObject = bootObject
      do {
        _ = try OmarchyRemovalPlan(disks: disk)
        XCTFail("Invalid Aurora Stage 1 was accepted", file: file, line: line)
      } catch {
        XCTAssertTrue(
          (error as? RemovalFailure)?.message.contains(
            "the m1n1 boot object in its startup container doesn’t point to this EFI partition")
            ?? false, "\(error)", file: file, line: line)
      }
    }

    /// Aurora's J700 Stage 1 as aurora-silicon/m1n1 tools/fill_stage1_config.py
    /// fills it: asahi's m1n1 version marker, one config block, a STACKBOT tail.
    static func auroraStage1(esp: String, version: UInt32 = 1, corruptCRC: Bool = false) -> Data {
      func le(_ value: UInt32) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
      }
      var body = le(version) + le(5000)
      body += Array(esp.utf8) + [UInt8](repeating: 0, count: 40 - esp.utf8.count)
      let path = Array(";m1n1/boot.bin".utf8)
      body += path + [UInt8](repeating: 0, count: 192 - path.count)
      var image = Data("m1n1 stage 1 ##m1n1_ver##v1.6.1\0 code STACKBOT data ".utf8)
      image.append(Data("AURORA-S1-CFG01\0".utf8))
      image.append(contentsOf: body + le(RemovalEvidence.crc32(body) ^ (corruptCRC ? 1 : 0)))
      image.append(Data(" more code STACKBOT".utf8))
      return image
    }

    func testOlderOmarchyMacInstallIsRecognisedWithItsOneRootPartition() throws {
      let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
      let plan = try OmarchyRemovalPlan(disks: disk)
      XCTAssertEqual(plan.installation?.name, "Asahi Alarm Minimal")
      XCTAssertEqual(plan.members.map(\.identifier), ["disk0s3", "disk0s4", "disk0s5"])
      XCTAssertEqual(plan.reclaimBytes, 32_800_505_856)
      XCTAssertEqual(
        plan.summary,
        "The Asahi Alarm Minimal installation was found. Removing it deletes it permanently and reallocates the space back to macOS."
      )
      let ticket = plan.ticket(id: UUID())
      XCTAssertEqual(ticket.confirmation, "delete omarchy installation and data")
      XCTAssertEqual(
        ticket.deletions,
        [
          OmarchyRemovalItem(
            title: "Startup container “Asahi Alarm Minimal”", detail: "disk0s3 · APFS",
            bytes: 2_499_805_184),
          OmarchyRemovalItem(
            title: "EFI partition “EFI - ASAHI”", detail: "disk0s4", bytes: 524_288_000),
          OmarchyRemovalItem(title: "Linux partition", detail: "disk0s5", bytes: 29_776_412_672),
        ])
      XCTAssertEqual(
        ticket.kept.map(\.title),
        ["macOS “Macintosh HD”", "Apple system container", "Apple Recovery"])
      XCTAssertEqual(ticket.kept[0].detail, "disk0s2 · grows to 494.4 GB")
      XCTAssertTrue(ticket.notes.isEmpty)
    }

    func testFedoraInstallWithTrailingFreeSpaceReclaimsEverythingUpToRecovery() throws {
      let plan = try OmarchyRemovalPlan(
        disks: FakeRemovalDisk(F.fedora(), install: F.fedoraInstall))
      XCTAssertEqual(plan.members.count, 4)
      XCTAssertEqual(
        plan.reclaimBytes, 2_499_805_184 + 524_288_000 + 1_073_741_824 + 70_000_000_000)
      XCTAssertNil(plan.ticket(id: UUID()).verifiedOmarchy)
    }

    func testVerifiedOmarchyProvenanceRequiresValidatedBoundMarkersNotJustVolumeName() throws {
      let validConf = try InstallConf(encrypt: true, lane: "stable").serializedData
      let validRecoveryPlist = Data(
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
          <key>CFBundleIdentifier</key>
          <string>\(RecoveryTemplateIdentity.identifier)</string>
        </dict>
        </plist>
        """.utf8)
      let wrongBundlePlist = Data(
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
          <key>CFBundleIdentifier</key>
          <string>com.example.other.recovery</string>
        </dict>
        </plist>
        """.utf8)

      func installConfig(
        volumeName: String = "Omarchy",
        systemUUID: String,
        groupUUID: String,
        espUUID: String
      ) -> Data {
        Data(
          """
          {
            "schema": 2,
            "volumeName": "\(volumeName)",
            "systemUUID": "\(systemUUID)",
            "groupUUID": "\(groupUUID)",
            "prebootUUID": "\(F.id(714))",
            "espUUID": "\(espUUID)",
            "bootMode": "raw",
            "stage2Path": "m1n1/boot.bin",
            "bootstrap": null
          }
          """.utf8)
      }

      let convergedSystemUUID = try XCTUnwrap(
        F.converged().containers.first { $0.storeUUID == F.convergedInstall.stub }?.volumes
          .first { $0.roles == ["System"] }?.uuid)
      let validStubConfig = installConfig(
        systemUUID: convergedSystemUUID,
        groupUUID: F.convergedInstall.group,
        espUUID: F.convergedInstall.esp)

      // 1. A generic Asahi install whose APFS volume is named "Omarchy" has no
      //    Omarchy ESP config or Recovery app, so verifiedOmarchy stays nil.
      let genericNamedOmarchy = FakeRemovalDisk()
      XCTAssertNil(
        try OmarchyRemovalPlan(disks: genericNamedOmarchy).ticket(id: UUID()).verifiedOmarchy)

      // 2. Garbage / unparseable omarchy/install.conf must not qualify.
      let garbageESPConfig = FakeRemovalDisk()
      garbageESPConfig.files?.espOmarchyInstallConf = Data(
        "step2.sh=/Volumes/EFI/omarchy/step2.sh\n".utf8)
      XCTAssertNil(
        try OmarchyRemovalPlan(disks: garbageESPConfig).ticket(id: UUID()).verifiedOmarchy)

      // 3. Valid InstallConf on the bound ESP proves Omarchy provenance.
      let withESPConfig = FakeRemovalDisk()
      withESPConfig.files?.espOmarchyInstallConf = validConf
      XCTAssertEqual(
        try OmarchyRemovalPlan(disks: withESPConfig).ticket(id: UUID()).verifiedOmarchy, true)

      // 4. Target-bound install-config.json + Omarchy Recovery Info.plist proves provenance.
      let withRecoveryApp = FakeRemovalDisk()
      withRecoveryApp.files?.stubInstallConfig = validStubConfig
      withRecoveryApp.files?.stubRecoveryAppInfoPlist = validRecoveryPlist
      XCTAssertEqual(
        try OmarchyRemovalPlan(disks: withRecoveryApp).ticket(id: UUID()).verifiedOmarchy, true)

      // 5. Mismatched UUIDs in install-config.json (copied/stale app) must NOT qualify.
      for mismatched in [
        installConfig(
          systemUUID: F.id(999), groupUUID: F.convergedInstall.group,
          espUUID: F.convergedInstall.esp),
        installConfig(
          systemUUID: convergedSystemUUID, groupUUID: F.id(999), espUUID: F.convergedInstall.esp),
        installConfig(
          systemUUID: convergedSystemUUID, groupUUID: F.convergedInstall.group, espUUID: F.id(999)),
      ] {
        let stale = FakeRemovalDisk()
        stale.files?.stubInstallConfig = mismatched
        stale.files?.stubRecoveryAppInfoPlist = validRecoveryPlist
        XCTAssertNil(try OmarchyRemovalPlan(disks: stale).ticket(id: UUID()).verifiedOmarchy)
      }

      // 6. Missing or wrong CFBundleIdentifier in Info.plist must NOT qualify.
      let missingPlist = FakeRemovalDisk()
      missingPlist.files?.stubInstallConfig = validStubConfig
      XCTAssertNil(
        try OmarchyRemovalPlan(disks: missingPlist).ticket(id: UUID()).verifiedOmarchy)

      let wrongPlist = FakeRemovalDisk()
      wrongPlist.files?.stubInstallConfig = validStubConfig
      wrongPlist.files?.stubRecoveryAppInfoPlist = wrongBundlePlist
      XCTAssertNil(
        try OmarchyRemovalPlan(disks: wrongPlist).ticket(id: UUID()).verifiedOmarchy)

      // 7. Malformed schema-2 install-config.json (fractional schema 2.5, missing
      //    required fields, mismatched stage2Path) must NOT qualify.
      let fractionalSchema = Data(
        """
        {
          "schema": 2.5,
          "volumeName": "Omarchy",
          "systemUUID": "\(convergedSystemUUID)",
          "groupUUID": "\(F.convergedInstall.group)",
          "prebootUUID": "\(F.id(714))",
          "espUUID": "\(F.convergedInstall.esp)",
          "bootMode": "raw",
          "stage2Path": "m1n1/boot.bin",
          "bootstrap": null
        }
        """.utf8)
      let missingRequiredFields = Data(
        """
        {
          "schema": 2,
          "volumeName": "Omarchy",
          "systemUUID": "\(convergedSystemUUID)",
          "groupUUID": "\(F.convergedInstall.group)",
          "espUUID": "\(F.convergedInstall.esp)"
        }
        """.utf8)
      let wrongStage2 = Data(
        """
        {
          "schema": 2,
          "volumeName": "Omarchy",
          "systemUUID": "\(convergedSystemUUID)",
          "groupUUID": "\(F.convergedInstall.group)",
          "prebootUUID": "\(F.id(714))",
          "espUUID": "\(F.convergedInstall.esp)",
          "bootMode": "raw",
          "stage2Path": "m1n1/boot-ctxr.bin",
          "bootstrap": null
        }
        """.utf8)
      for malformed in [fractionalSchema, missingRequiredFields, wrongStage2] {
        let disk = FakeRemovalDisk()
        disk.files?.stubInstallConfig = malformed
        disk.files?.stubRecoveryAppInfoPlist = validRecoveryPlist
        XCTAssertNil(try OmarchyRemovalPlan(disks: disk).ticket(id: UUID()).verifiedOmarchy)
      }

      // 8. A non-Omarchy volume name still leaves verifiedOmarchy nil even with valid ESP config.
      let alarmWithMarker = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
      alarmWithMarker.files?.espOmarchyInstallConf = validConf
      XCTAssertNil(
        try OmarchyRemovalPlan(disks: alarmWithMarker).ticket(id: UUID()).verifiedOmarchy)
    }

    func testUEFIOnlyInstallIsRemovableAndWarnsAboutExternalSystems() throws {
      let plan = try OmarchyRemovalPlan(
        disks: FakeRemovalDisk(F.uefiOnly(), install: F.uefiInstall))
      XCTAssertEqual(plan.members.map(\.identifier), ["disk0s3", "disk0s4"])
      XCTAssertEqual(
        plan.ticket(id: UUID()).notes,
        [
          "This installation has no Linux partitions of its own. If a Linux system elsewhere, for example on an external disk, starts through it, that system won’t start after removal. Its data isn’t touched."
        ])
    }

    func testFreeSpaceOnlyIsOfferedAsGrowOnlyWithItsOwnPhrase() throws {
      let plan = try OmarchyRemovalPlan(disks: FakeRemovalDisk(F.freeSpaceOnly(), install: nil))
      XCTAssertEqual(plan.kind, .freeSpace)
      XCTAssertTrue(plan.members.isEmpty)
      XCTAssertEqual(plan.reclaimBytes, 32_800_505_856)
      XCTAssertEqual(
        plan.summary,
        "No installation was found, but 32.8 GB directly after macOS is unallocated. macOS can take it back. Nothing will be deleted."
      )
      let ticket = plan.ticket(id: UUID())
      XCTAssertEqual(ticket.confirmation, "return free space to macos")
      XCTAssertTrue(ticket.deletions.isEmpty)
    }

    func testFreeSpaceOnlyIgnoresTheStartupSetting() throws {
      let disk = FakeRemovalDisk(F.freeSpaceOnly(), install: nil)
      disk.startupState = .unknown
      XCTAssertNoThrow(try OmarchyRemovalPlan(disks: disk))
    }

    func testFreeSpaceBeyondMacOSGrowthLimitIsRefused() {
      let disk = FakeRemovalDisk(F.freeSpaceOnly(), install: nil)
      disk.limitOverride = 461_584_287_744
      assertRefusal(
        disk,
        "32.8 GB directly after macOS is unallocated, but macOS reports it can only grow to 461.6 GB. Nothing was changed."
      )
    }

    func testSmallOrNoGapIsReportedAsNothingToDo() {
      assertRefusal(
        FakeRemovalDisk(F.snapshot(macOSSize: 400_000_000_000, [.free(500_000_000)]), install: nil),
        "No Omarchy installation, or other installation made with the Asahi installer, was found. 500.0 MB directly after macOS is unallocated; that’s too little to return, so it was left as it is. Nothing was changed."
      )
      assertRefusal(
        FakeRemovalDisk(F.snapshot(macOSSize: 400_000_000_000, []), install: nil),
        "No Omarchy installation, or other installation made with the Asahi installer, was found, and there’s no unallocated space after macOS. Nothing was changed."
      )
    }

    // MARK: Refusal fixtures

    func testForeignAPFSContainerIsRefusedByName() {
      assertRefusal(
        FakeRemovalDisk(F.foreignAPFS(), install: nil),
        "Found a partition that isn’t part of an installation made with the Asahi installer: disk0s3 (APFS container, 50.0 GB, volumes “Shared”). Removal only deletes partitions it can prove belong to one installation, so it stopped. Nothing was changed."
      )
    }

    func testWindowsPartitionIsRefusedByName() {
      assertRefusal(
        FakeRemovalDisk(F.windows(), install: nil),
        "Found a partition that isn’t part of an installation made with the Asahi installer: disk0s3 (Microsoft Basic Data, “BOOTCAMP”, 60.0 GB). Removal only deletes partitions it can prove belong to one installation, so it stopped. Nothing was changed."
      )
    }

    func testSecondMacOSIsRefused() {
      assertRefusal(
        FakeRemovalDisk(F.secondMacOS(), install: nil),
        "Found another system: disk0s3 (APFS container, 80.0 GB, volumes “Macintosh HD 2”, “Macintosh HD 2 - Data”, “Preboot”, “Recovery”, “VM”). It looks like another macOS installation, and removal never deletes one. Nothing was changed."
      )
    }

    func testFreeSpaceBehindAnotherPartitionIsRefusedAndExplained() {
      assertRefusal(
        FakeRemovalDisk(F.nonContiguousFree(), install: nil),
        "Found disk0s3 (Linux partition, 10.0 GB) without the startup container every installation made with the Asahi installer has. This looks like a partly removed installation, which needs a manual review. 32.8 GB of unallocated space isn’t directly after macOS: disk0s3 sits between them, so macOS can’t grow into it. Nothing was changed."
      )
    }

    func testInstallationNextToWindowsIsRefusedWithoutTouchingEither() {
      let snapshot = F.snapshot(
        macOSSize: 400_000_000_000,
        [
          .part(F.alarmInstall.stub, "Apple_APFS", 2_499_805_184),
          .part(F.alarmInstall.esp, "EFI", 524_288_000, name: "EFI - ASAHI"),
          .part(F.alarmInstall.linux[0], "Linux Filesystem", 29_776_412_672),
          .part(F.id(44), "Microsoft Basic Data", 60_000_000_000, name: "BOOTCAMP"),
        ], installs: [F.alarmInstall])
      let disk = FakeRemovalDisk(snapshot, install: F.alarmInstall)
      assertRefusal(
        disk,
        "Found a partition that isn’t part of an installation made with the Asahi installer: disk0s6 (Microsoft Basic Data, “BOOTCAMP”, 60.0 GB). Removal only deletes partitions it can prove belong to one installation, so it stopped. Nothing was changed."
      )
      XCTAssertEqual(disk.evidenceReads, 0)
    }

    func testTwoInstallationsAreRefused() {
      let snapshot = F.snapshot(
        macOSSize: 400_000_000_000,
        [
          .part(F.alarmInstall.stub, "Apple_APFS", 2_499_805_184),
          .part(F.alarmInstall.esp, "EFI", 524_288_000, name: "EFI - ASAHI"),
          .part(F.alarmInstall.linux[0], "Linux Filesystem", 29_776_412_672),
          .part(F.uefiInstall.stub, "Apple_APFS", 2_499_805_184),
          .part(F.uefiInstall.esp, "EFI", 500_170_752, name: "EFI - UEFI"),
        ], installs: [F.alarmInstall, F.uefiInstall])
      assertRefusal(
        FakeRemovalDisk(snapshot, install: F.alarmInstall),
        "Found more than one installation: disk0s3 (APFS container, 2.5 GB, volumes “Asahi Alarm Minimal”, “Asahi Alarm Minimal - Data”, “Preboot”, “Recovery”); disk0s6 (APFS container, 2.5 GB, volumes “UEFI boot”, “UEFI boot - Data”, “Preboot”, “Recovery”). Removal handles a single installation, so it stopped. Nothing was changed."
      )
    }

    func testPartlyRemovedInstallationIsRefused() {
      let snapshot = F.snapshot(
        macOSSize: 400_000_000_000,
        [
          .free(2_499_805_184),
          .part(F.alarmInstall.esp, "EFI", 524_288_000, name: "EFI - ASAHI"),
          .part(F.alarmInstall.linux[0], "Linux Filesystem", 29_776_412_672),
        ])
      assertRefusal(
        FakeRemovalDisk(snapshot, install: nil),
        "Found disk0s3 (EFI partition, “EFI - ASAHI”, 524.3 MB); disk0s4 (Linux partition, 29.8 GB) without the startup container every installation made with the Asahi installer has. This looks like a partly removed installation, which needs a manual review. Nothing was changed."
      )
    }

    func testUnexpectedPartitionShapesAreRefused() {
      let cases: [[F.Row]] = [
        // Startup container without its ESP.
        [.part(F.alarmInstall.stub, "Apple_APFS", 2_499_805_184)],
        // ESP not next to the startup container.
        [
          .part(F.alarmInstall.stub, "Apple_APFS", 2_499_805_184), .free(100_000_000),
          .part(F.alarmInstall.esp, "EFI", 524_288_000),
        ],
        // Three Linux partitions.
        [
          .part(F.alarmInstall.stub, "Apple_APFS", 2_499_805_184),
          .part(F.alarmInstall.esp, "EFI", 524_288_000),
          .part(F.id(5), "Linux Filesystem", 1_000_000_000),
          .part(F.id(6), "Linux Filesystem", 1_000_000_000),
          .part(F.id(7), "Linux Filesystem", 1_000_000_000),
        ],
        // ESP larger than 1 GiB.
        [
          .part(F.alarmInstall.stub, "Apple_APFS", 2_499_805_184),
          .part(F.alarmInstall.esp, "EFI", 2_000_000_000),
        ],
      ]
      for rows in cases {
        let disk = FakeRemovalDisk(
          F.snapshot(macOSSize: 400_000_000_000, rows, installs: [F.alarmInstall]),
          install: nil)
        XCTAssertThrowsError(try OmarchyRemovalPlan(disks: disk)) { error in
          XCTAssertTrue(
            (error as? RemovalFailure)?.message.hasPrefix(
              "Found a startup container, but the partitions with it don’t match one installation")
              == true, "\(error)")
        }
        XCTAssertEqual(disk.evidenceReads, 0)
      }
    }

    func testLUKSRetypedPartitionAndOddStubSizesAreRefused() {
      var luks = F.alarm()
      let root = luks.partitions[4]
      luks.partitions[4] = RemovalPartition(
        identifier: root.identifier, uuid: root.uuid,
        type: "CA7D7CCB-63ED-4C53-861C-1742536059CC", offset: root.offset, size: root.size,
        name: "")
      assertRefusal(
        FakeRemovalDisk(luks, install: F.alarmInstall),
        "Found a partition that isn’t part of an installation made with the Asahi installer: disk0s5 (CA7D7CCB-63ED-4C53-861C-1742536059CC, 29.8 GB). Removal only deletes partitions it can prove belong to one installation, so it stopped. Nothing was changed."
      )
      let grown = F.snapshot(
        macOSSize: 400_000_000_000,
        [
          .part(F.alarmInstall.stub, "Apple_APFS", 5_000_000_000),
          .part(F.alarmInstall.esp, "EFI", 524_288_000),
        ], installs: [F.alarmInstall])
      assertRefusalPrefix(FakeRemovalDisk(grown, install: nil), "Found another system:")
    }

    func testAStubWithAnUpdateVolumeMacOSAddedIsRecognised() throws {
      var snapshot = F.alarm()
      let index = snapshot.containers.firstIndex { $0.storeUUID == F.alarmInstall.stub }!
      let stub = snapshot.containers[index]
      let update = RemovalVolume(uuid: F.id(997), name: "Update", roles: ["Update"])
      snapshot.containers[index] = RemovalContainer(
        uuid: stub.uuid, storeUUID: stub.storeUUID, volumes: stub.volumes + [update])
      let plan = try OmarchyRemovalPlan(disks: FakeRemovalDisk(snapshot, install: F.alarmInstall))
      XCTAssertEqual(plan.kind, .installation)
      XCTAssertEqual(plan.members.first?.uuid, F.alarmInstall.stub)

      let second = RemovalVolume(uuid: F.id(996), name: "Update 2", roles: ["Update"])
      snapshot.containers[index] = RemovalContainer(
        uuid: stub.uuid, storeUUID: stub.storeUUID, volumes: stub.volumes + [update, second])
      assertRefusalPrefix(
        FakeRemovalDisk(snapshot, install: F.alarmInstall), "Found disk0s3 (APFS container, 2.5 GB")

      let grouped = RemovalVolume(
        uuid: F.id(997), name: "Update", roles: ["Update"], group: stub.volumes[0].group)
      snapshot.containers[index] = RemovalContainer(
        uuid: stub.uuid, storeUUID: stub.storeUUID, volumes: stub.volumes + [grouped])
      assertRefusalPrefix(
        FakeRemovalDisk(snapshot, install: F.alarmInstall), "Found disk0s3 (APFS container, 2.5 GB")
    }

    func testAStubWithAnUpdateVolumeIsRemovedStubFirst() throws {
      var snapshot = F.alarm()
      let index = snapshot.containers.firstIndex { $0.storeUUID == F.alarmInstall.stub }!
      let stub = snapshot.containers[index]
      snapshot.containers[index] = RemovalContainer(
        uuid: stub.uuid, storeUUID: stub.storeUUID,
        volumes: stub.volumes + [RemovalVolume(uuid: F.id(997), name: "Update", roles: ["Update"])])
      let disk = FakeRemovalDisk(snapshot, install: F.alarmInstall)
      let plan = try OmarchyRemovalPlan(disks: disk)
      var phases = [String]()
      try OmarchyRemovalExecutor(disks: disk).execute(plan) { phases.append($0) }
      XCTAssertEqual(disk.operations.first, "container:\(F.alarmInstall.stub)")
      XCTAssertEqual(disk.operations.last, "grow:\(F.mac)")
      XCTAssertEqual(phases.last, "complete")
      XCTAssertFalse(disk.state.partitions.contains { plan.members.contains($0) })
      XCTAssertFalse(disk.state.containers.contains { $0.storeUUID == F.alarmInstall.stub })
    }

    func testAnAuraMachOStubWithAnUpdateVolumeIsRecognisedAndRemovedStubFirst() throws {
      // An M4 (J616s) install that Software Update gave one ungrouped Update volume.
      var snapshot = F.neoMacos26()
      let index = snapshot.containers.firstIndex { $0.storeUUID == F.convergedInstall.stub }!
      let stub = snapshot.containers[index]
      snapshot.containers[index] = RemovalContainer(
        uuid: stub.uuid, storeUUID: stub.storeUUID,
        volumes: stub.volumes + [RemovalVolume(uuid: F.id(997), name: "Update", roles: ["Update"])])
      let disk = FakeRemovalDisk(snapshot, install: F.convergedInstall)
      disk.files!.stubBootObject = Self.auraBootObject(esp: F.convergedInstall.esp.lowercased())
      let plan = try OmarchyRemovalPlan(disks: disk)
      XCTAssertEqual(plan.kind, .installation)
      XCTAssertEqual(
        plan.members.map(\.uuid),
        [F.convergedInstall.stub, F.convergedInstall.esp] + F.convergedInstall.linux)
      var phases = [String]()
      try OmarchyRemovalExecutor(disks: disk).execute(plan) { phases.append($0) }
      XCTAssertEqual(disk.operations.first, "container:\(F.convergedInstall.stub)")
      XCTAssertEqual(phases.last, "complete")
      XCTAssertFalse(disk.state.partitions.contains { plan.members.contains($0) })
      XCTAssertFalse(disk.state.containers.contains { $0.storeUUID == F.convergedInstall.stub })
    }

    func testAStubWithAVolumeRemovalDoesNotKnowIsRefusedByThatVolume() {
      var snapshot = F.alarm()
      let index = snapshot.containers.firstIndex { $0.storeUUID == F.alarmInstall.stub }!
      let stub = snapshot.containers[index]
      snapshot.containers[index] = RemovalContainer(
        uuid: stub.uuid, storeUUID: stub.storeUUID,
        volumes: stub.volumes + [
          RemovalVolume(uuid: F.id(997), name: "Update", roles: ["Update"]),
          RemovalVolume(uuid: F.id(998), name: "VM", roles: ["VM"]),
        ])
      assertRefusal(
        FakeRemovalDisk(snapshot, install: F.alarmInstall),
        "Found disk0s3 (APFS container, 2.5 GB, volumes “Asahi Alarm Minimal”, “Asahi Alarm Minimal - Data”, “Preboot”, “Recovery”, “Update”, “VM”). It looks like an installation’s startup container, but removal doesn’t recognise “VM”, so it stopped. Nothing was changed."
      )
    }

    func testStubVolumesMustBeExactlyOneInstallationsVolumeGroup() {
      var snapshot = F.alarm()
      let index = snapshot.containers.firstIndex { $0.storeUUID == F.alarmInstall.stub }!
      let stub = snapshot.containers[index]
      snapshot.containers[index] = RemovalContainer(
        uuid: stub.uuid, storeUUID: stub.storeUUID,
        volumes: stub.volumes.map {
          $0.roles == ["Data"]
            ? RemovalVolume(
              uuid: $0.uuid, name: $0.name, roles: $0.roles, group: F.id(999),
              identifier: $0.identifier) : $0
        })
      assertRefusalPrefix(
        FakeRemovalDisk(snapshot, install: F.alarmInstall), "Found another system:")
      snapshot = F.alarm()
      snapshot.containers[index] = RemovalContainer(
        uuid: stub.uuid, storeUUID: stub.storeUUID,
        volumes: stub.volumes + [RemovalVolume(uuid: F.id(998), name: "VM", roles: ["VM"])])
      assertRefusalPrefix(
        FakeRemovalDisk(snapshot, install: F.alarmInstall), "Found disk0s3 (APFS container, 2.5 GB")
    }

    func testFrameMustBeISCThenBootedMacOSThenRecovery() {
      for index in [0, 1, 6] {
        var snapshot = F.converged()
        snapshot.partitions.remove(at: index)
        assertRefusalPrefix(FakeRemovalDisk(snapshot), "The internal disk doesn’t have the layout")
      }
      let original = F.converged()
      let booted = RemovalSnapshot(
        disk: original.disk, devicePath: original.devicePath, diskSize: original.diskSize,
        macOSStoreUUID: F.convergedInstall.stub, macOSContainerUUID: F.id(800),
        partitions: original.partitions, containers: original.containers)
      assertRefusalPrefix(FakeRemovalDisk(booted), "The internal disk doesn’t have the layout")
    }

    func testOverlappingOrDuplicatedPartitionsAreRefused() {
      var overlap = F.converged()
      let esp = overlap.partitions[3]
      overlap.partitions[3] = RemovalPartition(
        identifier: esp.identifier, uuid: esp.uuid, type: esp.type, offset: esp.offset - 4096,
        size: esp.size, name: esp.name)
      assertRefusalPrefix(FakeRemovalDisk(overlap), "The internal disk’s partition map")
      var duplicate = F.converged()
      duplicate.partitions.append(duplicate.partitions[3])
      assertRefusalPrefix(FakeRemovalDisk(duplicate), "The internal disk’s partition map")
    }

    // MARK: Evidence from the installation's files

    func testUnrelatedLinuxPartitionNextToAnInstallationIsNotErased() {
      let snapshot = F.snapshot(
        macOSSize: 400_000_000_000,
        [
          .part(F.uefiInstall.stub, "Apple_APFS", 2_499_805_184),
          .part(F.uefiInstall.esp, "EFI", 500_170_752, name: "EFI - UEFI"),
          .part(F.id(25), "Linux Filesystem", 30_000_000_000),
        ], installs: [F.uefiInstall])
      assertRefusal(
        FakeRemovalDisk(snapshot, install: F.uefiInstall),
        "Found the installation “UEFI boot” (disk0s3, disk0s4, disk0s5), but the installer record on its EFI partition doesn’t match the disk: disk0s5 wasn’t created by that installer. It can’t be confirmed as one installation, so nothing was changed."
      )
    }

    func testEveryEvidenceCheckRefusesWithItsReason() {
      let esp = F.alarmInstall.esp.lowercased()
      let other = F.id(77).lowercased()
      let cases: [(String, (inout RemovalInstallFiles) -> Void)] = [
        ("its EFI partition has no m1n1/boot.bin", { $0.espBootObject = nil }),
        ("its EFI partition has no readable asahi/stub_info.json", { $0.stubInfo = nil }),
        (
          "its EFI partition has no readable asahi/stub_info.json",
          { $0.stubInfo = Data("{not json".utf8) }
        ),
        (
          "the asahi/stub_info.json on its EFI partition names a different startup container",
          { $0.stubInfo = Data(#"{"vgid": "\#(F.id(601))"}"#.utf8) }
        ),
        (
          "its EFI partition has no installer record (asahi/installer.log)",
          { $0.installerLog = nil }
        ),
        (
          "the installer record on its EFI partition (asahi/installer.log) has entries that couldn’t be read",
          { $0.installerLog?.append(Data("\nINFO New partition: Partition(name='disk0s9'".utf8)) }
        ),
        (
          "the installer record on its EFI partition doesn’t match the disk: 1 partition it created is gone",
          {
            $0.installerLog?.append(
              Data(
                "\nINFO New partition: Partition(name='disk0s9', offset=1, size=1, free=False, type='Linux Filesystem', uuid='\(F.id(78))', desc=None)"
                  .utf8))
          }
        ),
        (
          "its startup container holds a full system (a Library folder), unlike a startup container made by the Asahi installer",
          { $0.stubHasLibrary = true }
        ),
        (
          "its startup container has no m1n1 boot object (Finish Installation.app)",
          { $0.stubBootObject = nil }
        ),
        (
          "the boot object in its startup container isn’t m1n1 or aura’s Mach-O boot object",
          {
            $0.stubBootObject = Data(
              "kernel STACKBOT chosen.asahi,efi-system-partition=\(esp)\n\0".utf8)
          }
        ),
        (
          "the m1n1 boot object in its startup container doesn’t point to this EFI partition",
          {
            $0.stubBootObject = Data(
              "##m1n1_ver##1\0STACKBOTchosen.asahi,efi-system-partition=\(other)\n\0".utf8)
          }
        ),
        (
          "the m1n1 boot object in its startup container doesn’t point to this EFI partition",
          {
            $0.stubBootObject = Data(
              "##m1n1_ver##1\0STACKBOTchosen.asahi,efi-system-partition=\(esp)\nchosen.asahi,efi-system-partition=\(esp)\n\0"
                .utf8)
          }
        ),
        (
          "the m1n1 boot object in its startup container doesn’t point to this EFI partition",
          {
            $0.stubBootObject = Data(
              "##m1n1_ver##1\0STACKBOTchosen.asahi,efi-system-partition=\(esp)".utf8)
          }
        ),
      ]
      for (reason, change) in cases {
        let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
        change(&disk.files!)
        assertRefusal(
          disk,
          "Found the installation “Asahi Alarm Minimal” (disk0s3, disk0s4, disk0s5), but \(reason). It can’t be confirmed as one installation, so nothing was changed."
        )
      }
    }

    func testRealInstallerLogLinesFromTheM2Parse() {
      // Verbatim (cut after `info={`) from the M2 ESP's asahi/installer.log.
      let log = Data(
        """
        09-27 12:59 root         INFO     New partition: Partition(name='disk0s3', offset=675187716096, size=2499805184, free=False, type='Apple_APFS', uuid='A0913035-21F1-4CC5-B940-A26FD42BFA5C', desc=None, label='Omarchy', info={'AESHardware': True, 'APFSContainerReference': 'disk2', 'Bootable': True, 'BusProtocol': 'Apple Fabric', 'C
        09-27 12:59 root         INFO     New partition: Partition(name='disk0s4', offset=677687521280, size=524288000, free=False, type='EFI', uuid='BB18E021-9D1B-499C-8F25-849B7F5FCDCC', desc=None, label=None, info={'AESHardware': True, 'Bootable': False, 'BusProtocol': 'Apple Fabric', 'CanBeMadeBootable': False, 'CanBeMadeBootableReq
        09-27 12:59 root         INFO     New partition: Partition(name='disk0s5', offset=678211809280, size=2147483648, free=False, type='Linux Filesystem', uuid='E94DF227-99CE-438F-BE4B-9B7687487BDC', desc=None, label=None, info={'AESHardware': True, 'Bootable': False, 'BusProtocol': 'Apple Fabric', 'CanBeMadeBootable': False, 'CanBeM
        09-27 13:00 root         INFO     New partition: Partition(name='disk0s6', offset=680359292928, size=314827603968, free=False, type='Linux Filesystem', uuid='2CE86A5F-AF65-404E-A04C-B51092F45D8F', desc=None, label=None, info={'AESHardware': True, 'Bootable': False, 'BusProtocol': 'Apple Fabric', 'CanBeMadeBootable': False, 'CanB
        09-27 13:00 root         INFO       chosen.asahi,efi-system-partition=bb18e021-9d1b-499c-8f25-849b7f5fcdcc
        """.utf8)
      let install = F.convergedInstall
      XCTAssertEqual(
        RemovalEvidence.createdPartitions(log: log),
        [
          RemovalCreatedPartition(uuid: install.stub, type: "Apple_APFS"),
          RemovalCreatedPartition(uuid: install.esp, type: "EFI"),
          RemovalCreatedPartition(uuid: install.linux[0], type: "Linux Filesystem"),
          RemovalCreatedPartition(uuid: install.linux[1], type: "Linux Filesystem"),
        ])
    }

    func testTicketFromAnOlderHelperStillDecodes() throws {
      let json = #"{"id":"\#(UUID().uuidString)","reclaimBytes":1,"macOSBytesAfter":2}"#
      let ticket = try JSONDecoder().decode(OmarchyRemovalTicket.self, from: Data(json.utf8))
      XCTAssertEqual(ticket.kind, .installation)
      XCTAssertEqual(ticket.confirmation, OmarchyRemovalTicket.confirmation)
      XCTAssertTrue(ticket.deletions.isEmpty)
    }

    func testDuplicatedInstallerRecordIsUnreadable() {
      let log = Data(
        """
        New partition: Partition(name='disk0s3', offset=1, size=1, free=False, type='Apple_APFS', uuid='\(F.id(3))', desc=None)
        New partition: Partition(name='disk0s3', offset=1, size=1, free=False, type='Apple_APFS', uuid='\(F.id(3))', desc=None)
        """.utf8)
      XCTAssertNil(RemovalEvidence.createdPartitions(log: log))
      XCTAssertEqual(
        RemovalEvidence.createdPartitions(log: Data("no records here".utf8)), [])
    }

    func testUnreadableInstallationFilesAreReported() {
      let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
      disk.files = nil
      assertRefusal(
        disk,
        "Found the installation “Asahi Alarm Minimal” (disk0s3, disk0s4, disk0s5), but its files couldn’t be checked: disk0s4 couldn’t be read without mounting it. Nothing was changed."
      )
    }

    // MARK: Startup disk

    func testPlanSetsMacOSAsTheStartupDiskFirstWhenItIsNot() throws {
      let cases: [(RemovalStartup, String)] = [
        (.other("Asahi Alarm Minimal"), "Your Mac starts up from “Asahi Alarm Minimal” now"),
        (.nextStartupOverride, "Replaces a one-time startup choice for the next restart"),
        (.unknown, "macOS couldn’t report which system your Mac starts up from"),
      ]
      for (startup, detail) in cases {
        let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
        disk.startupState = startup
        let plan = try OmarchyRemovalPlan(disks: disk)
        XCTAssertEqual(plan.startup, startup)
        let ticket = plan.ticket(id: UUID())
        XCTAssertEqual(
          ticket.startupDisk,
          OmarchyRemovalItem(
            title: "Set macOS “Macintosh HD” as the startup disk", detail: detail, bytes: 0))
        XCTAssertEqual(ticket.deletions.count, 3)
        XCTAssertEqual(
          plan.summary,
          "The Asahi Alarm Minimal installation was found. Removing it first sets macOS as the startup disk, then deletes it permanently and reallocates the space back to macOS."
        )
        XCTAssertTrue(disk.startupWrites.isEmpty, "planning is read-only")
      }
      let plan = try OmarchyRemovalPlan(disks: FakeRemovalDisk(F.alarm(), install: F.alarmInstall))
      XCTAssertNil(plan.startup)
      XCTAssertNil(plan.ticket(id: UUID()).startupDisk)
    }

    func testStartupDiskIsSetAndConfirmedBeforeAnythingIsDeleted() throws {
      let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
      disk.startupState = .other("Asahi Alarm Minimal")
      let plan = try OmarchyRemovalPlan(disks: disk)
      disk.startupAfterSet = [.success(.macOS)]
      var journal = [String]()
      try OmarchyRemovalExecutor(disks: disk).execute(plan, authorization: authorization()) {
        journal.append($0)
      }
      XCTAssertEqual(disk.startupWrites.map(\.nextOnly), [false])
      XCTAssertEqual(disk.startupWrites.map(\.afterDeletion), [false])
      XCTAssertEqual(disk.startupPasswords, [Data("test-password".utf8)])
      XCTAssertEqual(disk.operations.first, "container:\(F.alarmInstall.stub)")
      XCTAssertEqual(journal.last, "complete")
    }

    func testOneTimeChoiceLeftAfterSettingIsReplacedForTheNextRestart() throws {
      let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
      disk.startupState = .nextStartupOverride
      let plan = try OmarchyRemovalPlan(disks: disk)
      disk.startupAfterSet = [.success(.nextStartupOverride), .success(.macOS)]
      try OmarchyRemovalExecutor(disks: disk).execute(plan, authorization: authorization()) { _ in }
      XCTAssertEqual(disk.startupWrites.map(\.nextOnly), [false, true])
      XCTAssertEqual(disk.startupWrites.map(\.afterDeletion), [false, false])
      XCTAssertEqual(disk.operations.count, 4)
    }

    func testStartupDiskFailuresStopWithTheExactReasonAndDeleteNothing() throws {
      let refused = RemovalStartupRefusal(reason: "Failed to authenticate owner")
      let cases: [(RemovalStartup, [Result<RemovalStartup, RemovalStartupRefusal>], String)] = [
        (
          .other("Asahi Alarm Minimal"), [.failure(refused)],
          "macOS didn’t set “Macintosh HD” as the startup disk. It reported: “Failed to authenticate owner”. Nothing was deleted."
        ),
        (
          .other("Asahi Alarm Minimal"), [.success(.other("Asahi Alarm Minimal"))],
          "macOS set “Macintosh HD” as the startup disk, but afterwards it reports that your Mac starts up from “Asahi Alarm Minimal”. Nothing was deleted."
        ),
        (
          .unknown, [.success(.unknown)],
          "macOS set “Macintosh HD” as the startup disk, but afterwards it reports that it can’t tell which system your Mac starts up from. Nothing was deleted."
        ),
        (
          .nextStartupOverride, [.success(.nextStartupOverride), .success(.nextStartupOverride)],
          "macOS set “Macintosh HD” as the startup disk, but afterwards it reports that a one-time startup choice for the next restart is still set. Nothing was deleted."
        ),
        (
          .nextStartupOverride, [.success(.nextStartupOverride), .failure(refused)],
          "macOS set “Macintosh HD” as the startup disk, but afterwards it reports that a one-time startup choice for the next restart is still set, and replacing it didn’t work. It reported: “Failed to authenticate owner”. Nothing was deleted."
        ),
      ]
      for (before, results, message) in cases {
        let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
        disk.startupState = before
        let plan = try OmarchyRemovalPlan(disks: disk)
        disk.startupAfterSet = results
        var journal = [String]()
        XCTAssertThrowsError(
          try OmarchyRemovalExecutor(disks: disk).execute(plan, authorization: authorization()) {
            journal.append($0)
          }
        ) { error in
          let failure = error as? RemovalFailure
          XCTAssertEqual(failure?.message, message)
          XCTAssertEqual(failure?.complete, true)
        }
        XCTAssertEqual(disk.startupWrites.count, results.count)
        XCTAssertTrue(disk.operations.isEmpty)
        XCTAssertTrue(journal.isEmpty)
      }
    }

    func testStopAfterTheStartupDiskChangedSaysSoUntilSomethingIsDeleted() throws {
      let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
      disk.startupState = .other("Asahi Alarm Minimal")
      let plan = try OmarchyRemovalPlan(disks: disk)
      disk.startupAfterSet = [.success(.macOS)]
      XCTAssertThrowsError(
        try OmarchyRemovalExecutor(disks: disk).execute(plan, authorization: authorization()) {
          _ in throw RemovalFailure(message: "The removal record couldn’t be saved.")
        }
      ) { error in
        let failure = error as? RemovalFailure
        XCTAssertEqual(
          failure?.message,
          "The removal record couldn’t be saved. Your Mac now starts up from macOS “Macintosh HD”. Nothing was deleted."
        )
        XCTAssertEqual(failure?.complete, true)
      }
      XCTAssertTrue(disk.operations.isEmpty)

      let refused = FakeRemovalDisk(F.alarm(), install: F.alarmInstall, failAt: 1)
      refused.startupState = .other("Asahi Alarm Minimal")
      let untouched = try OmarchyRemovalPlan(disks: refused)
      refused.startupAfterSet = [.success(.macOS)]
      XCTAssertThrowsError(
        try OmarchyRemovalExecutor(disks: refused).execute(
          untouched, authorization: authorization()
        ) { _ in }
      ) { error in
        let failure = error as? RemovalFailure
        XCTAssertEqual(
          failure?.message,
          "injected command failure Your Mac now starts up from macOS “Macintosh HD”. Nothing was deleted."
        )
        XCTAssertEqual(failure?.nothingDeleted, true)
      }

      for (failAt, halfway) in [(1, true), (2, false)] {
        let deleting = FakeRemovalDisk(F.alarm(), install: F.alarmInstall, failAt: failAt)
        deleting.deleteChangesBeforeFailing = halfway
        deleting.startupState = .other("Asahi Alarm Minimal")
        let next = try OmarchyRemovalPlan(disks: deleting)
        deleting.startupAfterSet = [.success(.macOS)]
        XCTAssertThrowsError(
          try OmarchyRemovalExecutor(disks: deleting).execute(next, authorization: authorization())
          { _ in }
        ) { error in
          XCTAssertEqual((error as? RemovalFailure)?.message, "injected command failure")
          XCTAssertEqual((error as? RemovalFailure)?.complete, false)
          XCTAssertEqual((error as? RemovalFailure)?.nothingDeleted, false)
        }
      }
    }

    func testStartupChangedSinceReviewIsNotSetWithoutAFreshReview() throws {
      let changes: [(RemovalStartup?, RemovalStartup)] = [
        (nil, .other("Asahi Alarm Minimal")),
        (nil, .unknown),
        (.other("Asahi Alarm Minimal"), .other("Another System")),
        (.other("Asahi Alarm Minimal"), .nextStartupOverride),
        (.nextStartupOverride, .unknown),
      ]
      for (reviewed, live) in changes {
        let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
        disk.startupState = reviewed ?? .macOS
        let plan = try OmarchyRemovalPlan(disks: disk)
        disk.afterPlanning = { $0.startupState = live }
        disk.startupAfterSet = [.success(.macOS)]
        XCTAssertThrowsError(
          try OmarchyRemovalExecutor(disks: disk).execute(plan, authorization: authorization()) {
            _ in
          }
        ) { error in
          XCTAssertEqual((error as? RemovalFailure)?.message, RemovalText.startupChanged)
        }
        XCTAssertTrue(disk.startupWrites.isEmpty)
        XCTAssertTrue(disk.operations.isEmpty)
      }
    }

    func testStartupFixedSinceReviewNeedsNoChange() throws {
      let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
      disk.startupState = .other("Asahi Alarm Minimal")
      let plan = try OmarchyRemovalPlan(disks: disk)
      disk.afterPlanning = { $0.startupState = .macOS }
      try OmarchyRemovalExecutor(disks: disk).execute(plan, authorization: authorization()) { _ in }
      XCTAssertTrue(disk.startupWrites.isEmpty)
      XCTAssertEqual(disk.operations.count, 4)
    }

    func testStartupStepNeedsTheAdministratorAccount() throws {
      let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
      disk.startupState = .other("Asahi Alarm Minimal")
      let plan = try OmarchyRemovalPlan(disks: disk)
      disk.startupAfterSet = [.success(.macOS)]
      XCTAssertThrowsError(try OmarchyRemovalExecutor(disks: disk).execute(plan) { _ in })
      XCTAssertTrue(disk.startupWrites.isEmpty)
      XCTAssertTrue(disk.operations.isEmpty)
    }

    func testTicketCarriesTheStartupStepToTheApp() throws {
      let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
      disk.startupState = .other("Asahi Alarm Minimal")
      let ticket = try OmarchyRemovalPlan(disks: disk).ticket(id: UUID())
      let decoded = try JSONDecoder().decode(
        OmarchyRemovalTicket.self, from: JSONEncoder().encode(ticket))
      XCTAssertEqual(decoded, ticket)
      XCTAssertEqual(decoded.startupDisk?.title, "Set macOS “Macintosh HD” as the startup disk")
    }

    // MARK: Execution

    func testExecutionPreservesApplePartitionsAndGrowsMacOSByUUID() throws {
      let disk = FakeRemovalDisk()
      let original = try disk.snapshot()
      let plan = try OmarchyRemovalPlan(disks: disk)
      var journal = [String]()
      try OmarchyRemovalExecutor(disks: disk).execute(plan) { journal.append($0) }
      let install = F.convergedInstall
      XCTAssertEqual(
        disk.operations,
        ["container:\(install.stub)", "erase:\(install.esp)"] + install.linux.map { "erase:\($0)" }
          + ["grow:\(F.mac)"])
      let result = try disk.snapshot()
      XCTAssertEqual(result.partitions.first, original.partitions.first)
      XCTAssertEqual(result.partitions.last, original.partitions.last)
      XCTAssertEqual(result.partitions.count, 3)
      XCTAssertEqual(result.partitions[1].size, plan.targetMacOSBytes)
      XCTAssertEqual(journal.last, "complete")
    }

    func testOlderOmarchyMacInstallIsRemovedAndReclaimed() throws {
      let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
      let plan = try OmarchyRemovalPlan(disks: disk)
      try OmarchyRemovalExecutor(disks: disk).execute(plan) { _ in }
      XCTAssertEqual(
        disk.operations,
        [
          "container:\(F.alarmInstall.stub)", "erase:\(F.alarmInstall.esp)",
          "erase:\(F.alarmInstall.linux[0])", "grow:\(F.mac)",
        ])
      XCTAssertEqual(disk.state.partitions.map(\.uuid), [F.isc, F.mac, F.recovery])
      XCTAssertEqual(disk.state.partitions[1].size, 494_384_793_600)
    }

    func testFreeSpaceOnlyOnlyGrowsMacOS() throws {
      let disk = FakeRemovalDisk(F.freeSpaceOnly(), install: nil)
      let plan = try OmarchyRemovalPlan(disks: disk)
      var journal = [String]()
      try OmarchyRemovalExecutor(disks: disk).execute(plan) { journal.append($0) }
      XCTAssertEqual(disk.operations, ["grow:\(F.mac)"])
      XCTAssertEqual(journal, ["returning-space-to-macos", "complete"])
      XCTAssertEqual(disk.state.partitions[1].size, 494_384_793_600)
    }

    func testFreeSpaceGrowthLimitAtExecutionLeavesNoJournal() throws {
      let disk = FakeRemovalDisk(F.freeSpaceOnly(), install: nil)
      let plan = try OmarchyRemovalPlan(disks: disk)
      disk.limitOverride = 461_584_287_744
      var journal = [String]()
      XCTAssertThrowsError(
        try OmarchyRemovalExecutor(disks: disk).execute(plan) { journal.append($0) })
      XCTAssertTrue(journal.isEmpty)
      XCTAssertTrue(disk.operations.isEmpty)
    }

    func testChangedFilesOrStartupSinceReviewStopBeforeAnyChange() throws {
      let changes: [(FakeRemovalDisk) -> Void] = [
        { $0.files?.installerLog?.append(Data("\nmore".utf8)) },
        { $0.files?.stubHasLibrary = true },
        { $0.startupState = .nextStartupOverride },
      ]
      for change in changes {
        let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
        let plan = try OmarchyRemovalPlan(disks: disk)
        disk.afterPlanning = change
        var journal = [String]()
        XCTAssertThrowsError(
          try OmarchyRemovalExecutor(disks: disk).execute(plan) { journal.append($0) })
        XCTAssertTrue(disk.operations.isEmpty)
        XCTAssertTrue(journal.isEmpty)
      }
    }

    func testEveryCommandFailureStopsWithoutReplayingOrGrowing() throws {
      for failure in 1...5 {
        let disk = FakeRemovalDisk(failAt: failure)
        let plan = try OmarchyRemovalPlan(disks: disk)
        XCTAssertThrowsError(try OmarchyRemovalExecutor(disks: disk).execute(plan) { _ in })
        XCTAssertEqual(disk.operations.count, failure)
        XCTAssertEqual(disk.state.partitions[0].uuid, F.isc)
        XCTAssertEqual(disk.state.partitions.last?.uuid, F.recovery)
        XCTAssertEqual(disk.state.partitions[1].size, plan.macOS.size)
      }
    }

    func testGrowthLimitAfterDeletionStopsBeforeResizing() throws {
      let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
      let plan = try OmarchyRemovalPlan(disks: disk)
      disk.limitOverride = 470_000_000_000
      XCTAssertThrowsError(try OmarchyRemovalExecutor(disks: disk).execute(plan) { _ in })
      XCTAssertEqual(disk.operations.count, 3)
      XCTAssertFalse(disk.operations.contains("grow:\(F.mac)"))
    }

    func testJournalFailurePreventsFirstMutation() throws {
      let disk = FakeRemovalDisk()
      let plan = try OmarchyRemovalPlan(disks: disk)
      XCTAssertThrowsError(
        try OmarchyRemovalExecutor(disks: disk).execute(plan) { _ in
          throw RemovalFailure(message: "journal full")
        })
      XCTAssertTrue(disk.operations.isEmpty)
    }

    func testChangedMacOSOrRecoveryIdentityStopsBeforeDeletion() throws {
      for index in [0, 1, 6] {
        let disk = FakeRemovalDisk()
        let plan = try OmarchyRemovalPlan(disks: disk)
        disk.state.partitions[index].size += 4096
        XCTAssertThrowsError(try OmarchyRemovalExecutor(disks: disk).execute(plan) { _ in })
        XCTAssertTrue(disk.operations.isEmpty)
      }
    }

    func testSuccessfulCommandWithoutActualGrowthIsNotSuccess() throws {
      let disk = FakeRemovalDisk(skipGrowth: true)
      let plan = try OmarchyRemovalPlan(disks: disk)
      var journal = [String]()
      XCTAssertThrowsError(
        try OmarchyRemovalExecutor(disks: disk).execute(plan) { journal.append($0) })
      XCTAssertFalse(journal.contains("complete"))
    }

    func testRenumberedBSDIdentifiersStillMatchUUIDBoundPlan() throws {
      let plan = try OmarchyRemovalPlan(disks: FakeRemovalDisk())
      var changed = F.converged()
      changed.partitions = changed.partitions.enumerated().map { index, part in
        RemovalPartition(
          identifier: "disk0s\(index + 20)", uuid: part.uuid, type: part.type, offset: part.offset,
          size: part.size, name: part.name)
      }
      XCTAssertNoThrow(try plan.validate(changed, removed: []))
      XCTAssertEqual(try plan.live(plan.members[0], in: changed).identifier, "disk0s22")
    }

    // MARK: Helper service

    func testServerEnforcesExactPhraseAndSingleUseTicket() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let disk = FakeRemovalDisk()
      let server = server(root: root, disk: disk)
      let inspection = try await server.removal(ticketID: nil, confirmation: "", authorization: nil)
      let ticket = try XCTUnwrap(inspection.ticket)
      XCTAssertEqual(ticket.kind, .installation)
      XCTAssertEqual(ticket.deletions.count, 4)
      for phrase in [
        "", "delete omarchy", "Delete omarchy installation and data",
        OmarchyRemovalTicket.confirmation + " ", OmarchyRemovalTicket.freeSpaceConfirmation,
      ] {
        do {
          _ = try await server.removal(
            ticketID: ticket.id, confirmation: phrase, authorization: authorization())
          XCTFail("Incorrect phrase accepted")
        } catch {}
        XCTAssertTrue(disk.operations.isEmpty)
      }
      let freshReply = try await server.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let fresh = try XCTUnwrap(freshReply.ticket)
      let result = try await server.removal(
        ticketID: fresh.id, confirmation: OmarchyRemovalTicket.confirmation,
        authorization: authorization())
      XCTAssertTrue(result.completed, result.message)
      XCTAssertEqual(
        result.message,
        "“Omarchy” and its data have been removed. The freed space is now part of macOS.")
      do {
        _ = try await server.removal(
          ticketID: fresh.id, confirmation: OmarchyRemovalTicket.confirmation,
          authorization: authorization())
        XCTFail("Replayed ticket accepted")
      } catch {}
      XCTAssertEqual(disk.operations.count, 5)
    }

    func testSuccessfulRemovalRetiresInstallJournalsSoTheSamePlanRunsAgain() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let journals = root.appendingPathComponent("execution-journals", isDirectory: true)
      try FileManager.default.createDirectory(at: journals, withIntermediateDirectories: false)
      let finished = Data(#"{"completion":"awaiting_recovery"}"#.utf8)
      try finished.write(to: journals.appendingPathComponent("abc.jsonl"))
      let service = server(root: root, disk: FakeRemovalDisk())
      let inspection = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let ticket = try XCTUnwrap(inspection.ticket)
      let result = try await service.removal(
        ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization())
      XCTAssertTrue(result.completed, result.message)
      XCTAssertEqual(
        result.message,
        "“Omarchy” and its data have been removed. The freed space is now part of macOS.")
      XCTAssertFalse(FileManager.default.fileExists(atPath: journals.path))
      let kept = root.appendingPathComponent(
        "retired-execution-journals/\(ticket.id.uuidString)/abc.jsonl")
      XCTAssertEqual(try Data(contentsOf: kept), finished)
      let record = root.appendingPathComponent("removal-\(ticket.id.uuidString).json")
      XCTAssertEqual(try recordedRetirement(record), true, "set aside, durably recorded")
      let finalization = await service.removalFinalization(ticketID: ticket.id)
      XCTAssertEqual(finalization, .finalized)
    }

    func testStoppingAfterMacOSGrewButBeforeCompleteKeepsInstallingBlocked() async throws {
      // Crash window: macOS took the space back, but the helper stopped
      // before it recorded "complete". The app must not call that done.
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let journals = try makeInstallJournals(root)
      let id = UUID()
      try writeRecord(root, id, phase: "returning-space-to-macos", retired: false)
      let service = server(root: root, disk: FakeRemovalDisk())

      let finalization = await service.removalFinalization(ticketID: id)
      XCTAssertEqual(finalization, .unfinished)
      let error = await submitError(service)
      XCTAssertEqual(error as? ClosedEngineHelperError, .earlierRemovalUnfinished)
      XCTAssertTrue(FileManager.default.fileExists(atPath: journals.path), "nothing is guessed")
    }

    func testStoppingAfterCompleteButBeforeSettingJournalsAsideIsSettledFirst() async throws {
      // Crash window: "complete" is recorded, the install journals are not
      // set aside yet. Left alone, a reinstall at the same size would find
      // its old journal complete and skip installing.
      for asks in ["app", "install"] {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let journals = try makeInstallJournals(root)
        let id = UUID()
        let record = try writeRecord(root, id, phase: "complete", retired: false)
        let service = server(root: root, disk: FakeRemovalDisk())

        if asks == "app" {
          let finalization = await service.removalFinalization(ticketID: id)
          XCTAssertEqual(finalization, .finalized)
        } else {
          let error = await submitError(service)
          XCTAssertNil(error as? ClosedEngineHelperError, "the install passes the gate")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: journals.path), asks)
        XCTAssertTrue(
          FileManager.default.fileExists(
            atPath: root.appendingPathComponent(
              "retired-execution-journals/\(id.uuidString)/abc.jsonl"
            ).path), asks)
        XCTAssertEqual(try recordedRetirement(record), true, asks)
      }
    }

    func testFailingToSetJournalsAsideBlocksASameSizeReinstallUntilItWorks() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let journals = try makeInstallJournals(root)
      // A file where the retired journals go makes moving them fail.
      let obstacle = root.appendingPathComponent("retired-execution-journals")
      try Data("x".utf8).write(to: obstacle)
      let service = server(root: root, disk: FakeRemovalDisk())
      let inspection = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let ticket = try XCTUnwrap(inspection.ticket)

      let result = try await service.removal(
        ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization())
      XCTAssertTrue(result.completed, "the disks are done")
      XCTAssertTrue(result.message.contains("won’t install until that works"), result.message)
      let record = root.appendingPathComponent("removal-\(ticket.id.uuidString).json")
      XCTAssertEqual(try recordedRetirement(record), false)

      // The same-size reinstall is refused, not handed the old journal.
      let refused = await submitError(service)
      XCTAssertEqual(refused as? ClosedEngineHelperError, .earlierInstallRecordUncleared)
      let finalization = await service.removalFinalization(ticketID: ticket.id)
      XCTAssertEqual(finalization, .installRecordUncleared)
      do {
        _ = try await service.removal(ticketID: nil, confirmation: "", authorization: nil)
        XCTFail("a new removal must not start either")
      } catch {
        XCTAssertTrue(error.localizedDescription.contains("set aside"), "\(error)")
      }
      XCTAssertTrue(FileManager.default.fileExists(atPath: journals.path))

      // Once moving works, the next install sets them aside and goes ahead.
      try FileManager.default.removeItem(at: obstacle)
      let next = await submitError(service)
      XCTAssertNil(next as? ClosedEngineHelperError, "\(String(describing: next))")
      XCTAssertFalse(FileManager.default.fileExists(atPath: journals.path))
      XCTAssertEqual(try recordedRetirement(record), true)
    }

    func testCompleteRecordsFromEarlierVersionsSetAsideOnlyJournalsThatPredateThem() async throws {
      // Earlier versions recorded nothing about the journals, and an install
      // may have run since. Journals created before the record are the
      // removed installation's and go; later ones belong to a later install.
      enum Case { case older, newerDirectory, mixed }
      for scenario in [Case.older, .newerDirectory, .mixed] {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let record = root.appendingPathComponent("removal-\(id.uuidString).json")
        let old = #"{"plan":{"members":[],"targetMacOSBytes":1},"phase":"complete"}"#
        let earlier = Date(timeIntervalSinceNow: -3600)
        let journals = root.appendingPathComponent("execution-journals")
        let removedInstall = journals.appendingPathComponent("abc.jsonl")
        let laterInstall = journals.appendingPathComponent("later.jsonl")
        switch scenario {
        case .older:
          _ = try makeInstallJournals(root)
          try Data(old.utf8).write(to: record)
        case .newerDirectory:
          try Data(old.utf8).write(to: record)
          try FileManager.default.setAttributes(
            [.modificationDate: earlier], ofItemAtPath: record.path)
          _ = try makeInstallJournals(root)
        case .mixed:
          // The old helper failed to set journal abc aside; a later attempt
          // at another size added its own and stopped. A retry at abc's size
          // must not find abc complete and skip installing.
          _ = try makeInstallJournals(root)
          try FileManager.default.setAttributes(
            [.creationDate: earlier.addingTimeInterval(-60)], ofItemAtPath: removedInstall.path)
          try Data(old.utf8).write(to: record)
          try FileManager.default.setAttributes(
            [.modificationDate: earlier], ofItemAtPath: record.path)
          try Data("{}".utf8).write(to: laterInstall)
          let handle = try FileHandle(forWritingTo: removedInstall)
          try handle.seekToEnd()
          try handle.write(contentsOf: Data("\n".utf8))
          try handle.close()
        }
        let service = server(root: root, disk: FakeRemovalDisk())
        let error = await submitError(service)
        XCTAssertNil(error as? ClosedEngineHelperError, "\(String(describing: error))")
        let exists = { (url: URL) in FileManager.default.fileExists(atPath: url.path) }
        let archived = root.appendingPathComponent(
          "retired-execution-journals/\(id.uuidString)/abc.jsonl")
        switch scenario {
        case .older:
          XCTAssertFalse(exists(journals))
          XCTAssertTrue(exists(archived))
          XCTAssertEqual(try recordedRetirement(record), true)
        case .newerDirectory:
          XCTAssertTrue(exists(removedInstall), "a later install's journal stays")
          XCTAssertEqual(try recordedRetirement(record), true, "nothing of its own was left")
        case .mixed:
          XCTAssertFalse(exists(removedInstall), "the removed installation's journal goes")
          XCTAssertTrue(exists(archived))
          XCTAssertTrue(exists(laterInstall), "the later attempt's journal stays")
          XCTAssertEqual(try recordedRetirement(record), true)
        }
      }
    }

    func testARetryRedoesTheSyncThatFailedAfterTheJournalsMoved() throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let journals = try makeInstallJournals(root)
      let id = UUID()
      let record = try writeRecord(root, id, phase: "complete", retired: false)
      struct SyncFailed: Error {}

      XCTAssertThrowsError(
        try settleCompletedRemoval(record, in: root) { directory in
          if directory.lastPathComponent == "retired-execution-journals" { throw SyncFailed() }
          try synchronizeDirectory(directory)
        }
      ) { XCTAssertEqual($0 as? EarlierRemovalProblem, .installRecordUncleared) }
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: journals.path), "the rename went through")
      XCTAssertEqual(try recordedRetirement(record), false)

      var synchronized: [String] = []
      try settleCompletedRemoval(record, in: root) { directory in
        synchronized.append(directory.lastPathComponent)
        try synchronizeDirectory(directory)
      }
      XCTAssertTrue(synchronized.contains(id.uuidString), "\(synchronized)")
      XCTAssertTrue(synchronized.contains("retired-execution-journals"), "\(synchronized)")
      XCTAssertEqual(try recordedRetirement(record), true)
    }

    func testARetryOfAnEarlierVersionsRecordRedoesTheSyncThatFailed() throws {
      // Legacy records are judged by which journals are left, so a retry
      // after a failed sync may find none to move: it still syncs and marks.
      for (mixed, failing) in [(false, "retired-execution-journals"), (true, "execution-journals")]
      {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let journals = try makeInstallJournals(root)
        let id = UUID()
        let record = try writeRecord(root, id, phase: "complete", retired: nil)
        let laterInstall = journals.appendingPathComponent("later.jsonl")
        if mixed {
          let earlier = Date(timeIntervalSinceNow: -3600)
          try FileManager.default.setAttributes(
            [.creationDate: earlier.addingTimeInterval(-60)],
            ofItemAtPath: journals.appendingPathComponent("abc.jsonl").path)
          try FileManager.default.setAttributes(
            [.modificationDate: earlier], ofItemAtPath: record.path)
          try Data("{}".utf8).write(to: laterInstall)
        }
        struct SyncFailed: Error {}

        XCTAssertThrowsError(
          try settleCompletedRemoval(record, in: root) { directory in
            if directory.lastPathComponent == failing { throw SyncFailed() }
            try synchronizeDirectory(directory)
          }
        ) { XCTAssertEqual($0 as? EarlierRemovalProblem, .installRecordUncleared) }
        XCTAssertFalse(
          FileManager.default.fileExists(atPath: journals.appendingPathComponent("abc.jsonl").path),
          "the move went through")
        XCTAssertEqual(try recordedRetirement(record), nil)

        var synchronized: [String] = []
        try settleCompletedRemoval(record, in: root) { directory in
          synchronized.append(directory.lastPathComponent)
          try synchronizeDirectory(directory)
        }
        XCTAssertTrue(synchronized.contains(failing), "\(synchronized)")
        XCTAssertTrue(synchronized.contains(id.uuidString), "\(synchronized)")
        XCTAssertEqual(try recordedRetirement(record), true)
        XCTAssertEqual(FileManager.default.fileExists(atPath: laterInstall.path), mixed)
      }
    }

    func testAskingAboutAnUnknownRemovalOrWhileBusyClaimsNothing() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let work = HelperWorkState()
      let service = ClosedEngineHelperServer(
        workingDirectory: root, executor: UnusedRemovalHandoffExecutor(),
        credentialValidator: RemovalCredentials(reject: false), removalDisks: FakeRemovalDisk(),
        removalAdminValidator: { _ in }, work: work)
      let id = UUID()
      try writeRecord(root, id, phase: "complete", retired: true)
      let unknown = await service.removalFinalization(ticketID: UUID())
      XCTAssertEqual(unknown, .unknown)
      try work.beginJob()
      let busy = await service.removalFinalization(ticketID: id)
      XCTAssertEqual(busy, .busy)
      work.endJob()
      let endpoint = ClosedEngineXPCServiceEndpoint(server: service)
      let answers = await withCheckedContinuation { c in
        endpoint.removalFinalization(ticket: id.uuidString) { c.resume(returning: $0) }
      }
      XCTAssertEqual(answers, "finalized")
      let malformed = await withCheckedContinuation { c in
        endpoint.removalFinalization(ticket: "not-a-ticket") { c.resume(returning: $0) }
      }
      XCTAssertEqual(malformed, "unknown")
    }

    func testOnlyACompletedRemovalUninstallsTheHelper() async throws {
      for (failAt, uninstalls) in [(Int?.none, 1), (3, 0)] {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let uninstaller = RecordingSelfUninstaller()
        let service = ClosedEngineHelperServer(
          workingDirectory: root, executor: UnusedRemovalHandoffExecutor(),
          credentialValidator: RemovalCredentials(reject: false),
          removalDisks: failAt.map { FakeRemovalDisk(failAt: $0) } ?? FakeRemovalDisk(),
          removalAdminValidator: { _ in }, selfUninstaller: uninstaller)
        let inspection = try await service.removal(
          ticketID: nil, confirmation: "", authorization: nil)
        XCTAssertEqual(uninstaller.calls, 0, "inspecting never uninstalls")
        let ticket = try XCTUnwrap(inspection.ticket)
        let result = try await service.removal(
          ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization())
        XCTAssertEqual(result.completed, uninstalls == 1, result.message)
        XCTAssertEqual(uninstaller.calls, uninstalls, "failAt \(String(describing: failAt))")
      }
    }

    func testACompletedRemovalRetiresTheHelperBeforeItTakesMoreWork() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let service = ClosedEngineHelperServer(
        workingDirectory: root, executor: UnusedRemovalHandoffExecutor(),
        credentialValidator: RemovalCredentials(reject: false), removalDisks: FakeRemovalDisk(),
        removalAdminValidator: { _ in }, selfUninstaller: RecordingSelfUninstaller())
      let endpoint = ClosedEngineXPCServiceEndpoint(server: service, version: "28")
      let inspection = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let ticket = try XCTUnwrap(inspection.ticket)
      let before = await withCheckedContinuation { c in endpoint.ping { c.resume(returning: $0) } }
      XCTAssertTrue(before)

      let result = try await service.removal(
        ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization())
      XCTAssertTrue(result.completed, result.message)

      let retiring = await service.isRetiring
      XCTAssertTrue(retiring)
      do {
        _ = try await service.removal(ticketID: nil, confirmation: "", authorization: nil)
        XCTFail("a retiring helper must refuse new work")
      } catch let error as ClosedEngineHelperError {
        XCTAssertEqual(error, .retiring)
      }
      let ping = await withCheckedContinuation { c in endpoint.ping { c.resume(returning: $0) } }
      let version = await withCheckedContinuation { c in
        endpoint.helperVersion { c.resume(returning: $0) }
      }
      XCTAssertFalse(ping, "a retiring helper reads as gone, so the app sets up a fresh one")
      XCTAssertEqual(version, "")
    }

    func testACompletedRemovalKeepsAPackageInstalledHelperTakingWork() async throws {
      // Only the installer package can register this helper again, so it
      // stays and the next install works without running the package.
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let uninstaller = RecordingSelfUninstaller(uninstallsAfterRemoval: false)
      let service = ClosedEngineHelperServer(
        workingDirectory: root, executor: UnusedRemovalHandoffExecutor(),
        credentialValidator: RemovalCredentials(reject: false), removalDisks: FakeRemovalDisk(),
        removalAdminValidator: { _ in }, selfUninstaller: uninstaller)
      let endpoint = ClosedEngineXPCServiceEndpoint(server: service, version: "28")
      let inspection = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let ticket = try XCTUnwrap(inspection.ticket)

      let result = try await service.removal(
        ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization())
      XCTAssertTrue(result.completed, result.message)

      XCTAssertEqual(uninstaller.calls, 0)
      XCTAssertFalse(service.isRetiring)
      let ping = await withCheckedContinuation { c in endpoint.ping { c.resume(returning: $0) } }
      let version = await withCheckedContinuation { c in
        endpoint.helperVersion { c.resume(returning: $0) }
      }
      XCTAssertTrue(ping, "the app keeps using this helper")
      XCTAssertEqual(version, "28")
      do {
        // The disks now hold nothing to remove, so planning itself refuses;
        // what matters is that the helper took the request.
        _ = try await service.removal(ticketID: nil, confirmation: "", authorization: nil)
      } catch let error as ClosedEngineHelperError {
        XCTFail("the helper must still take work, got \(error)")
      } catch {}
    }

    func testHelperErrorCodesKeepTheirValuesAcrossVersions() {
      // XPC carries these as NSError codes between app and helper builds. Swift
      // numbers cases with a value first, then the rest in order; new cases
      // go last so none of these ever changes.
      let codes: [(ClosedEngineHelperError, Int)] = [
        (.unsupportedDevice("x"), 0), (.busy, 1), (.invalidOperation, 2),
        (.invalidMachineOwnerCredentials, 3), (.invalidClientRequirement, 4),
        (.transcriptDeviceMismatch, 5), (.transcriptIncomplete, 6), (.transcriptPlanMismatch, 7),
        (.installConfPlanIncomplete, 8), (.installConfTargetMismatch, 9),
        (.installConfReplay, 10), (.retiring, 11), (.beingReplaced, 12),
        (.earlierRemovalUnfinished, 13), (.earlierInstallRecordUncleared, 14),
      ]
      for (error, code) in codes {
        XCTAssertEqual((error as NSError).code, code, "\(error)")
      }
    }

    func testFailedRemovalKeepsInstallJournals() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let journals = root.appendingPathComponent("execution-journals", isDirectory: true)
      try FileManager.default.createDirectory(at: journals, withIntermediateDirectories: false)
      let service = server(root: root, disk: FakeRemovalDisk(failAt: 3))
      let inspection = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let result = try await service.removal(
        ticketID: XCTUnwrap(inspection.ticket).id, confirmation: OmarchyRemovalTicket.confirmation,
        authorization: authorization())
      XCTAssertFalse(result.completed)
      XCTAssertTrue(FileManager.default.fileExists(atPath: journals.path))
    }

    func testServerFreeSpaceNeedsItsOwnPhraseAndNeverClaimsRemoval() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let disk = FakeRemovalDisk(F.freeSpaceOnly(), install: nil)
      let service = server(root: root, disk: disk)
      let firstReply = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let first = try XCTUnwrap(firstReply.ticket)
      XCTAssertEqual(first.kind, .freeSpace)
      do {
        _ = try await service.removal(
          ticketID: first.id, confirmation: OmarchyRemovalTicket.confirmation,
          authorization: authorization())
        XCTFail("Deletion phrase accepted for free space")
      } catch {}
      let secondReply = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let second = try XCTUnwrap(secondReply.ticket)
      let result = try await service.removal(
        ticketID: second.id, confirmation: "return free space to macos",
        authorization: authorization())
      XCTAssertTrue(result.completed)
      XCTAssertEqual(result.message, "The free space is now part of macOS.")
      XCTAssertEqual(disk.operations, ["grow:\(F.mac)"])
    }

    func testServerFreeSpaceResizeFailureDoesNotMentionRemoval() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let disk = FakeRemovalDisk(F.freeSpaceOnly(), install: nil, failAt: 1)
      let service = server(root: root, disk: disk)
      let ticketReply = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let ticket = try XCTUnwrap(ticketReply.ticket)
      let result = try await service.removal(
        ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization())
      XCTAssertFalse(result.completed)
      XCTAssertTrue(result.requiresReview)
      XCTAssertTrue(result.message.hasPrefix("macOS couldn’t confirm it took the free space."))
      XCTAssertFalse(result.message.contains("Omarchy"))
    }

    func testServerRefusalCarriesTheExactFinding() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let service = server(root: root, disk: FakeRemovalDisk(F.windows(), install: nil))
      do {
        _ = try await service.removal(ticketID: nil, confirmation: "", authorization: nil)
        XCTFail("Windows layout accepted")
      } catch {
        XCTAssertTrue((error as? RemovalFailure)?.message.contains("“BOOTCAMP”") == true)
      }
    }

    func testCredentialAndAdministratorRejectionPrecedeDeletion() async throws {
      for rejectAdmin in [false, true] {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = FakeRemovalDisk()
        let service = ClosedEngineHelperServer(
          workingDirectory: root, executor: UnusedRemovalHandoffExecutor(),
          credentialValidator: RemovalCredentials(reject: !rejectAdmin), removalDisks: disk,
          removalAdminValidator: { _ in
            if rejectAdmin { throw RemovalFailure(message: "not administrator") }
          })
        let inspection = try await service.removal(
          ticketID: nil, confirmation: "", authorization: nil)
        let result = try await service.removal(
          ticketID: XCTUnwrap(inspection.ticket).id,
          confirmation: OmarchyRemovalTicket.confirmation, authorization: authorization())
        XCTAssertFalse(result.completed)
        XCTAssertTrue(disk.operations.isEmpty)
      }
    }

    func testServerSetsTheStartupDiskWithTheAccountFromTheSheet() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let disk = FakeRemovalDisk()
      disk.startupState = .other("Omarchy")
      disk.startupAfterSet = [.success(.macOS)]
      let service = server(root: root, disk: disk)
      let inspection = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let ticket = try XCTUnwrap(inspection.ticket)
      XCTAssertEqual(ticket.startupDisk?.detail, "Your Mac starts up from “Omarchy” now")
      let result = try await service.removal(
        ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization())
      XCTAssertTrue(result.completed, result.message)
      XCTAssertEqual(disk.startupPasswords, [Data("test-password".utf8)])
      XCTAssertEqual(disk.operations.count, 5)
    }

    func testServerStartupFailureSaysNothingWasDeletedAndKeepsNoRecord() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let disk = FakeRemovalDisk()
      disk.startupState = .other("Omarchy")
      disk.startupAfterSet = [
        .failure(RemovalStartupRefusal(reason: "Failed to authenticate owner"))
      ]
      let service = server(root: root, disk: disk)
      let inspection = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let result = try await service.removal(
        ticketID: XCTUnwrap(inspection.ticket).id, confirmation: OmarchyRemovalTicket.confirmation,
        authorization: authorization())
      XCTAssertFalse(result.completed)
      XCTAssertFalse(result.requiresReview)
      XCTAssertEqual(
        result.message,
        "macOS didn’t set “Macintosh HD” as the startup disk. It reported: “Failed to authenticate owner”. Nothing was deleted."
      )
      XCTAssertTrue(disk.operations.isEmpty)
      XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
      let next = try await service.removal(ticketID: nil, confirmation: "", authorization: nil)
      XCTAssertNotNil(next.ticket, "a refused startup change doesn't block the next review")
    }

    func testARefusedStubDeleteThatChangedNothingKeepsNoRecord() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let disk = FakeRemovalDisk(failAt: 1)
      let service = server(root: root, disk: disk)
      let inspection = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let result = try await service.removal(
        ticketID: XCTUnwrap(inspection.ticket).id, confirmation: OmarchyRemovalTicket.confirmation,
        authorization: authorization())
      XCTAssertFalse(result.completed)
      XCTAssertFalse(result.requiresReview)
      XCTAssertEqual(result.message, "injected command failure No disk changes were made.")
      XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
      let next = try await service.removal(ticketID: nil, confirmation: "", authorization: nil)
      XCTAssertNotNil(next.ticket, "an untouched disk doesn't block the next review")
    }

    func testARefusedStubDeleteAfterTheStartupSwitchSaysSo() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let disk = FakeRemovalDisk(failAt: 1)
      disk.startupState = .other("Omarchy")
      disk.startupAfterSet = [.success(.macOS)]
      let service = server(root: root, disk: disk)
      let inspection = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let ticket = try XCTUnwrap(inspection.ticket)
      let result = try await service.removal(
        ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization())
      XCTAssertFalse(result.requiresReview)
      XCTAssertEqual(
        result.message,
        "injected command failure Your Mac now starts up from macOS “Macintosh HD”. Nothing was deleted."
      )
      XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testAStubDeleteThatFailedHalfwayKeepsTheRecord() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let disk = FakeRemovalDisk(failAt: 1)
      disk.deleteChangesBeforeFailing = true
      let service = server(root: root, disk: disk)
      let inspection = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let result = try await service.removal(
        ticketID: XCTUnwrap(inspection.ticket).id, confirmation: OmarchyRemovalTicket.confirmation,
        authorization: authorization())
      XCTAssertTrue(result.requiresReview)
      XCTAssertTrue(result.message.hasPrefix("Removal stopped, and some data in"))
      XCTAssertEqual(
        try FileManager.default.contentsOfDirectory(atPath: root.path).filter {
          $0.hasPrefix("removal-")
        }.count, 1)
    }

    func testInterruptedJournalBlocksNewRequestsAfterHelperRestart() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let disk = FakeRemovalDisk(failAt: 3)
      let first = server(root: root, disk: disk)
      let inspection = try await first.removal(ticketID: nil, confirmation: "", authorization: nil)
      let result = try await first.removal(
        ticketID: XCTUnwrap(inspection.ticket).id, confirmation: OmarchyRemovalTicket.confirmation,
        authorization: authorization())
      XCTAssertFalse(result.completed)
      XCTAssertTrue(result.message.contains("some data in “Omarchy” may already be deleted"))
      let restarted = server(root: root, disk: disk)
      do {
        _ = try await restarted.removal(ticketID: nil, confirmation: "", authorization: nil)
        XCTFail("Interrupted removal was ignored")
      } catch { XCTAssertTrue(error.localizedDescription.contains("earlier removal")) }
    }

    func testCompleteJournalFromEarlierVersionDoesNotBlock() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let old = #"{"plan":{"members":[],"targetMacOSBytes":1},"phase":"complete"}"#
      try Data(old.utf8).write(to: root.appendingPathComponent("removal-\(UUID()).json"))
      let service = server(root: root, disk: FakeRemovalDisk())
      let inspection = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      XCTAssertNotNil(inspection.ticket)
      try Data(#"{"phase":"removing-x"}"#.utf8).write(
        to: root.appendingPathComponent("removal-\(UUID()).json"))
      do {
        _ = try await service.removal(ticketID: nil, confirmation: "", authorization: nil)
        XCTFail("Interrupted removal was ignored")
      } catch { XCTAssertTrue(error.localizedDescription.contains("earlier removal")) }
    }

    func testResizeFailureReportsDataRemovedWithoutSuccess() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let disk = FakeRemovalDisk(failAt: 5)
      let service = server(root: root, disk: disk)
      let inspection = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let result = try await service.removal(
        ticketID: XCTUnwrap(inspection.ticket).id, confirmation: OmarchyRemovalTicket.confirmation,
        authorization: authorization())
      XCTAssertFalse(result.completed)
      XCTAssertTrue(result.message.contains("“Omarchy” was removed"))
      XCTAssertFalse(result.message.contains("No disk changes"))
      let files = try FileManager.default.contentsOfDirectory(
        at: root, includingPropertiesForKeys: nil)
      let data = try Data(contentsOf: XCTUnwrap(files.first))
      let text = String(decoding: data, as: UTF8.self)
      XCTAssertFalse(text.contains("test-password"))
      XCTAssertFalse(text.contains("Test Owner"))
    }

    func testHelperRejectsForeignTicketBeforeAuthenticationOrDeletion() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let disk = FakeRemovalDisk()
      let service = server(root: root, disk: disk)
      _ = try await service.removal(ticketID: nil, confirmation: "", authorization: nil)
      do {
        _ = try await service.removal(
          ticketID: UUID(), confirmation: OmarchyRemovalTicket.confirmation,
          authorization: authorization())
        XCTFail("Foreign ticket accepted")
      } catch {}
      XCTAssertTrue(disk.operations.isEmpty)
    }

    func testInstallAndAnotherRemovalAreBlockedWhileRemoving() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let disk = BlockingRemovalDisk()
      let service = ClosedEngineHelperServer(
        workingDirectory: root, executor: UnusedRemovalHandoffExecutor(),
        credentialValidator: RemovalCredentials(reject: false), removalDisks: disk,
        removalAdminValidator: { _ in })
      let inspection = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let ticket = try XCTUnwrap(inspection.ticket)
      let auth = try authorization()
      let task = Task {
        try await service.removal(
          ticketID: ticket.id, confirmation: OmarchyRemovalTicket.confirmation, authorization: auth)
      }
      let entered = await Task.detached { disk.waitUntilEntered() }.value
      defer { disk.resume.signal() }
      XCTAssertTrue(entered)
      do {
        _ = try await service.removal(ticketID: nil, confirmation: "", authorization: nil)
        XCTFail("Concurrent removal accepted")
      } catch { XCTAssertEqual(error as? ClosedEngineHelperError, .busy) }
      do {
        _ = try await service.submit(packageDirectory: .standardInput, authorization: auth)
        XCTFail("Concurrent install accepted")
      } catch { XCTAssertEqual(error as? ClosedEngineHelperError, .busy) }
      disk.resume.signal()
      let result = try await task.value
      XCTAssertTrue(result.completed)
    }

    func testSystemAccountIsNotAcceptedAsAdministrator() throws {
      XCTAssertThrowsError(
        try requireRemovalAdministrator(
          MachineOwnerAuthorization(username: "nobody", password: Data("unused".utf8))))
    }

    // MARK: Helpers

    private func assertRefusal(
      _ disk: FakeRemovalDisk, _ message: String, file: StaticString = #filePath,
      line: UInt = #line
    ) {
      XCTAssertThrowsError(try OmarchyRemovalPlan(disks: disk), file: file, line: line) { error in
        XCTAssertEqual((error as? RemovalFailure)?.message, message, file: file, line: line)
      }
      XCTAssertTrue(disk.operations.isEmpty, file: file, line: line)
    }

    private func assertRefusalPrefix(
      _ disk: FakeRemovalDisk, _ prefix: String, file: StaticString = #filePath,
      line: UInt = #line
    ) {
      XCTAssertThrowsError(try OmarchyRemovalPlan(disks: disk), file: file, line: line) { error in
        let message = (error as? RemovalFailure)?.message ?? "\(error)"
        XCTAssertTrue(message.hasPrefix(prefix), message, file: file, line: line)
        XCTAssertTrue(message.hasSuffix("Nothing was changed."), message, file: file, line: line)
      }
    }

    private func server(root: URL, disk: FakeRemovalDisk) -> ClosedEngineHelperServer {
      ClosedEngineHelperServer(
        workingDirectory: root, executor: UnusedRemovalHandoffExecutor(),
        credentialValidator: RemovalCredentials(reject: false), removalDisks: disk,
        removalAdminValidator: { _ in })
    }
    @discardableResult
    private func writeRecord(_ root: URL, _ id: UUID, phase: String, retired: Bool?) throws -> URL {
      var object: [String: Any] = [
        "plan": ["members": [], "targetMacOSBytes": 1], "phase": phase,
      ]
      if let retired { object["executionJournalsRetired"] = retired }
      let record = root.appendingPathComponent("removal-\(id.uuidString).json")
      try JSONSerialization.data(withJSONObject: object).write(to: record)
      return record
    }
    private func makeInstallJournals(_ root: URL) throws -> URL {
      let journals = root.appendingPathComponent("execution-journals", isDirectory: true)
      try FileManager.default.createDirectory(at: journals, withIntermediateDirectories: false)
      try Data(#"{"completion":"awaiting_recovery"}"#.utf8).write(
        to: journals.appendingPathComponent("abc.jsonl"))
      return journals
    }
    private func recordedRetirement(_ record: URL) throws -> Bool? {
      let object = try JSONSerialization.jsonObject(with: Data(contentsOf: record))
      return (object as? [String: Any])?["executionJournalsRetired"] as? Bool
    }
    /// What an install request runs into. Past the gates it fails on the
    /// test's stand-in package, never reaching the engine.
    private func submitError(_ service: ClosedEngineHelperServer) async -> (any Error)? {
      do {
        _ = try await service.submit(
          packageDirectory: .standardInput, authorization: authorization())
        return nil
      } catch {
        return error
      }
    }
    private func authorization() throws -> MachineOwnerAuthorization {
      try MachineOwnerAuthorization(username: "test-admin", password: Data("test-password".utf8))
    }
    private func temporaryDirectory() throws -> URL {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "removal-tests-\(UUID())")
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      return root
    }

    // MARK: Trapped APFS space recovery (PR 1.4 / TKT-006 + TKT-007)

    func testNormalInstallationAndFreeSpaceRemovalsSurviveCapacityCeilingGrowth() throws {
      for (name, snapshot, install) in [
        ("converged", F.converged(), F.convergedInstall as F.Install?),
        ("alarm", F.alarm(), F.alarmInstall as F.Install?),
        ("fedora", F.fedora(), F.fedoraInstall as F.Install?),
        ("freeSpaceOnly", F.freeSpaceOnly(), nil as F.Install?),
      ] {
        let disk = FakeRemovalDisk(snapshot, install: install)
        let originalCeiling = try XCTUnwrap(disk.state.macOSContainerCeiling)
        let plan = try OmarchyRemovalPlan(disks: disk)
        var phases = [String]()
        try OmarchyRemovalExecutor(disks: disk).execute(plan) { phases.append($0) }
        XCTAssertEqual(phases.last, "complete", name)
        XCTAssertGreaterThan(disk.state.macOSContainerCeiling ?? 0, originalCeiling, name)
        XCTAssertEqual(
          disk.state.macOSContainerCeiling,
          disk.state.partitions.first { $0.uuid == F.mac }?.size,
          name
        )
      }
    }

    func testActiveResizeGuardRunsStrictlyBeforeSnapshotInPlanAndExecute() throws {
      let blockedPlanDisk = FakeRemovalDisk(F.trappedSpace(), install: nil)
      blockedPlanDisk.safetyProbe = StubRemovalHostSafetyProbe(activeResize: true)
      XCTAssertThrowsError(try OmarchyRemovalPlan(disks: blockedPlanDisk)) { error in
        XCTAssertEqual((error as? RemovalFailure)?.message, RemovalText.activeResizeRunning)
      }
      XCTAssertEqual(blockedPlanDisk.snapshotCalls, 0)

      let disk = FakeRemovalDisk(F.trappedSpace(), install: nil)
      let plan = try OmarchyRemovalPlan(disks: disk)
      disk.snapshotCalls = 0
      disk.safetyProbe = StubRemovalHostSafetyProbe(activeResize: true)
      var phases = [String]()
      XCTAssertThrowsError(
        try OmarchyRemovalExecutor(disks: disk).execute(plan) { phases.append($0) }
      ) { error in
        XCTAssertEqual((error as? RemovalFailure)?.message, RemovalText.activeResizeRunning)
      }
      XCTAssertEqual(disk.snapshotCalls, 0)
      XCTAssertEqual(phases, [])
      XCTAssertEqual(disk.operations, [])
    }

    func testBootSessionAndLegacyFallbackRebootGateCoversAllBoundaries() throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }

      let idlePS = "  1 Thu Dec 10 11:00:00 2026 /sbin/launchd\n"
      let boot1 = "11111111-1111-4111-8111-111111111111"
      let boot2 = "22222222-2222-4222-8222-222222222222"
      let boot3 = "33333333-3333-4333-8333-333333333333"
      let boot1Time = Date(timeIntervalSince1970: 1_800_000_000)
      let boot1Now = Date(timeIntervalSince1970: 1_800_000_300)
      let boot2Time = Date(timeIntervalSince1970: 1_800_001_000)
      let boot2Now = Date(timeIntervalSince1970: 1_800_001_300)
      let boot3Time = Date(timeIntervalSince1970: 1_800_002_000)
      let boot3Now = Date(timeIntervalSince1970: 1_800_002_300)
      let geometry = TrappedSpaceGeometry(
        disk: "disk0",
        partitionIdentifier: "disk0s2",
        partitionOffset: 524_312_576,
        storeUUID: "00000000-0000-0000-0000-000000000002",
        containerUUID: "00000000-0000-0000-0000-000000000010",
        partitionBytes: 994_662_584_320,
        containerCeilingBytes: 842_663_104_512
      )
      let differentGeometry = TrappedSpaceGeometry(
        disk: "disk0",
        partitionIdentifier: "disk0s2",
        partitionOffset: 524_312_576,
        storeUUID: "00000000-0000-0000-0000-000000000002",
        containerUUID: "00000000-0000-0000-0000-000000000010",
        partitionBytes: 994_662_584_320,
        containerCeilingBytes: 700_000_000_000
      )
      try InstallBootSessionMarker.write(uuid: boot1, in: root)

      let obsFileURL = root.appendingPathComponent(
        InstallBootSessionMarker.trappedObservationFileName, isDirectory: false
      )
      func stampObservationMtime(_ date: Date) throws {
        try FileManager.default.setAttributes(
          [.modificationDate: date], ofItemAtPath: obsFileURL.path)
      }

      // 1. Same boot-session UUID (Veto 1) refuses AND records the current
      //    trapped geometry so one clean restart authorizes Boot 2.
      let sameBootProbe = SystemRemovalHostSafetyProbe(
        workingDirectory: root,
        activeResizeDetector: ActiveAPFSResizeDetector(runPS: { idlePS }),
        readBootSessionUUID: { boot1 },
        readBootTime: { boot1Time },
        readNow: { boot1Now }
      )
      XCTAssertThrowsError(try sameBootProbe.requireRebootBeforeTrappedSpaceRecovery(for: geometry))
      { error in
        XCTAssertEqual(
          (error as? RemovalFailure)?.message,
          RemovalText.restartRequiredBeforeTrappedSpaceRecovery
        )
      }
      try stampObservationMtime(boot1Now)
      if case .present(let recorded, _) = InstallBootSessionMarker.readTrappedObservation(in: root)
      {
        XCTAssertEqual(recorded.bootSessionUUID, boot1)
        XCTAssertTrue(recorded.matches(geometry))
      } else {
        XCTFail("Expected Boot 1 veto to record trapped observation")
      }

      // After rebooting to Boot 2, the Boot 1 observation (mtime < boot2Time,
      // observedAt < boot2Time, age <= 24h) authorizes recovery immediately.
      let boot2FromBoot1Probe = SystemRemovalHostSafetyProbe(
        workingDirectory: root,
        activeResizeDetector: ActiveAPFSResizeDetector(runPS: { idlePS }),
        readBootSessionUUID: { boot2 },
        readBootTime: { boot2Time },
        readNow: { boot2Now }
      )
      XCTAssertNoThrow(
        try boot2FromBoot1Probe.requireRebootBeforeTrappedSpaceRecovery(for: geometry)
      )

      // 1b. Observation modified on/after current bootTime (or expired > 24h)
      //     MUST NOT authorize recovery.
      try stampObservationMtime(boot2Time)
      XCTAssertThrowsError(
        try boot2FromBoot1Probe.requireRebootBeforeTrappedSpaceRecovery(for: geometry)
      ) { error in
        XCTAssertEqual(
          (error as? RemovalFailure)?.message,
          RemovalText.restartRequiredBeforeTrappedSpaceRecovery
        )
      }
      try InstallBootSessionMarker.clearTrappedObservation(in: root)

      // Expired observation (> 24h old) cannot authorize a later incident.
      let staleObservation = TrappedSpaceObservation(
        bootSessionUUID: boot1,
        storeUUID: geometry.storeUUID,
        containerUUID: geometry.containerUUID,
        partitionOffset: geometry.partitionOffset,
        partitionBytes: geometry.partitionBytes,
        containerCeilingBytes: geometry.containerCeilingBytes,
        observedAtUnixSeconds: boot1Now.timeIntervalSince1970
      )
      try InstallBootSessionMarker.writeTrappedObservation(staleObservation, in: root)
      try stampObservationMtime(boot1Now)
      let expiredProbe = SystemRemovalHostSafetyProbe(
        workingDirectory: root,
        activeResizeDetector: ActiveAPFSResizeDetector(runPS: { idlePS }),
        readBootSessionUUID: { boot2 },
        readBootTime: { boot1Now.addingTimeInterval(25 * 60 * 60) },
        readNow: { boot1Now.addingTimeInterval(25 * 60 * 60 + 60) }
      )
      XCTAssertThrowsError(try expiredProbe.requireRebootBeforeTrappedSpaceRecovery(for: geometry))
      { error in
        XCTAssertEqual(
          (error as? RemovalFailure)?.message,
          RemovalText.restartRequiredBeforeTrappedSpaceRecovery
        )
      }
      try InstallBootSessionMarker.clearTrappedObservation(in: root)

      // 1c. Revisiting an expired observation on the SAME boot refreshes its
      //     timestamp so the subsequent reboot authorizes recovery cleanly.
      try InstallBootSessionMarker.writeTrappedObservation(staleObservation, in: root)
      try stampObservationMtime(boot1Now)
      let laterSameBootNow = boot1Now.addingTimeInterval(25 * 60 * 60)
      let sameBootRefreshProbe = SystemRemovalHostSafetyProbe(
        workingDirectory: root,
        activeResizeDetector: ActiveAPFSResizeDetector(runPS: { idlePS }),
        readBootSessionUUID: { boot1 },
        readBootTime: { boot1Time },
        readNow: { laterSameBootNow }
      )
      XCTAssertThrowsError(
        try sameBootRefreshProbe.requireRebootBeforeTrappedSpaceRecovery(for: geometry)
      )
      if case .present(let refreshed, _) = InstallBootSessionMarker.readTrappedObservation(in: root)
      {
        XCTAssertEqual(refreshed.observedAtUnixSeconds, laterSameBootNow.timeIntervalSince1970)
      } else {
        XCTFail("Expected same-boot revisit to refresh observation timestamp")
      }
      try InstallBootSessionMarker.clearTrappedObservation(in: root)

      // 1d. Execution (allowRecordingObservation: false) NEVER writes an
      //     observation on refusal and directs the owner to reopen Remove
      //     Omarchy rather than claiming the layout was recorded.
      let execNoWriteProbe = SystemRemovalHostSafetyProbe(
        workingDirectory: root,
        activeResizeDetector: ActiveAPFSResizeDetector(runPS: { idlePS }),
        readBootSessionUUID: { boot2 },
        readBootTime: { boot2Time },
        readNow: { boot2Now }
      )
      XCTAssertThrowsError(
        try execNoWriteProbe.requireRebootBeforeTrappedSpaceRecovery(
          for: geometry,
          allowRecordingObservation: false
        )
      ) { error in
        let message = (error as? RemovalFailure)?.message ?? ""
        XCTAssertEqual(message, RemovalText.restartObservationExpiredReopenReview)
        XCTAssertFalse(message.contains("This layout has been recorded"))
      }
      XCTAssertEqual(InstallBootSessionMarker.readTrappedObservation(in: root), .absent)

      // 2. Old Boot-1 marker with NO prior observation (for example an external
      //    or unrecorded resize on Boot 2) MUST NOT authorize same-boot recovery.
      //    It records (boot2, geometry) and refuses until Boot 3!
      let boot2ExternalProbe = SystemRemovalHostSafetyProbe(
        workingDirectory: root,
        activeResizeDetector: ActiveAPFSResizeDetector(runPS: { idlePS }),
        readBootSessionUUID: { boot2 },
        readBootTime: { boot2Time },
        readNow: { boot2Now }
      )
      XCTAssertThrowsError(
        try boot2ExternalProbe.requireRebootBeforeTrappedSpaceRecovery(for: geometry)
      ) { error in
        XCTAssertEqual(
          (error as? RemovalFailure)?.message,
          RemovalText.restartRequiredBeforeTrappedSpaceRecovery
        )
      }
      try stampObservationMtime(boot2Now)
      if case .present(let recorded, _) = InstallBootSessionMarker.readTrappedObservation(in: root)
      {
        XCTAssertEqual(recorded.bootSessionUUID, boot2)
        XCTAssertEqual(recorded.storeUUID, geometry.storeUUID)
        XCTAssertEqual(recorded.containerUUID, geometry.containerUUID)
        XCTAssertEqual(recorded.partitionOffset, geometry.partitionOffset)
        XCTAssertEqual(recorded.partitionBytes, geometry.partitionBytes)
        XCTAssertEqual(recorded.containerCeilingBytes, geometry.containerCeilingBytes)
      } else {
        XCTFail("Expected Boot 2 observation to be present")
      }
      // Retrying on Boot 2 still refuses.
      XCTAssertThrowsError(
        try boot2ExternalProbe.requireRebootBeforeTrappedSpaceRecovery(for: geometry)
      )
      try stampObservationMtime(boot2Now)
      // After rebooting to Boot 3, the recorded geometry from Boot 2 is authorized.
      let boot3Probe = SystemRemovalHostSafetyProbe(
        workingDirectory: root,
        activeResizeDetector: ActiveAPFSResizeDetector(runPS: { idlePS }),
        readBootSessionUUID: { boot3 },
        readBootTime: { boot3Time },
        readNow: { boot3Now }
      )
      XCTAssertNoThrow(try boot3Probe.requireRebootBeforeTrappedSpaceRecovery(for: geometry))

      // A DIFFERENT trapped geometry on Boot 3 cannot reuse Boot 2's observation.
      XCTAssertThrowsError(
        try boot3Probe.requireRebootBeforeTrappedSpaceRecovery(for: differentGeometry)
      ) { error in
        XCTAssertEqual(
          (error as? RemovalFailure)?.message,
          RemovalText.restartRequiredBeforeTrappedSpaceRecovery
        )
      }
      // Clearing the observation (as completed removal / healthy inspection / submit does)
      // resets authorization.
      try InstallBootSessionMarker.clearTrappedObservation(in: root)
      XCTAssertEqual(InstallBootSessionMarker.readTrappedObservation(in: root), .absent)

      // 2b. Healthy non-trapped inspection through OmarchyRemovalPlan clears any
      //     leftover observation (for example after an external Terminal repair)
      //     and fails closed if clearing fails.
      try InstallBootSessionMarker.writeTrappedObservation(staleObservation, in: root)
      XCTAssertNotEqual(InstallBootSessionMarker.readTrappedObservation(in: root), .absent)
      let healthyDisk = FakeRemovalDisk(F.freeSpaceOnly(), install: nil)
      healthyDisk.safetyProbe = SystemRemovalHostSafetyProbe(
        workingDirectory: root,
        activeResizeDetector: ActiveAPFSResizeDetector(runPS: { idlePS })
      )
      _ = try OmarchyRemovalPlan(disks: healthyDisk)
      XCTAssertEqual(InstallBootSessionMarker.readTrappedObservation(in: root), .absent)

      let failingClearDisk = FakeRemovalDisk(F.freeSpaceOnly(), install: nil)
      failingClearDisk.safetyProbe = SystemRemovalHostSafetyProbe(
        workingDirectory: root,
        activeResizeDetector: ActiveAPFSResizeDetector(runPS: { idlePS }),
        clearObservation: { _ in throw CocoaError(.fileWriteNoPermission) }
      )
      XCTAssertThrowsError(try OmarchyRemovalPlan(disks: failingClearDisk)) { error in
        XCTAssertEqual((error as? RemovalFailure)?.message, RemovalText.rebootStateUnverifiable)
      }

      // 3. Corrupted observation or write failure fails closed with
      //    rebootStateUnverifiable (never looping on restartRequired).
      try Data("corrupt-json".utf8).write(to: obsFileURL)
      XCTAssertThrowsError(try boot3Probe.requireRebootBeforeTrappedSpaceRecovery(for: geometry)) {
        error in
        XCTAssertEqual((error as? RemovalFailure)?.message, RemovalText.rebootStateUnverifiable)
      }
      try InstallBootSessionMarker.clearTrappedObservation(in: root)

      let writeFailureProbe = SystemRemovalHostSafetyProbe(
        workingDirectory: root,
        activeResizeDetector: ActiveAPFSResizeDetector(runPS: { idlePS }),
        readBootSessionUUID: { boot2 },
        readBootTime: { boot2Time },
        readNow: { boot2Now },
        writeObservation: { _, _ in throw CocoaError(.fileWriteNoPermission) }
      )
      XCTAssertThrowsError(
        try writeFailureProbe.requireRebootBeforeTrappedSpaceRecovery(for: geometry)
      ) { error in
        XCTAssertEqual((error as? RemovalFailure)?.message, RemovalText.rebootStateUnverifiable)
      }

      // 4. Malformed / truncated boot-session marker fails closed.
      try Data("11111111-truncated\n".utf8).write(
        to: root.appendingPathComponent(InstallBootSessionMarker.fileName)
      )
      XCTAssertThrowsError(try boot3Probe.requireRebootBeforeTrappedSpaceRecovery(for: geometry))

      // 5. Veto 2: any execution-journals/ file modified at or after bootTime
      //    vetoes recovery even when a valid prior-boot observation exists!
      try InstallBootSessionMarker.write(uuid: boot1, in: root)
      try InstallBootSessionMarker.writeTrappedObservation(staleObservation, in: root)
      try stampObservationMtime(boot1Now)
      let journalsDir = root.appendingPathComponent("execution-journals", isDirectory: true)
      try FileManager.default.createDirectory(
        at: journalsDir,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      let perfFile = journalsDir.appendingPathComponent("run.performance.jsonl")
      try Data("{\"stage\":\"apfs\"}\n".utf8).write(to: perfFile)
      // Boundary (mtime == boot2Time) vetoes even with a valid Boot 1 observation!
      try FileManager.default.setAttributes(
        [.modificationDate: boot2Time],
        ofItemAtPath: perfFile.path
      )
      XCTAssertThrowsError(
        try boot2FromBoot1Probe.requireRebootBeforeTrappedSpaceRecovery(for: geometry)
      ) { error in
        XCTAssertEqual(
          (error as? RemovalFailure)?.message,
          RemovalText.restartRequiredBeforeTrappedSpaceRecovery
        )
      }
      try InstallBootSessionMarker.clearTrappedObservation(in: root)

      // 5b. clearTrappedObservation propagates unlink failures (never silently
      //     drops errors before settlement becomes durable).
      let lockedRoot = try temporaryDirectory()
      defer {
        _ = chmod(lockedRoot.path, 0o700)
        try? FileManager.default.removeItem(at: lockedRoot)
      }
      let obsDir = lockedRoot.appendingPathComponent(
        InstallBootSessionMarker.trappedObservationFileName, isDirectory: true
      )
      try FileManager.default.createDirectory(at: obsDir, withIntermediateDirectories: true)
      XCTAssertThrowsError(try InstallBootSessionMarker.clearTrappedObservation(in: lockedRoot))

      // 6. Fresh helper install (absent marker + absent journals) stamps
      //    observation on first discovery and allows only after reboot.
      let freshRoot = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: freshRoot) }
      let unknownBoot1 = SystemRemovalHostSafetyProbe(
        workingDirectory: freshRoot,
        activeResizeDetector: ActiveAPFSResizeDetector(runPS: { idlePS }),
        readBootSessionUUID: { boot1 },
        readBootTime: { boot1Time },
        readNow: { boot1Now }
      )
      XCTAssertThrowsError(try unknownBoot1.requireRebootBeforeTrappedSpaceRecovery(for: geometry))
      { error in
        XCTAssertEqual(
          (error as? RemovalFailure)?.message,
          RemovalText.restartRequiredBeforeTrappedSpaceRecovery
        )
      }
      try FileManager.default.setAttributes(
        [.modificationDate: boot1Now],
        ofItemAtPath: freshRoot.appendingPathComponent(
          InstallBootSessionMarker.trappedObservationFileName
        ).path
      )
      // Retrying on Boot 1 still refuses.
      XCTAssertThrowsError(try unknownBoot1.requireRebootBeforeTrappedSpaceRecovery(for: geometry))
      try FileManager.default.setAttributes(
        [.modificationDate: boot1Now],
        ofItemAtPath: freshRoot.appendingPathComponent(
          InstallBootSessionMarker.trappedObservationFileName
        ).path
      )
      // After rebooting to Boot 2, matching observation authorizes repair.
      let unknownBoot2 = SystemRemovalHostSafetyProbe(
        workingDirectory: freshRoot,
        activeResizeDetector: ActiveAPFSResizeDetector(runPS: { idlePS }),
        readBootSessionUUID: { boot2 },
        readBootTime: { boot2Time },
        readNow: { boot2Now }
      )
      XCTAssertNoThrow(try unknownBoot2.requireRebootBeforeTrappedSpaceRecovery(for: geometry))

      // 7. Missing workingDirectory, unreadable sysctl, or unreadable journal dir -> fail closed.
      let nilWorkingDir = SystemRemovalHostSafetyProbe(
        workingDirectory: nil,
        activeResizeDetector: ActiveAPFSResizeDetector(runPS: { idlePS }),
        readBootSessionUUID: { boot2 },
        readBootTime: { boot2Time },
        readNow: { boot2Now }
      )
      XCTAssertThrowsError(try nilWorkingDir.requireRebootBeforeTrappedSpaceRecovery(for: geometry))

      let unreadableSysctl = SystemRemovalHostSafetyProbe(
        workingDirectory: root,
        activeResizeDetector: ActiveAPFSResizeDetector(runPS: { idlePS }),
        readBootSessionUUID: {
          throw AppleSiliconHostInspectionError.hardwarePropertyUnavailable("kern.bootsessionuuid")
        },
        readBootTime: { boot2Time },
        readNow: { boot2Now }
      )
      XCTAssertThrowsError(
        try unreadableSysctl.requireRebootBeforeTrappedSpaceRecovery(for: geometry)
      )

      let unreadableDir = SystemRemovalHostSafetyProbe(
        workingDirectory: root,
        activeResizeDetector: ActiveAPFSResizeDetector(runPS: { idlePS }),
        readBootSessionUUID: { boot2 },
        readBootTime: { boot2Time },
        readNow: { boot2Now },
        readMarker: { _ in .absent },
        readNewestJournalMtime: { _ in .unreadable }
      )
      XCTAssertThrowsError(try unreadableDir.requireRebootBeforeTrappedSpaceRecovery(for: geometry))
    }

    func testTrappedSpaceNotchCalculatorPrefers2GiBThen1GiBAndHandlesBoundaries() {
      let oneMiB: UInt64 = 1 << 20
      let oneGiB: UInt64 = 1 << 30
      let twoGiB: UInt64 = 2 << 30

      // Trapped == 0, 16 MiB, exact 32 MiB -> nil (no grow-only notch >= 32 MiB).
      XCTAssertNil(
        RemovalLayout.trappedSpaceNotchBytes(
          partitionSize: 500 * oneGiB, containerCeiling: 500 * oneGiB))
      XCTAssertNil(
        RemovalLayout.trappedSpaceNotchBytes(
          partitionSize: 500 * oneGiB, containerCeiling: 500 * oneGiB - 16 * oneMiB))
      XCTAssertNil(
        RemovalLayout.trappedSpaceNotchBytes(
          partitionSize: 500 * oneGiB, containerCeiling: 500 * oneGiB - 32 * oneMiB))

      // Minimum eligible boundary: trapped == 32 MiB + 1 MiB -> 32 MiB notch.
      let minNotch = RemovalLayout.trappedSpaceNotchBytes(
        partitionSize: 500 * oneGiB,
        containerCeiling: 500 * oneGiB - 33 * oneMiB
      )
      XCTAssertEqual(minNotch, 500 * oneGiB - 32 * oneMiB)

      // 1 GiB + 1 MiB trapped -> 1 GiB notch (preferred over smaller deltas).
      let oneGiBNotch = RemovalLayout.trappedSpaceNotchBytes(
        partitionSize: 500 * oneGiB,
        containerCeiling: 500 * oneGiB - oneGiB - oneMiB
      )
      XCTAssertEqual(oneGiBNotch, 499 * oneGiB)

      // Issue #196 geometry with spacious free space: selects 2 GiB notch first.
      let p196: UInt64 = 994_662_584_320
      let c196: UInt64 = 842_663_104_512
      let notch196 = RemovalLayout.trappedSpaceNotchBytes(
        partitionSize: p196, containerCeiling: c196, containerFreeBytes: 250 * oneGiB)
      let expected2GiB = ((p196 - twoGiB) / oneMiB) * oneMiB
      XCTAssertEqual(notch196, expected2GiB)
      XCTAssertGreaterThan(notch196!, c196)
      XCTAssertGreaterThanOrEqual(p196 - notch196!, oneGiB)
      XCTAssertEqual(notch196! % oneMiB, 0)

      // Post-partial-Step-1 retry: C committed at P - 2 GiB aligned -> falls back to 1 GiB
      // notch (still strictly grow-only).
      let retryNotch = RemovalLayout.trappedSpaceNotchBytes(
        partitionSize: p196, containerCeiling: expected2GiB, containerFreeBytes: 250 * oneGiB)
      let expected1GiB = ((p196 - oneGiB) / oneMiB) * oneMiB
      XCTAssertEqual(retryNotch, expected1GiB)
      XCTAssertGreaterThan(retryNotch!, expected2GiB)
      XCTAssertGreaterThanOrEqual(p196 - retryNotch!, oneGiB)
      XCTAssertEqual(retryNotch! % oneMiB, 0)

      // Tight CapacityFree (macOS 27.2.1 -69605 boundary): steps down below 1 GiB
      // while maintaining free-space headroom >= max(delta/4, 32 MiB).
      let labP: UInt64 = 10_790_264_832
      let labC: UInt64 = 8_000_000_000
      XCTAssertEqual(
        RemovalLayout.trappedSpaceNotchBytes(
          partitionSize: labP, containerCeiling: labC, containerFreeBytes: 672_407_552),
        ((labP - (512 * oneMiB)) / oneMiB) * oneMiB
      )
      XCTAssertEqual(
        RemovalLayout.trappedSpaceNotchBytes(
          partitionSize: labP, containerCeiling: labC, containerFreeBytes: 424_943_616),
        ((labP - (256 * oneMiB)) / oneMiB) * oneMiB
      )
      XCTAssertEqual(
        RemovalLayout.trappedSpaceNotchBytes(
          partitionSize: labP, containerCeiling: labC, containerFreeBytes: 73_670_656),
        ((labP - (32 * oneMiB)) / oneMiB) * oneMiB
      )
      // Ultra-low free space (< 65 MiB) refuses cleanly instead of hitting -69605.
      XCTAssertNil(
        RemovalLayout.trappedSpaceNotchBytes(
          partitionSize: labP, containerCeiling: labC, containerFreeBytes: 40 * oneMiB)
      )
      let lowFreeMessage = RemovalText.trappedSpaceTooSmall(
        trapped: labP - labC, partition: labP, ceiling: labC, containerFree: 40 * oneMiB)
      XCTAssertTrue(lowFreeMessage.contains("Free at least 200 MB"))

      // Misaligned P rounds down to 1 MiB while preserving C < notch and P - notch >= 1 GiB.
      let misalignedP: UInt64 = 500_000_004_096
      let misalignedC: UInt64 = 498_000_000_000
      let misalignedNotch = RemovalLayout.trappedSpaceNotchBytes(
        partitionSize: misalignedP, containerCeiling: misalignedC)
      XCTAssertNotNil(misalignedNotch)
      XCTAssertEqual(misalignedNotch! % oneMiB, 0)
      XCTAssertGreaterThan(misalignedNotch!, misalignedC)
      XCTAssertGreaterThanOrEqual(misalignedP - misalignedNotch!, oneGiB)
    }

    func testExistingInstallationAndTrailingFreeSpacePrecedenceAndCeilingSafety() throws {
      // Invalid APFS ceiling (C == 0 or C > P) is rejected BEFORE any branch.
      for badCeiling in [UInt64(0), 994_662_584_321] {
        var badInstall = F.converged()
        badInstall.macOSContainerCeiling = badCeiling
        XCTAssertThrowsError(
          try OmarchyRemovalPlan(disks: FakeRemovalDisk(badInstall, install: F.convergedInstall))
        )
        var badTrapped = F.trappedSpace()
        badTrapped.macOSContainerCeiling = badCeiling
        XCTAssertThrowsError(
          try OmarchyRemovalPlan(disks: FakeRemovalDisk(badTrapped, install: nil))
        )
      }

      // Trapped ceiling + existing installation -> .installation wins AND STILL
      // enforces the trapped-space reboot gate before deleting/growing.
      var withInstall = F.converged()
      withInstall.macOSContainerCeiling = 600_000_000_000
      let sameBootInstallDisk = FakeRemovalDisk(withInstall, install: F.convergedInstall)
      sameBootInstallDisk.safetyProbe = StubRemovalHostSafetyProbe(
        rebootFailure: RemovalFailure(
          message: RemovalText.restartRequiredBeforeTrappedSpaceRecovery)
      )
      XCTAssertThrowsError(try OmarchyRemovalPlan(disks: sameBootInstallDisk))
      let installPlan = try OmarchyRemovalPlan(
        disks: FakeRemovalDisk(withInstall, install: F.convergedInstall))
      XCTAssertEqual(installPlan.kind, .installation)
      XCTAssertTrue(installPlan.requiresTrappedSpaceRebootGate)
      XCTAssertFalse(installPlan.isTrappedSpaceRecovery)
      // Reclaim bytes and ticket starting capacity account for the trapped ceiling.
      XCTAssertEqual(installPlan.reclaimBytes, installPlan.targetMacOSBytes - 600_000_000_000)
      let installTicket = installPlan.ticket(id: UUID())
      XCTAssertEqual(installTicket.reclaimBytes, installPlan.targetMacOSBytes - 600_000_000_000)
      XCTAssertEqual(installTicket.kept[0].bytes, 600_000_000_000)
      XCTAssertTrue(
        installTicket.notes.contains {
          $0.contains("Only continue if you have restarted your Mac")
        },
        "Mixed installation + trapped-space tickets MUST include the restart warning note"
      )

      // Intervening APFS ceiling drift between review (C == P) and execution
      // (C < P with unchanged GPT geometry) MUST invalidate the ticket before
      // any growContainer call!
      let driftFreeDisk = FakeRemovalDisk(F.freeSpaceOnly(), install: nil)
      let driftPlan = try OmarchyRemovalPlan(disks: driftFreeDisk)
      XCTAssertFalse(driftPlan.requiresTrappedSpaceRebootGate)
      driftFreeDisk.state.macOSContainerCeiling =
        (driftFreeDisk.state.macOSContainerCeiling ?? 0) - 10_000_000_000
      XCTAssertThrowsError(
        try OmarchyRemovalExecutor(disks: driftFreeDisk).execute(driftPlan) { _ in }
      )
      XCTAssertEqual(driftFreeDisk.operations, [])

      // Trapped ceiling + trailing >= 1 GiB GPT free space -> uses single-step
      // grow(0) (.freeSpace) while STILL enforcing trapped-space reboot gate &
      // helper retention (isTrappedSpaceRecovery == true) and accurately
      // reporting both trapped + adjacent gap bytes in one resize step!
      let withTrailingFree = F.trappedSpace(
        partitionSize: 800_000_000_000,
        containerCeiling: 700_000_000_000,
        trailingFree: 10_000_000_000
      )
      let sameBootDisk = FakeRemovalDisk(withTrailingFree, install: nil)
      sameBootDisk.safetyProbe = StubRemovalHostSafetyProbe(
        rebootFailure: RemovalFailure(
          message: RemovalText.restartRequiredBeforeTrappedSpaceRecovery)
      )
      XCTAssertThrowsError(try OmarchyRemovalPlan(disks: sameBootDisk))

      let freeDisk = FakeRemovalDisk(withTrailingFree, install: nil)
      let freePlan = try OmarchyRemovalPlan(disks: freeDisk)
      XCTAssertEqual(freePlan.kind, .freeSpace)
      XCTAssertTrue(freePlan.isTrappedSpaceRecovery)
      XCTAssertEqual(freePlan.reclaimBytes, 110_000_000_000)
      XCTAssertTrue(freePlan.summary.contains("one resize step"))
      XCTAssertFalse(freePlan.summary.contains("two steps"))
      let mixedTicket = freePlan.ticket(id: UUID())
      XCTAssertTrue(mixedTicket.notes.contains { $0.contains("one resize step") })
      try OmarchyRemovalExecutor(disks: freeDisk).execute(freePlan) { _ in }
      XCTAssertEqual(freeDisk.state.macOSContainerCeiling, 810_000_000_000)

      // Trapped ceiling + small (< 1 GiB) trailing GPT gap (e.g. 64 MiB):
      // Step 2 grows across the 64 MiB gap to recovery.offset - macOS.offset
      // cleanly without false validation failure.
      let smallGap = F.trappedSpace(
        partitionSize: 800_000_000_000,
        containerCeiling: 700_000_000_000,
        trailingFree: 64 * 1_048_576
      )
      let smallGapDisk = FakeRemovalDisk(smallGap, install: nil)
      let smallGapPlan = try OmarchyRemovalPlan(disks: smallGapDisk)
      XCTAssertTrue(smallGapPlan.isTrappedSpaceRecovery)
      XCTAssertEqual(smallGapPlan.targetMacOSBytes, 800_000_000_000 + 64 * 1_048_576)
      try OmarchyRemovalExecutor(disks: smallGapDisk).execute(smallGapPlan) { _ in }
      XCTAssertEqual(
        smallGapDisk.state.macOSContainerCeiling,
        800_000_000_000 + 64 * 1_048_576
      )
      // Free-space-only grow pre-command refusal marks nothingDeleted = true
      // without issuing any follow-up snapshot() while an active resize is live.
      let freeRefusedDisk = FakeRemovalDisk(F.freeSpaceOnly(), install: nil)
      let freeRefusedPlan = try OmarchyRemovalPlan(disks: freeRefusedDisk)
      freeRefusedDisk.preCommandRefusalOnGrow = RemovalFailure(
        message: RemovalText.activeResizeRunning,
        refusedBeforeCommand: true
      )
      freeRefusedDisk.preCommandRefusalFlipsActiveResize = true
      freeRefusedDisk.snapshotCalls = 0
      XCTAssertThrowsError(
        try OmarchyRemovalExecutor(disks: freeRefusedDisk).execute(freeRefusedPlan) { _ in }
      ) { error in
        let failure = error as? RemovalFailure
        XCTAssertEqual(failure?.nothingDeleted, true)
        XCTAssertEqual(failure?.refusedBeforeCommand, true)
      }
      // Exactly 2 snapshots in execute() + removeAndReturnSpace(), zero after refusal.
      XCTAssertEqual(freeRefusedDisk.snapshotCalls, 2)
    }

    func testTrappedSpaceTicketPreservesWireFormatAndExactReclaimBytes() throws {
      let disk = FakeRemovalDisk(F.trappedSpace(), install: nil)
      let plan = try OmarchyRemovalPlan(disks: disk)
      XCTAssertTrue(plan.isTrappedSpaceRecovery)
      XCTAssertEqual(plan.reclaimBytes, 151_999_479_808)

      let ticket = plan.ticket(id: UUID())
      let encoded = try JSONEncoder().encode(ticket)
      let decoded = try JSONDecoder().decode(OmarchyRemovalTicket.self, from: encoded)
      XCTAssertEqual(decoded.kind, .freeSpace)
      XCTAssertEqual(decoded.reclaimBytes, 151_999_479_808)
      XCTAssertEqual(decoded.macOSBytesAfter, 994_662_584_320)
      XCTAssertEqual(decoded.confirmation, OmarchyRemovalTicket.freeSpaceConfirmation)
    }

    func testTrappedSpaceHappyPathExecutesTwoStepsRetiresJournalsAndRetainsHelper() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let journals = root.appendingPathComponent("execution-journals", isDirectory: true)
      try FileManager.default.createDirectory(at: journals, withIntermediateDirectories: true)
      try Data("{\"sequence\":1}\n".utf8).write(
        to: journals.appendingPathComponent(String(repeating: "a", count: 64) + ".jsonl")
      )

      let disk = FakeRemovalDisk(F.trappedSpace(), install: nil)
      let uninstaller = RecordingSelfUninstaller(uninstallsAfterRemoval: true)
      let server = ClosedEngineHelperServer(
        workingDirectory: root,
        executor: UnusedRemovalHandoffExecutor(),
        credentialValidator: RemovalCredentials(reject: false),
        removalDisks: disk,
        removalAdminValidator: { _ in },
        selfUninstaller: uninstaller
      )

      let review = try await server.removal(ticketID: nil, confirmation: "", authorization: nil)
      let ticket = try XCTUnwrap(review.ticket)
      XCTAssertEqual(ticket.kind, .freeSpace)
      XCTAssertEqual(ticket.reclaimBytes, 151_999_479_808)

      let reply = try await server.removal(
        ticketID: ticket.id,
        confirmation: ticket.confirmation,
        authorization: try authorization()
      )
      XCTAssertTrue(reply.completed)
      XCTAssertFalse(reply.requiresReview)

      let expectedNotch = ((994_662_584_320 - (2 << 30)) / (1 << 20)) * (1 << 20)
      XCTAssertEqual(disk.operations, ["resize:\(F.mac):\(expectedNotch)", "grow:\(F.mac)"])
      XCTAssertEqual(disk.state.partitions.first { $0.uuid == F.mac }?.size, 994_662_584_320)
      XCTAssertEqual(disk.state.macOSContainerCeiling, 994_662_584_320)
      XCTAssertEqual(
        uninstaller.calls, 0,
        "Helper must remain installed after trapped-space repair so user can immediately retry install"
      )
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: journals.path),
        "Completed trapped-space recovery must retire execution-journals/"
      )
    }

    func testInterruptedTightNotchResumesThroughHelperReconciliationAndRejectsManualSmallGaps()
      async throws
    {
      let oneMiB: UInt64 = 1 << 20
      let bootTime = Date(timeIntervalSince1970: 1_760_000_000)
      let currentBoot = UUID().uuidString
      let priorBoot = UUID().uuidString
      let pOrig: UInt64 = 10_790_264_832
      let cOrig: UInt64 = 8_000_000_000
      let tightFree: UInt64 = 424_943_616

      // Counterexample A: a refused review writes trapped-space-observation.json
      // (no resize executed). If a later manual repair leaves a 100 MiB gap ending
      // at original P, Remove Omarchy MUST reject it and clear the stale observation.
      do {
        let rootA = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootA) }
        let probeA = SystemRemovalHostSafetyProbe(
          workingDirectory: rootA,
          activeResizeDetector: ActiveAPFSResizeDetector(runPS: {
            "1 Thu Dec 10 00:00:00 2026 /sbin/launchd\n"
          }),
          readBootSessionUUID: { currentBoot },
          readBootTime: { bootTime },
          readNow: { bootTime.addingTimeInterval(600) }
        )
        let trappedDisk = FakeRemovalDisk(
          F.trappedSpace(partitionSize: pOrig, containerCeiling: cOrig, containerFree: tightFree),
          install: nil
        )
        trappedDisk.safetyProbe = probeA
        let serverA1 = ClosedEngineHelperServer(
          workingDirectory: rootA,
          executor: UnusedRemovalHandoffExecutor(),
          credentialValidator: RemovalCredentials(reject: false),
          removalDisks: trappedDisk,
          removalAdminValidator: { _ in }
        )
        do {
          _ = try await serverA1.removal(ticketID: nil, confirmation: "", authorization: nil)
          XCTFail("Expected same-boot trapped review to refuse and record observation")
        } catch {
          XCTAssertTrue(error.localizedDescription.contains("Restart your Mac"))
        }
        let obsURL = rootA.appendingPathComponent(
          InstallBootSessionMarker.trappedObservationFileName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: obsURL.path))

        // Age observation to look like a prior boot, then present a manual 100 MiB gap.
        let manualGap = 100 * oneMiB
        let manualDisk = FakeRemovalDisk(
          F.snapshot(macOSSize: pOrig - manualGap, [.free(manualGap)]),
          install: nil
        )
        let nextBootProbeA = SystemRemovalHostSafetyProbe(
          workingDirectory: rootA,
          activeResizeDetector: ActiveAPFSResizeDetector(runPS: {
            "1 Thu Dec 10 00:00:00 2026 /sbin/launchd\n"
          }),
          readBootSessionUUID: { UUID().uuidString },
          readBootTime: { bootTime.addingTimeInterval(1_200) },
          readNow: { bootTime.addingTimeInterval(1_800) }
        )
        manualDisk.safetyProbe = nextBootProbeA
        let serverA2 = ClosedEngineHelperServer(
          workingDirectory: rootA,
          executor: UnusedRemovalHandoffExecutor(),
          credentialValidator: RemovalCredentials(reject: false),
          removalDisks: manualDisk,
          removalAdminValidator: { _ in }
        )
        do {
          _ = try await serverA2.removal(ticketID: nil, confirmation: "", authorization: nil)
          XCTFail("Expected unrelated manual 100 MiB gap to be rejected")
        } catch {
          XCTAssertTrue(error.localizedDescription.contains("too little to return"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: obsURL.path))
      }

      // Counterexample B: trapped container with 64 MiB pre-existing trailing free
      // space before Recovery executes a 256 MiB tight notch (leaving ~320 MiB gap,
      // target == P + 64 MiB) and fails on Step 2. Unreconciled journal blocks;
      // after reconciling the incomplete removal-<id>.json record, a fresh helper
      // review + confirmation completes Step 2 to P + 64 MiB and clears the checkpoint.
      do {
        let rootB = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootB) }
        let journals = rootB.appendingPathComponent("execution-journals", isDirectory: true)
        try FileManager.default.createDirectory(at: journals, withIntermediateDirectories: true)
        let journalFile = journals.appendingPathComponent(
          String(repeating: "b", count: 64) + ".jsonl")
        try Data("{\"sequence\":1}\n".utf8).write(to: journalFile)
        try FileManager.default.setAttributes(
          [.modificationDate: bootTime.addingTimeInterval(-300)],
          ofItemAtPath: journalFile.path
        )
        let preExistingFree = 64 * oneMiB
        let expectedFinalTarget = pOrig + preExistingFree
        let initialState = F.trappedSpace(
          partitionSize: pOrig,
          containerCeiling: cOrig,
          containerFree: tightFree,
          trailingFree: preExistingFree
        )
        let probeB = SystemRemovalHostSafetyProbe(
          workingDirectory: rootB,
          activeResizeDetector: ActiveAPFSResizeDetector(runPS: {
            "1 Thu Dec 10 00:00:00 2026 /sbin/launchd\n"
          }),
          readBootSessionUUID: { currentBoot },
          readBootTime: { bootTime },
          readNow: { bootTime.addingTimeInterval(600) }
        )
        let priorObs = TrappedSpaceObservation(
          bootSessionUUID: priorBoot,
          storeUUID: initialState.macOSStoreUUID,
          containerUUID: initialState.macOSContainerUUID,
          partitionOffset: initialState.partitions[1].offset,
          partitionBytes: pOrig,
          containerCeilingBytes: cOrig,
          observedAtUnixSeconds: bootTime.timeIntervalSince1970 - 300
        )
        try InstallBootSessionMarker.writeTrappedObservation(priorObs, in: rootB)
        let obsURL = rootB.appendingPathComponent(
          InstallBootSessionMarker.trappedObservationFileName)
        let checkpointURL = rootB.appendingPathComponent(
          InstallBootSessionMarker.interruptedTightNotchFileName)
        try FileManager.default.setAttributes(
          [.modificationDate: bootTime.addingTimeInterval(-300)],
          ofItemAtPath: obsURL.path
        )

        let disk1 = FakeRemovalDisk(initialState, install: nil, failAt: 2)
        disk1.safetyProbe = probeB
        let server1 = ClosedEngineHelperServer(
          workingDirectory: rootB,
          executor: UnusedRemovalHandoffExecutor(),
          credentialValidator: RemovalCredentials(reject: false),
          removalDisks: disk1,
          removalAdminValidator: { _ in }
        )
        let review1 = try await server1.removal(
          ticketID: nil, confirmation: "", authorization: nil)
        let ticket1 = try XCTUnwrap(review1.ticket)
        XCTAssertEqual(ticket1.macOSBytesAfter, expectedFinalTarget)

        let failedStep2 = try await server1.removal(
          ticketID: ticket1.id,
          confirmation: ticket1.confirmation,
          authorization: try authorization()
        )
        XCTAssertFalse(failedStep2.completed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: obsURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkpointURL.path))

        // Unreconciled incomplete removal-<id>.json blocks fresh review.
        let disk2 = FakeRemovalDisk(disk1.state, install: nil)
        disk2.safetyProbe = probeB
        let uninstaller2 = RecordingSelfUninstaller(uninstallsAfterRemoval: true)
        let server2 = ClosedEngineHelperServer(
          workingDirectory: rootB,
          executor: UnusedRemovalHandoffExecutor(),
          credentialValidator: RemovalCredentials(reject: false),
          removalDisks: disk2,
          removalAdminValidator: { _ in },
          selfUninstaller: uninstaller2
        )
        do {
          _ = try await server2.removal(ticketID: nil, confirmation: "", authorization: nil)
          XCTFail("Expected unreconciled incomplete removal record to block fresh review")
        } catch {
          XCTAssertTrue(error.localizedDescription.contains("didn’t finish"))
        }

        // Reconcile the incomplete removal-<id>.json record.
        for entry in try FileManager.default.contentsOfDirectory(
          at: rootB, includingPropertiesForKeys: nil)
        where entry.lastPathComponent.hasPrefix("removal-") && entry.pathExtension == "json" {
          try FileManager.default.removeItem(at: entry)
        }

        // Unreadable checkpoint (e.g. transient permission/I/O error) MUST refuse
        // review WITHOUT unlinking the checkpoint file.
        try FileManager.default.setAttributes(
          [.posixPermissions: 0o000], ofItemAtPath: checkpointURL.path)
        do {
          _ = try await server2.removal(ticketID: nil, confirmation: "", authorization: nil)
          XCTFail("Expected unreadable checkpoint to refuse review")
        } catch {
          XCTAssertTrue(error.localizedDescription.contains("couldn’t verify"))
        }
        XCTAssertTrue(
          FileManager.default.fileExists(atPath: checkpointURL.path),
          "Unreadable checkpoint must be preserved rather than deleted"
        )
        try FileManager.default.setAttributes(
          [.posixPermissions: 0o600], ofItemAtPath: checkpointURL.path)

        // Outstanding resume ticket MUST be revoked if checkpoint is cleared (e.g.
        // by an intervening install submission) before confirmation.
        let revokeReview = try await server2.removal(
          ticketID: nil, confirmation: "", authorization: nil)
        let ticketToRevoke = try XCTUnwrap(revokeReview.ticket)
        let savedCheckpointBytes = try Data(contentsOf: checkpointURL)
        try InstallBootSessionMarker.clearInterruptedTightNotch(in: rootB)
        let revokedReply = try await server2.removal(
          ticketID: ticketToRevoke.id,
          confirmation: ticketToRevoke.confirmation,
          authorization: try authorization()
        )
        XCTAssertFalse(revokedReply.completed)
        XCTAssertTrue(revokedReply.message.contains("checkpoint changed or was cleared"))
        XCTAssertTrue(disk2.operations.isEmpty)

        // Restore checkpoint and complete Step 2: must grow to exact P + 64 MiB,
        // clear checkpoint, retire journals, AND retain self-installed helper.
        try savedCheckpointBytes.write(to: checkpointURL)
        let review2 = try await server2.removal(
          ticketID: nil, confirmation: "", authorization: nil)
        let ticket2 = try XCTUnwrap(review2.ticket)
        XCTAssertEqual(ticket2.kind, .freeSpace)
        XCTAssertEqual(ticket2.macOSBytesAfter, expectedFinalTarget)
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkpointURL.path))

        let resumed = try await server2.removal(
          ticketID: ticket2.id,
          confirmation: ticket2.confirmation,
          authorization: try authorization()
        )
        XCTAssertTrue(resumed.completed)
        XCTAssertEqual(
          disk2.state.partitions.first { $0.uuid == F.mac }?.size, expectedFinalTarget)
        XCTAssertEqual(disk2.state.macOSContainerCeiling, expectedFinalTarget)
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkpointURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: journals.path))
        XCTAssertEqual(
          uninstaller2.calls, 0,
          "Resumed tight-notch recovery must retain a self-installed helper"
        )
      }

      // Counterexample C: Step 1 completes with +4 KiB APFS alignment rounding,
      // and the post-Step-1 snapshot fails BEFORE the post-Step-1 checkpoint
      // refresh runs. Because the durable tight-notch checkpoint was persisted
      // before Step 1, reconciling removal-<id>.json still allows a fresh review
      // + confirmation to complete Step 2 and clear both checkpoint & observation.
      do {
        let rootC = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootC) }
        let preExistingFree = 64 * oneMiB
        let expectedFinalTarget = pOrig + preExistingFree
        let initialState = F.trappedSpace(
          partitionSize: pOrig,
          containerCeiling: cOrig,
          containerFree: tightFree,
          trailingFree: preExistingFree
        )
        let probeC = SystemRemovalHostSafetyProbe(
          workingDirectory: rootC,
          activeResizeDetector: ActiveAPFSResizeDetector(runPS: {
            "1 Thu Dec 10 00:00:00 2026 /sbin/launchd\n"
          }),
          readBootSessionUUID: { currentBoot },
          readBootTime: { bootTime },
          readNow: { bootTime.addingTimeInterval(600) }
        )
        let priorObs = TrappedSpaceObservation(
          bootSessionUUID: priorBoot,
          storeUUID: initialState.macOSStoreUUID,
          containerUUID: initialState.macOSContainerUUID,
          partitionOffset: initialState.partitions[1].offset,
          partitionBytes: pOrig,
          containerCeilingBytes: cOrig,
          observedAtUnixSeconds: bootTime.timeIntervalSince1970 - 300
        )
        try InstallBootSessionMarker.writeTrappedObservation(priorObs, in: rootC)
        let obsURL = rootC.appendingPathComponent(
          InstallBootSessionMarker.trappedObservationFileName)
        let checkpointURL = rootC.appendingPathComponent(
          InstallBootSessionMarker.interruptedTightNotchFileName)
        try FileManager.default.setAttributes(
          [.modificationDate: bootTime.addingTimeInterval(-300)],
          ofItemAtPath: obsURL.path
        )

        let expectedNotch = try XCTUnwrap(
          RemovalLayout.trappedSpaceNotchBytes(
            partitionSize: pOrig, containerCeiling: cOrig, containerFreeBytes: tightFree)
        )
        let diskC1 = FakeRemovalDisk(initialState, install: nil)
        diskC1.safetyProbe = probeC
        diskC1.overrideStep1Size = expectedNotch + 4_096
        // Snapshot 1 = review, Snapshot 2 = confirm start, Snapshot 3 = post-Step-1.
        diskC1.failSnapshotAt = 3
        let serverC1 = ClosedEngineHelperServer(
          workingDirectory: rootC,
          executor: UnusedRemovalHandoffExecutor(),
          credentialValidator: RemovalCredentials(reject: false),
          removalDisks: diskC1,
          removalAdminValidator: { _ in }
        )
        let reviewC1 = try await serverC1.removal(
          ticketID: nil, confirmation: "", authorization: nil)
        let ticketC1 = try XCTUnwrap(reviewC1.ticket)
        let failedAfterStep1 = try await serverC1.removal(
          ticketID: ticketC1.id,
          confirmation: ticketC1.confirmation,
          authorization: try authorization()
        )
        XCTAssertFalse(failedAfterStep1.completed)
        XCTAssertEqual(
          diskC1.state.partitions.first { $0.uuid == F.mac }?.size,
          expectedNotch + 4_096
        )
        XCTAssertTrue(
          FileManager.default.fileExists(atPath: checkpointURL.path),
          "Durable tight-notch checkpoint must already exist before Step 1 runs"
        )

        for entry in try FileManager.default.contentsOfDirectory(
          at: rootC, includingPropertiesForKeys: nil)
        where entry.lastPathComponent.hasPrefix("removal-") && entry.pathExtension == "json" {
          try FileManager.default.removeItem(at: entry)
        }

        let diskC2 = FakeRemovalDisk(diskC1.state, install: nil)
        diskC2.safetyProbe = probeC
        let serverC2 = ClosedEngineHelperServer(
          workingDirectory: rootC,
          executor: UnusedRemovalHandoffExecutor(),
          credentialValidator: RemovalCredentials(reject: false),
          removalDisks: diskC2,
          removalAdminValidator: { _ in }
        )
        let reviewC2 = try await serverC2.removal(
          ticketID: nil, confirmation: "", authorization: nil)
        let ticketC2 = try XCTUnwrap(reviewC2.ticket)
        XCTAssertEqual(ticketC2.kind, .freeSpace)
        XCTAssertEqual(ticketC2.macOSBytesAfter, expectedFinalTarget)
        XCTAssertFalse(FileManager.default.fileExists(atPath: obsURL.path))

        let resumedC = try await serverC2.removal(
          ticketID: ticketC2.id,
          confirmation: ticketC2.confirmation,
          authorization: try authorization()
        )
        XCTAssertTrue(resumedC.completed)
        XCTAssertEqual(
          diskC2.state.partitions.first { $0.uuid == F.mac }?.size, expectedFinalTarget)
        XCTAssertEqual(diskC2.state.macOSContainerCeiling, expectedFinalTarget)
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkpointURL.path))
      }

      // Counterexample D: Step 1 fails BEFORE modifying the disk -> pre-Step-1
      // tight-notch checkpoint is cleaned up alongside removal-<id>.json.
      do {
        let rootD = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootD) }
        let initialState = F.trappedSpace(
          partitionSize: pOrig,
          containerCeiling: cOrig,
          containerFree: tightFree
        )
        let probeD = SystemRemovalHostSafetyProbe(
          workingDirectory: rootD,
          activeResizeDetector: ActiveAPFSResizeDetector(runPS: {
            "1 Thu Dec 10 00:00:00 2026 /sbin/launchd\n"
          }),
          readBootSessionUUID: { currentBoot },
          readBootTime: { bootTime },
          readNow: { bootTime.addingTimeInterval(600) }
        )
        let priorObs = TrappedSpaceObservation(
          bootSessionUUID: priorBoot,
          storeUUID: initialState.macOSStoreUUID,
          containerUUID: initialState.macOSContainerUUID,
          partitionOffset: initialState.partitions[1].offset,
          partitionBytes: pOrig,
          containerCeilingBytes: cOrig,
          observedAtUnixSeconds: bootTime.timeIntervalSince1970 - 300
        )
        try InstallBootSessionMarker.writeTrappedObservation(priorObs, in: rootD)
        let obsURL = rootD.appendingPathComponent(
          InstallBootSessionMarker.trappedObservationFileName)
        let checkpointURL = rootD.appendingPathComponent(
          InstallBootSessionMarker.interruptedTightNotchFileName)
        try FileManager.default.setAttributes(
          [.modificationDate: bootTime.addingTimeInterval(-300)],
          ofItemAtPath: obsURL.path
        )

        let diskD = FakeRemovalDisk(initialState, install: nil, failAt: 1)
        diskD.safetyProbe = probeD
        let serverD = ClosedEngineHelperServer(
          workingDirectory: rootD,
          executor: UnusedRemovalHandoffExecutor(),
          credentialValidator: RemovalCredentials(reject: false),
          removalDisks: diskD,
          removalAdminValidator: { _ in }
        )
        let reviewD = try await serverD.removal(
          ticketID: nil, confirmation: "", authorization: nil)
        let ticketD = try XCTUnwrap(reviewD.ticket)
        let refusedStep1 = try await serverD.removal(
          ticketID: ticketD.id,
          confirmation: ticketD.confirmation,
          authorization: try authorization()
        )
        XCTAssertFalse(refusedStep1.completed)
        XCTAssertFalse(
          FileManager.default.fileExists(atPath: checkpointURL.path),
          "Pre-mutation Step 1 failure must clear the pre-Step-1 tight-notch checkpoint"
        )
      }

      // Counterexample E (P1a): A provisional pre-Step-1 checkpoint MUST reject a
      // live disk whose post-resize partition/ceiling shrank below originalCeiling
      // (even when within 1 MiB of the planned notch).
      do {
        let rootE = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootE) }
        let notchN: UInt64 = pOrig - 256 * oneMiB
        let origCeiling: UInt64 = notchN - 4_096
        let belowCeilingActual: UInt64 = notchN - 8_192
        let snapshotE = F.snapshot(
          macOSSize: belowCeilingActual,
          [.free(pOrig - belowCeilingActual)]
        )
        let provisional = InterruptedTightNotchCheckpoint(
          storeUUID: snapshotE.macOSStoreUUID,
          containerUUID: snapshotE.macOSContainerUUID,
          partitionOffset: snapshotE.partitions[1].offset,
          postNotchPartitionBytes: notchN,
          targetMacOSBytes: pOrig,
          validated: false,
          originalPartitionBytes: pOrig,
          originalCeilingBytes: origCeiling
        )
        try InstallBootSessionMarker.writeInterruptedTightNotch(provisional, in: rootE)
        let probeE = SystemRemovalHostSafetyProbe(workingDirectory: rootE)
        XCTAssertEqual(
          probeE.interruptedTightNotchState(
            macOS: snapshotE.partitions[1],
            target: pOrig,
            in: snapshotE
          ),
          .mismatch,
          "Provisional checkpoint must reject below-original-ceiling Step 1 results"
        )
      }

      // Counterexample F (P1b): Once Step 1 validates and records validated=true,
      // even 4 KiB of subsequent drift MUST be rejected (exact size required).
      do {
        let rootF = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootF) }
        let validatedSize: UInt64 = pOrig - 256 * oneMiB
        let driftedSize: UInt64 = validatedSize + 4_096
        let snapshotF = F.snapshot(
          macOSSize: driftedSize,
          [.free(pOrig - driftedSize)]
        )
        let validated = InterruptedTightNotchCheckpoint(
          storeUUID: snapshotF.macOSStoreUUID,
          containerUUID: snapshotF.macOSContainerUUID,
          partitionOffset: snapshotF.partitions[1].offset,
          postNotchPartitionBytes: validatedSize,
          targetMacOSBytes: pOrig,
          validated: true
        )
        try InstallBootSessionMarker.writeInterruptedTightNotch(validated, in: rootF)
        let probeF = SystemRemovalHostSafetyProbe(workingDirectory: rootF)
        XCTAssertEqual(
          probeF.interruptedTightNotchState(
            macOS: snapshotF.partitions[1],
            target: pOrig,
            in: snapshotF
          ),
          .mismatch,
          "Validated checkpoint must require exact measured partition size"
        )
      }

      // Counterexample G (P2): If clearing the provisional checkpoint fails on a
      // pre-mutation Step 1 failure, removal-<id>.json MUST be retained so the
      // provisional checkpoint can never survive without an unfinished journal.
      do {
        let rootG = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootG) }
        let initialState = F.trappedSpace(
          partitionSize: pOrig,
          containerCeiling: cOrig,
          containerFree: tightFree
        )
        let probeG = SystemRemovalHostSafetyProbe(
          workingDirectory: rootG,
          activeResizeDetector: ActiveAPFSResizeDetector(runPS: {
            "1 Thu Dec 10 00:00:00 2026 /sbin/launchd\n"
          }),
          readBootSessionUUID: { currentBoot },
          readBootTime: { bootTime },
          readNow: { bootTime.addingTimeInterval(600) }
        )
        let priorObs = TrappedSpaceObservation(
          bootSessionUUID: priorBoot,
          storeUUID: initialState.macOSStoreUUID,
          containerUUID: initialState.macOSContainerUUID,
          partitionOffset: initialState.partitions[1].offset,
          partitionBytes: pOrig,
          containerCeilingBytes: cOrig,
          observedAtUnixSeconds: bootTime.timeIntervalSince1970 - 300
        )
        try InstallBootSessionMarker.writeTrappedObservation(priorObs, in: rootG)
        let obsURL = rootG.appendingPathComponent(
          InstallBootSessionMarker.trappedObservationFileName)
        let checkpointURL = rootG.appendingPathComponent(
          InstallBootSessionMarker.interruptedTightNotchFileName)
        try FileManager.default.setAttributes(
          [.modificationDate: bootTime.addingTimeInterval(-300)],
          ofItemAtPath: obsURL.path
        )

        let diskG = FakeRemovalDisk(initialState, install: nil, failAt: 1)
        diskG.safetyProbe = probeG
        diskG.clearTightNotchFailure = RemovalFailure(message: "injected unlink sync failure")
        let serverG = ClosedEngineHelperServer(
          workingDirectory: rootG,
          executor: UnusedRemovalHandoffExecutor(),
          credentialValidator: RemovalCredentials(reject: false),
          removalDisks: diskG,
          removalAdminValidator: { _ in }
        )
        let reviewG = try await serverG.removal(
          ticketID: nil, confirmation: "", authorization: nil)
        let ticketG = try XCTUnwrap(reviewG.ticket)
        let refusedG = try await serverG.removal(
          ticketID: ticketG.id,
          confirmation: ticketG.confirmation,
          authorization: try authorization()
        )
        XCTAssertFalse(refusedG.completed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkpointURL.path))
        let removalJournals = try FileManager.default.contentsOfDirectory(
          at: rootG, includingPropertiesForKeys: nil
        ).filter {
          $0.lastPathComponent.hasPrefix("removal-") && $0.pathExtension == "json"
        }
        XCTAssertFalse(
          removalJournals.isEmpty,
          "When provisional checkpoint cleanup fails, removal-<id>.json must be retained"
        )
      }

      // Counterexample H: A planned 1 GiB notch (no pre-existing gap) whose
      // Step 1 rounds +4 KiB above notch leaves (1 GiB - 4 KiB). Live Step 1
      // validation rejects it AND no provisional checkpoint was written, so
      // after reconciling removal-<id>.json a fresh review also rejects it.
      do {
        let rootH = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootH) }
        let pAligned: UInt64 = 10 << 30
        let cAligned: UInt64 = 8 << 30
        let oneGiBFree: UInt64 = 1_500 * oneMiB
        let initialState = F.trappedSpace(
          partitionSize: pAligned,
          containerCeiling: cAligned,
          containerFree: oneGiBFree
        )
        let plannedNotch = try XCTUnwrap(
          RemovalLayout.trappedSpaceNotchBytes(
            partitionSize: pAligned, containerCeiling: cAligned, containerFreeBytes: oneGiBFree)
        )
        XCTAssertEqual(pAligned - plannedNotch, RemovalLayout.minimumFreeSpace)
        let probeH = SystemRemovalHostSafetyProbe(
          workingDirectory: rootH,
          activeResizeDetector: ActiveAPFSResizeDetector(runPS: {
            "1 Thu Dec 10 00:00:00 2026 /sbin/launchd\n"
          }),
          readBootSessionUUID: { currentBoot },
          readBootTime: { bootTime },
          readNow: { bootTime.addingTimeInterval(600) }
        )
        let priorObs = TrappedSpaceObservation(
          bootSessionUUID: priorBoot,
          storeUUID: initialState.macOSStoreUUID,
          containerUUID: initialState.macOSContainerUUID,
          partitionOffset: initialState.partitions[1].offset,
          partitionBytes: pAligned,
          containerCeilingBytes: cAligned,
          observedAtUnixSeconds: bootTime.timeIntervalSince1970 - 300
        )
        try InstallBootSessionMarker.writeTrappedObservation(priorObs, in: rootH)
        let obsURL = rootH.appendingPathComponent(
          InstallBootSessionMarker.trappedObservationFileName)
        let checkpointURL = rootH.appendingPathComponent(
          InstallBootSessionMarker.interruptedTightNotchFileName)
        try FileManager.default.setAttributes(
          [.modificationDate: bootTime.addingTimeInterval(-300)],
          ofItemAtPath: obsURL.path
        )

        let diskH1 = FakeRemovalDisk(initialState, install: nil)
        diskH1.safetyProbe = probeH
        diskH1.overrideStep1Size = plannedNotch + 4_096
        let serverH1 = ClosedEngineHelperServer(
          workingDirectory: rootH,
          executor: UnusedRemovalHandoffExecutor(),
          credentialValidator: RemovalCredentials(reject: false),
          removalDisks: diskH1,
          removalAdminValidator: { _ in }
        )
        let reviewH1 = try await serverH1.removal(
          ticketID: nil, confirmation: "", authorization: nil)
        let ticketH1 = try XCTUnwrap(reviewH1.ticket)
        let failedH1 = try await serverH1.removal(
          ticketID: ticketH1.id,
          confirmation: ticketH1.confirmation,
          authorization: try authorization()
        )
        XCTAssertFalse(failedH1.completed)
        XCTAssertFalse(
          FileManager.default.fileExists(atPath: checkpointURL.path),
          "A >= 1 GiB planned notch must not write a provisional tight-notch checkpoint"
        )
        for entry in try FileManager.default.contentsOfDirectory(
          at: rootH, includingPropertiesForKeys: nil)
        where entry.lastPathComponent.hasPrefix("removal-") && entry.pathExtension == "json" {
          try FileManager.default.removeItem(at: entry)
        }
        let diskH2 = FakeRemovalDisk(diskH1.state, install: nil)
        diskH2.safetyProbe = probeH
        let serverH2 = ClosedEngineHelperServer(
          workingDirectory: rootH,
          executor: UnusedRemovalHandoffExecutor(),
          credentialValidator: RemovalCredentials(reject: false),
          removalDisks: diskH2,
          removalAdminValidator: { _ in }
        )
        do {
          _ = try await serverH2.removal(ticketID: nil, confirmation: "", authorization: nil)
          XCTFail("Expected fresh review to reject the Step-1-rejected (1 GiB - 4 KiB) gap")
        } catch {
          XCTAssertTrue(error.localizedDescription.contains("too little to return"))
        }
      }

      // Counterexample I: Legacy 5-field checkpoint JSON (written before
      // `validated` existed) decodes as validated=true, matches exact size, and
      // rejects even 4 KiB of drift.
      do {
        let rootI = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootI) }
        let validatedSize: UInt64 = pOrig - 256 * oneMiB
        let exactSnapshot = F.snapshot(
          macOSSize: validatedSize,
          [.free(pOrig - validatedSize)]
        )
        let driftedSnapshot = F.snapshot(
          macOSSize: validatedSize + 4_096,
          [.free(pOrig - validatedSize - 4_096)]
        )
        let legacyJSON = """
          {"containerUUID":"\(exactSnapshot.macOSContainerUUID)","partitionOffset":\(exactSnapshot.partitions[1].offset),"postNotchPartitionBytes":\(validatedSize),"storeUUID":"\(exactSnapshot.macOSStoreUUID)","targetMacOSBytes":\(pOrig)}
          """
        let checkpointURL = rootI.appendingPathComponent(
          InstallBootSessionMarker.interruptedTightNotchFileName)
        try Data(legacyJSON.utf8).write(to: checkpointURL)
        let probeI = SystemRemovalHostSafetyProbe(workingDirectory: rootI)
        guard
          case .matches(let decoded) = probeI.interruptedTightNotchState(
            macOS: exactSnapshot.partitions[1],
            target: pOrig,
            in: exactSnapshot
          )
        else {
          return XCTFail("Expected legacy 5-field checkpoint to decode and match exact size")
        }
        XCTAssertTrue(decoded.validated)
        XCTAssertEqual(
          probeI.interruptedTightNotchState(
            macOS: driftedSnapshot.partitions[1],
            target: pOrig,
            in: driftedSnapshot
          ),
          .mismatch,
          "Legacy 5-field checkpoint must enforce exact size matching"
        )
        let nullValidatedJSON = """
          {"containerUUID":"\(exactSnapshot.macOSContainerUUID)","partitionOffset":\(exactSnapshot.partitions[1].offset),"postNotchPartitionBytes":\(validatedSize),"storeUUID":"\(exactSnapshot.macOSStoreUUID)","targetMacOSBytes":\(pOrig),"validated":null}
          """
        try Data(nullValidatedJSON.utf8).write(to: checkpointURL)
        XCTAssertEqual(
          probeI.interruptedTightNotchState(
            macOS: exactSnapshot.partitions[1],
            target: pOrig,
            in: exactSnapshot
          ),
          .unreadable,
          "Explicit validated:null must be rejected as unreadable"
        )
      }
    }

    func testTrappedSpaceExecutorLogsExactDurablePhasesAndRejectsFaults() throws {
      // Direct executor phase order check and snapshot count check (no duplicate
      // back-to-back snapshot between execute() and reclaimTrappedSpace()).
      let happyDisk = FakeRemovalDisk(F.trappedSpace(), install: nil)
      let happyPlan = try OmarchyRemovalPlan(disks: happyDisk)
      happyDisk.snapshotCalls = 0
      var phases = [String]()
      try OmarchyRemovalExecutor(disks: happyDisk).execute(happyPlan) { phases.append($0) }
      XCTAssertEqual(
        phases,
        ["reclaiming-trapped-space-step1", "returning-space-to-macos", "complete"]
      )
      XCTAssertEqual(happyDisk.snapshotCalls, 3)

      // Tight free space (~405 MiB free inside trapped container): steps down to
      // 256 MiB notch, validates Step 1 (>= 16 MiB gap), and grows to full P.
      let tightDisk = FakeRemovalDisk(
        F.trappedSpace(
          partitionSize: 10_790_264_832,
          containerCeiling: 8_000_000_000,
          containerFree: 424_943_616
        ),
        install: nil
      )
      let tightPlan = try OmarchyRemovalPlan(disks: tightDisk)
      let expectedTightNotch = ((UInt64(10_790_264_832) - (256 << 20)) / (1 << 20)) * (1 << 20)
      XCTAssertEqual(tightPlan.trappedSpace?.notchBytes, expectedTightNotch)
      try OmarchyRemovalExecutor(disks: tightDisk).execute(tightPlan) { _ in }
      XCTAssertEqual(
        tightDisk.operations,
        ["resize:\(F.mac):\(expectedTightNotch)", "grow:\(F.mac)"]
      )
      XCTAssertEqual(tightDisk.state.partitions.first { $0.uuid == F.mac }?.size, 10_790_264_832)
      XCTAssertEqual(tightDisk.state.macOSContainerCeiling, 10_790_264_832)

      // T1.4-21: If execution is interrupted after Step 1 succeeds, the helper
      // retains the incomplete removal-<id>.json record for operator review by
      // design; once reconciled, the post-Step-1 disk layout is recognized by
      // OmarchyRemovalPlan as standard >= 1 GiB .freeSpace and completes cleanly.
      let crashBetweenDisk = FakeRemovalDisk(F.trappedSpace(), install: nil, failAt: 2)
      let firstPlan = try OmarchyRemovalPlan(disks: crashBetweenDisk)
      XCTAssertThrowsError(
        try OmarchyRemovalExecutor(disks: crashBetweenDisk).execute(firstPlan) { _ in }
      )
      let recoveryDisk = FakeRemovalDisk(crashBetweenDisk.state, install: nil)
      let secondPlan = try OmarchyRemovalPlan(disks: recoveryDisk)
      XCTAssertEqual(secondPlan.kind, .freeSpace)
      XCTAssertFalse(secondPlan.isTrappedSpaceRecovery)
      try OmarchyRemovalExecutor(disks: recoveryDisk).execute(secondPlan) { _ in }
      XCTAssertEqual(
        recoveryDisk.state.partitions.first { $0.uuid == F.mac }?.size, 994_662_584_320)
      XCTAssertEqual(recoveryDisk.state.macOSContainerCeiling, 994_662_584_320)

      // Step 1 postcondition rejects any result smaller than the original ceiling
      // C even if within 1 MiB of the requested notch target (grow-only guarantee).
      let pTight: UInt64 = 500 * (1 << 30)
      let notchTight: UInt64 = 499 * (1 << 30)
      let tightCeiling: UInt64 = notchTight - 4_096
      let shrinkBelowDisk = FakeRemovalDisk(
        F.trappedSpace(partitionSize: pTight, containerCeiling: tightCeiling),
        install: nil
      )
      shrinkBelowDisk.overrideStep1Size = notchTight - 8_192
      let shrinkBelowPlan = try OmarchyRemovalPlan(disks: shrinkBelowDisk)
      XCTAssertThrowsError(
        try OmarchyRemovalExecutor(disks: shrinkBelowDisk).execute(shrinkBelowPlan) { _ in }
      )
      XCTAssertEqual(
        shrinkBelowDisk.operations.count, 1,
        "Step 2 must never run when Step 1 shrunk below original CapacityCeiling"
      )

      // T1.4-22: No-op Step 1 fails closed before Step 2.
      let noopDisk = FakeRemovalDisk(F.trappedSpace(), install: nil)
      noopDisk.skipStep1Resize = true
      let noopPlan = try OmarchyRemovalPlan(disks: noopDisk)
      XCTAssertThrowsError(try OmarchyRemovalExecutor(disks: noopDisk).execute(noopPlan) { _ in })
      XCTAssertEqual(noopDisk.operations.count, 1, "Step 2 grow must never run after no-op Step 1")

      // T1.4-23: UUID or offset drift between Step 1 and Step 2 fails closed before Step 2.
      for driftUUID in [true, false] {
        let driftDisk = FakeRemovalDisk(F.trappedSpace(), install: nil)
        driftDisk.driftUUIDAfterStep1 = driftUUID
        driftDisk.driftOffsetAfterStep1 = !driftUUID
        let driftPlan = try OmarchyRemovalPlan(disks: driftDisk)
        XCTAssertThrowsError(
          try OmarchyRemovalExecutor(disks: driftDisk).execute(driftPlan) { _ in }
        )
        XCTAssertEqual(driftDisk.operations.count, 1)
      }

      // T1.4-24: Step 2 expands GPT to P but leaves CapacityCeiling < P -> fails closed,
      // never records "complete".
      let stuckCeilingDisk = FakeRemovalDisk(F.trappedSpace(), install: nil)
      stuckCeilingDisk.skipCeilingGrowth = true
      let stuckPlan = try OmarchyRemovalPlan(disks: stuckCeilingDisk)
      var stuckPhases = [String]()
      XCTAssertThrowsError(
        try OmarchyRemovalExecutor(disks: stuckCeilingDisk).execute(stuckPlan) {
          stuckPhases.append($0)
        }
      )
      XCTAssertFalse(stuckPhases.contains("complete"))
    }

    func testTrappedSpaceStep1FailureDeletesJournalWhenUnchangedAndKeepsWhenMutated() async throws {
      for mutatesBeforeFailing in [false, true] {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = FakeRemovalDisk(F.trappedSpace(), install: nil, failAt: 1)
        disk.step1MutatesBeforeFailing = mutatesBeforeFailing
        let server = ClosedEngineHelperServer(
          workingDirectory: root,
          executor: UnusedRemovalHandoffExecutor(),
          credentialValidator: RemovalCredentials(reject: false),
          removalDisks: disk,
          removalAdminValidator: { _ in }
        )
        let review = try await server.removal(ticketID: nil, confirmation: "", authorization: nil)
        let ticket = try XCTUnwrap(review.ticket)
        let reply = try await server.removal(
          ticketID: ticket.id,
          confirmation: ticket.confirmation,
          authorization: try authorization()
        )
        XCTAssertFalse(reply.completed)
        XCTAssertEqual(reply.requiresReview, mutatesBeforeFailing)
        let recordURL = root.appendingPathComponent("removal-\(ticket.id.uuidString).json")
        XCTAssertEqual(
          FileManager.default.fileExists(atPath: recordURL.path),
          mutatesBeforeFailing
        )
      }
    }

    func testFreeSpacePreCommandRefusalDeletesRecordWhilePostDeletionRefusalKeepsIt() async throws {
      // Free-space-only: pre-command refusal before spawning diskutil clears
      // the removal record so subsequent review/install requests are not stranded.
      do {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = FakeRemovalDisk(F.freeSpaceOnly(), install: nil)
        let service = server(root: root, disk: disk)
        let review = try await service.removal(ticketID: nil, confirmation: "", authorization: nil)
        let ticket = try XCTUnwrap(review.ticket)
        disk.preCommandRefusalOnGrow = RemovalFailure(
          message: RemovalText.activeResizeRunning,
          refusedBeforeCommand: true
        )
        let reply = try await service.removal(
          ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization()
        )
        XCTAssertFalse(reply.completed)
        XCTAssertFalse(reply.requiresReview)
        let recordURL = root.appendingPathComponent("removal-\(ticket.id.uuidString).json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: recordURL.path))
        // Subsequent review succeeds cleanly (not locked out by an unfinished record).
        disk.preCommandRefusalOnGrow = nil
        let nextReview = try await service.removal(
          ticketID: nil, confirmation: "", authorization: nil
        )
        XCTAssertNotNil(nextReview.ticket)
      }

      // Installation removal: once partitions have been deleted, a pre-command
      // refusal on growContainer MUST still retain the removal record.
      do {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = FakeRemovalDisk(F.converged(), install: F.convergedInstall)
        let service = server(root: root, disk: disk)
        let review = try await service.removal(ticketID: nil, confirmation: "", authorization: nil)
        let ticket = try XCTUnwrap(review.ticket)
        disk.preCommandRefusalOnGrow = RemovalFailure(
          message: RemovalText.activeResizeRunning,
          refusedBeforeCommand: true
        )
        let reply = try await service.removal(
          ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization()
        )
        XCTAssertFalse(reply.completed)
        XCTAssertTrue(reply.requiresReview)
        XCTAssertFalse(
          reply.message.contains("Nothing was changed."),
          "Post-deletion refusal must never contradict removal with 'Nothing was changed.'"
        )
        XCTAssertTrue(reply.message.contains(RemovalText.activeResizeRunningStopped))
        let recordURL = root.appendingPathComponent("removal-\(ticket.id.uuidString).json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: recordURL.path))
      }

      // Active resize starting between deletions stops before erasing further
      // partitions, preserves the removal record, and never claims nothing changed.
      do {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = FakeRemovalDisk(F.converged(), install: F.convergedInstall)
        let service = server(root: root, disk: disk)
        let review = try await service.removal(ticketID: nil, confirmation: "", authorization: nil)
        let ticket = try XCTUnwrap(review.ticket)
        disk.snapshotCalls = 0
        disk.activeResizeAfterOperations = 1
        let reply = try await service.removal(
          ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization()
        )
        XCTAssertFalse(reply.completed)
        XCTAssertTrue(reply.requiresReview)
        XCTAssertEqual(disk.operations.count, 1)
        // Only the execute() entry snapshot and index-0 pre-delete snapshot ran;
        // post-delete validation refused immediately without issuing snapshot().
        XCTAssertEqual(disk.snapshotCalls, 2)
        XCTAssertFalse(reply.message.contains("Nothing was changed."))
        XCTAssertTrue(reply.message.contains(RemovalText.activeResizeRunningStopped))
        let recordURL = root.appendingPathComponent("removal-\(ticket.id.uuidString).json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: recordURL.path))
      }

      // Active resize becoming visible as the review snapshot returns refuses
      // immediately BEFORE evidence collection (`diskutil info`/read-only mount).
      do {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = FakeRemovalDisk(F.converged(), install: F.convergedInstall)
        disk.afterSnapshot = { disk, count in
          if count == 1 { disk.safetyProbe = StubRemovalHostSafetyProbe(activeResize: true) }
        }
        let service = server(root: root, disk: disk)
        do {
          _ = try await service.removal(ticketID: nil, confirmation: "", authorization: nil)
          XCTFail("Expected activeResizeRunning refusal before review evidence read")
        } catch let failure as RemovalFailure {
          XCTAssertEqual(failure.message, RemovalText.activeResizeRunning)
        }
        XCTAssertEqual(disk.evidenceReads, 0)
        XCTAssertEqual(disk.startupReads, 0)
      }

      // Active resize becoming visible as the execution initial snapshot returns
      // refuses immediately BEFORE execution evidence revalidation.
      do {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = FakeRemovalDisk(F.converged(), install: F.convergedInstall)
        let service = server(root: root, disk: disk)
        let review = try await service.removal(ticketID: nil, confirmation: "", authorization: nil)
        let ticket = try XCTUnwrap(review.ticket)
        let evidenceAfterReview = disk.evidenceReads
        let snapshotsAfterReview = disk.snapshotCalls
        disk.afterSnapshot = { disk, count in
          if count == snapshotsAfterReview + 1 {
            disk.safetyProbe = StubRemovalHostSafetyProbe(activeResize: true)
          }
        }
        let reply = try await service.removal(
          ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization()
        )
        XCTAssertFalse(reply.completed)
        XCTAssertFalse(reply.requiresReview)
        XCTAssertEqual(disk.evidenceReads, evidenceAfterReview)
        XCTAssertTrue(disk.operations.isEmpty)
        let recordURL = root.appendingPathComponent("removal-\(ticket.id.uuidString).json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: recordURL.path))
      }

      // Post-deletion `growLimit` refusal from the operator's internal active-resize
      // guard MUST translate `activeResizeRunning` ("Nothing was changed.") into
      // `activeResizeRunningStopped`, keep `requiresReview == true`, and retain
      // the removal journal.
      do {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = FakeRemovalDisk(F.converged(), install: F.convergedInstall)
        let service = server(root: root, disk: disk)
        let review = try await service.removal(ticketID: nil, confirmation: "", authorization: nil)
        let ticket = try XCTUnwrap(review.ticket)
        disk.growLimitFailure = RemovalFailure(message: RemovalText.activeResizeRunning)
        let reply = try await service.removal(
          ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization()
        )
        XCTAssertFalse(reply.completed)
        XCTAssertTrue(reply.requiresReview)
        XCTAssertTrue(reply.message.contains(RemovalText.activeResizeRunningStopped))
        XCTAssertFalse(reply.message.contains("Nothing was changed."))
        let recordURL = root.appendingPathComponent("removal-\(ticket.id.uuidString).json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: recordURL.path))
      }

      // Active resize becoming visible as the pre-grow snapshot returns stops
      // immediately BEFORE `growLimit` (`diskutil apfs resizeContainer ... limits`).
      do {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = FakeRemovalDisk(F.freeSpaceOnly(), install: nil)
        let service = server(root: root, disk: disk)
        let review = try await service.removal(ticketID: nil, confirmation: "", authorization: nil)
        let ticket = try XCTUnwrap(review.ticket)
        let growLimitsAfterReview = disk.growLimitCalls
        let snapshotsAfterReview = disk.snapshotCalls
        // Free-space execute takes snapshot #2 (`first`) and snapshot #3 (`current` before growLimit).
        disk.afterSnapshot = { disk, count in
          if count == snapshotsAfterReview + 2 {
            disk.safetyProbe = StubRemovalHostSafetyProbe(activeResize: true)
          }
        }
        let reply = try await service.removal(
          ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization()
        )
        XCTAssertFalse(reply.completed)
        XCTAssertFalse(reply.requiresReview)
        XCTAssertEqual(disk.growLimitCalls, growLimitsAfterReview)
        XCTAssertTrue(disk.operations.isEmpty)
        let recordURL = root.appendingPathComponent("removal-\(ticket.id.uuidString).json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: recordURL.path))
      }

      // Active resize starting during review-time evidence collection refuses
      // immediately BEFORE calling `disks.startup(snapshot)` (`diskutil info`)
      // and never issues a ticket.
      do {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = FakeRemovalDisk(F.converged(), install: F.convergedInstall)
        disk.afterReviewEvidence = {
          $0.safetyProbe = StubRemovalHostSafetyProbe(activeResize: true)
        }
        let service = server(root: root, disk: disk)
        do {
          _ = try await service.removal(ticketID: nil, confirmation: "", authorization: nil)
          XCTFail("Expected activeResizeRunning refusal before startup read")
        } catch let failure as RemovalFailure {
          XCTAssertEqual(failure.message, RemovalText.activeResizeRunning)
        }
        XCTAssertEqual(disk.startupReads, 0)
      }

      // Active resize starting during evidence recheck before the first deletion
      // refuses immediately BEFORE reading startup state (`diskutil info`),
      // modifying the startup disk, writing a journal, or deleting.
      do {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = FakeRemovalDisk(F.converged(), install: F.convergedInstall)
        disk.startupState = .other("Omarchy")
        disk.startupAfterSet = [.success(.macOS)]
        let service = server(root: root, disk: disk)
        let review = try await service.removal(ticketID: nil, confirmation: "", authorization: nil)
        let ticket = try XCTUnwrap(review.ticket)
        let readsAfterReview = disk.startupReads
        disk.afterPlanning = { $0.safetyProbe = StubRemovalHostSafetyProbe(activeResize: true) }
        let reply = try await service.removal(
          ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization()
        )
        XCTAssertFalse(reply.completed)
        XCTAssertFalse(reply.requiresReview)
        XCTAssertEqual(disk.startupReads, readsAfterReview)
        XCTAssertTrue(disk.startupWrites.isEmpty)
        XCTAssertTrue(disk.operations.isEmpty)
        let recordURL = root.appendingPathComponent("removal-\(ticket.id.uuidString).json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: recordURL.path))
        XCTAssertFalse(RemovalText.activeResizeRunning.lowercased().contains("restart"))
      }

      // Active resize starting right after the first persistent bless write
      // stops BEFORE reading post-write startup state (`diskutil info`) or
      // performing a second `--nextonly` write, deletes nothing, and reports
      // the persistent startup disk change already made.
      do {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = FakeRemovalDisk(F.converged(), install: F.convergedInstall)
        disk.startupState = .other("Omarchy")
        disk.startupAfterSet = [.success(.nextStartupOverride), .success(.macOS)]
        disk.flipActiveResizeAfterFirstStartupWrite = true
        let service = server(root: root, disk: disk)
        let review = try await service.removal(ticketID: nil, confirmation: "", authorization: nil)
        let ticket = try XCTUnwrap(review.ticket)
        let readsAfterReview = disk.startupReads
        let reply = try await service.removal(
          ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization()
        )
        XCTAssertFalse(reply.completed)
        XCTAssertFalse(reply.requiresReview)
        XCTAssertEqual(disk.startupReads, readsAfterReview + 1)
        XCTAssertEqual(disk.startupWrites.count, 1)
        XCTAssertTrue(disk.operations.isEmpty)
        XCTAssertTrue(reply.message.contains("startup disk"))
        XCTAssertTrue(reply.message.contains("Nothing was deleted."))
        XCTAssertFalse(reply.message.contains("No disk changes were made."))
      }

      // Active resize starting right after the second `--nextonly` bless write
      // stops BEFORE reading confirmation startup state (`diskutil info`) and
      // deletes nothing.
      do {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = FakeRemovalDisk(F.converged(), install: F.convergedInstall)
        disk.startupState = .other("Omarchy")
        disk.startupAfterSet = [.success(.nextStartupOverride), .success(.macOS)]
        disk.flipActiveResizeAfterSecondStartupWrite = true
        let service = server(root: root, disk: disk)
        let review = try await service.removal(ticketID: nil, confirmation: "", authorization: nil)
        let ticket = try XCTUnwrap(review.ticket)
        let readsAfterReview = disk.startupReads
        let reply = try await service.removal(
          ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization()
        )
        XCTAssertFalse(reply.completed)
        XCTAssertFalse(reply.requiresReview)
        XCTAssertEqual(disk.startupReads, readsAfterReview + 2)
        XCTAssertEqual(disk.startupWrites.count, 2)
        XCTAssertTrue(disk.operations.isEmpty)
        XCTAssertTrue(reply.message.contains("Nothing was deleted."))
      }
    }
  }

  private struct RemovalCredentials: MachineOwnerCredentialValidating {
    let reject: Bool
    func validate(_ authorization: MachineOwnerAuthorization) throws {
      if reject { throw RemovalFailure(message: "password rejected") }
    }
  }
  private struct UnusedRemovalHandoffExecutor: ImportedEngineHandoffExecuting {
    func execute(
      _ package: ImportedEngineHandoffPackage, authorization: MachineOwnerAuthorization,
      operation: EngineHandoffOperation
    ) async throws -> Data {
      XCTFail("Removal must not use the install engine")
      throw RemovalFailure(message: "unexpected install")
    }
  }

  private final class BlockingRemovalDisk: RemovalDiskOperating, @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let resume = DispatchSemaphore(value: 0)
    private let disk = FakeRemovalDisk()
    func waitUntilEntered() -> Bool { entered.wait(timeout: .now() + 5) == .success }
    func snapshot() throws -> RemovalSnapshot { try disk.snapshot() }
    func evidence(for installation: RemovalInstallation, disk: String) throws -> RemovalEvidence {
      try self.disk.evidence(for: installation, disk: disk)
    }
    func startup(_ snapshot: RemovalSnapshot) throws -> RemovalStartup {
      try disk.startup(snapshot)
    }
    func setMacOSStartup(
      _ snapshot: RemovalSnapshot, nextOnly: Bool, authorization: MachineOwnerAuthorization
    ) throws {
      try disk.setMacOSStartup(snapshot, nextOnly: nextOnly, authorization: authorization)
    }
    func growLimit(_ macOS: RemovalPartition, disk: String) throws -> UInt64 {
      try self.disk.growLimit(macOS, disk: disk)
    }
    func deleteContainer(_ stub: RemovalPartition, disk: String) throws {
      entered.signal()
      guard resume.wait(timeout: .now() + 10) == .success else {
        throw RemovalFailure(message: "test timeout")
      }
      try self.disk.deleteContainer(stub, disk: disk)
    }
    func erasePartition(_ partition: RemovalPartition, disk: String) throws {
      try self.disk.erasePartition(partition, disk: disk)
    }
    func growContainer(
      _ macOS: RemovalPartition,
      expectedContainerUUID: String,
      expectedCeiling: UInt64?,
      disk: String
    ) throws {
      try self.disk.growContainer(
        macOS,
        expectedContainerUUID: expectedContainerUUID,
        expectedCeiling: expectedCeiling,
        disk: disk
      )
    }
  }

  private final class RecordingSelfUninstaller: HelperSelfUninstalling, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    let uninstallsAfterRemoval: Bool
    var calls: Int { lock.withLock { count } }
    init(uninstallsAfterRemoval: Bool = true) {
      self.uninstallsAfterRemoval = uninstallsAfterRemoval
    }
    func uninstallAfterRemoval() { lock.withLock { count += 1 } }
  }
#endif
