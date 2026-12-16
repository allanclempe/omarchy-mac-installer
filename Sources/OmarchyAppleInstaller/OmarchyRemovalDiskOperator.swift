#if os(macOS)
  import Darwin
  import Foundation
  import OpenDirectory

  enum RemovalStartupTool: Sendable {
    case blessGetBoot
    case nvramPrint
  }

  /// All executable paths and verbs are fixed here, never supplied by the XPC peer.
  struct MacRemovalDiskOperator: RemovalDiskOperating {
    var commands: @Sendable ([String]) throws -> Data = {
      try Self.systemRun("/usr/sbin/diskutil", $0, timeout: Self.isQuery($0) ? 120 : nil)
    }
    var targetType: @Sendable () throws -> String = {
      try SysctlHardwarePropertyReader().string(named: "hw.targettype")
    }
    var startupTools: @Sendable (RemovalStartupTool) throws -> Data = { tool in
      switch tool {
      case .blessGetBoot: try Self.systemRun("/usr/sbin/bless", ["--getBoot"], timeout: 120)
      case .nvramPrint: try Self.systemRun("/usr/sbin/nvram", ["-p"], timeout: 120)
      }
    }
    /// Runs `/usr/sbin/bless` with these arguments and the password line on
    /// stdin; throws RemovalStartupRefusal when it fails.
    var blessSetBoot:
      @Sendable (_ arguments: [String], _ input: Data, _ secret: Data) throws -> Void =
        { try Self.runBless($0, input: $1, secret: $2) }
    var openTree: @Sendable (_ mountPoint: String, _ device: String) throws -> RemovalFileTree = {
      try RemovalFileTree(mountPoint: $0, device: $1)
    }
    var makeMountPoint: @Sendable () throws -> URL = Self.privateMountPoint
    /// Opens an unmounted EFI partition's FAT32 file system for reading from its
    /// raw device; it is never mounted (see RemovalFATVolume).
    var openFAT:
      @Sendable (_ device: String, _ blockSize: Int, _ size: UInt64) throws ->
        any RemovalFileReading = { try RemovalFATVolume.rawDevice($0, blockSize: $1, size: $2) }
    /// The helper's root-owned `execution-journals`; nil reads no install journal.
    var installJournals: URL?
    var readInterruptedInstalls: @Sendable (URL) -> [RemovalInterruptedInstall] =
      Self.interruptedInstalls(in:)
    var readInterruptedStubInstalls: @Sendable (URL) -> RemovalInterruptedStubScan =
      Self.interruptedStubInstalls(in:)
    var safetyProbe: (any RemovalHostSafetyProbing)?

    private var effectiveSafetyProbe: any RemovalHostSafetyProbing {
      safetyProbe
        ?? SystemRemovalHostSafetyProbe(
          workingDirectory: installJournals?.deletingLastPathComponent()
        )
    }

    func hasActiveResizeProcess() -> Bool {
      effectiveSafetyProbe.hasActiveResizeProcess()
    }

    func hasActiveAPFSPreparationProcess() -> Bool {
      effectiveSafetyProbe.hasActiveAPFSPreparationProcess()
    }

    func requireRebootBeforeTrappedSpaceRecovery(
      for geometry: TrappedSpaceGeometry,
      allowRecordingObservation: Bool
    ) throws {
      try effectiveSafetyProbe.requireRebootBeforeTrappedSpaceRecovery(
        for: geometry,
        allowRecordingObservation: allowRecordingObservation
      )
    }

    func clearTrappedObservation() throws {
      try effectiveSafetyProbe.clearTrappedObservation()
    }

    func recordInterruptedTightNotch(_ checkpoint: InterruptedTightNotchCheckpoint) throws {
      try effectiveSafetyProbe.recordInterruptedTightNotch(checkpoint)
    }

    func clearInterruptedTightNotch() throws {
      try effectiveSafetyProbe.clearInterruptedTightNotch()
    }

    func interruptedTightNotchState(
      macOS: RemovalPartition,
      target: UInt64,
      in snapshot: RemovalSnapshot
    ) -> InterruptedTightNotchMatchState {
      effectiveSafetyProbe.interruptedTightNotchState(
        macOS: macOS,
        target: target,
        in: snapshot
      )
    }

    /// Every journal there of an install that stopped before writing asahi/ on
    /// its ESP. Unreadable or unsuitable records prove nothing and are skipped.
    /// The directory and every file are opened without following links, and
    /// files are named only relative to the directory that was checked.
    static func interruptedInstalls(in directory: URL) -> [RemovalInterruptedInstall] {
      interruptedInstalls(in: directory, owner: 0)
    }

    private enum JournalDirectoryOpen {
      case absent
      case unsuitable
      case opened(folder: Int32, journals: [String], allEntries: [String])
    }

    private static func openJournalDirectory(
      _ directory: URL,
      owner: uid_t
    ) -> JournalDirectoryOpen {
      let folder = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard folder >= 0 else { return errno == ENOENT ? .absent : .unsuitable }
      var status = stat()
      guard fstat(folder, &status) == 0, status.st_mode & S_IFMT == S_IFDIR,
        status.st_uid == owner, status.st_mode & 0o022 == 0
      else {
        close(folder)
        return .unsuitable
      }
      let listing = openat(folder, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard listing >= 0, let stream = fdopendir(listing) else {
        if listing >= 0 { close(listing) }
        close(folder)
        return .unsuitable
      }
      defer { closedir(stream) }
      var journals = [String]()
      var allEntries = [String]()
      while true {
        errno = 0
        guard let entry = readdir(stream) else {
          if errno != 0 {
            close(folder)
            return .unsuitable
          }
          break
        }
        let name = withUnsafeBytes(of: entry.pointee.d_name) {
          String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
        }
        if name == "." || name == ".." { continue }
        allEntries.append(name)
        if name.range(of: #"\A[a-f0-9]{64}\.jsonl\z"#, options: .regularExpression) != nil {
          journals.append(name)
        }
        guard journals.count <= 128, allEntries.count <= 512 else {
          close(folder)
          return .unsuitable
        }
      }
      return .opened(folder: folder, journals: journals.sorted(), allEntries: allEntries.sorted())
    }

    static func interruptedInstalls(in directory: URL, owner: uid_t)
      -> [RemovalInterruptedInstall]
    {
      guard case .opened(let folder, let names, _) = openJournalDirectory(directory, owner: owner)
      else { return [] }
      defer { close(folder) }
      return names.compactMap { name in
        guard case .read(let transcript) = read(name, in: folder, owner: owner, limit: 4 << 20),
          case .read(let target) = read(
            name + ".apfs-target-prepared.evidence", in: folder, owner: owner, limit: 65536)
        else { return nil }
        let receipt: Data?
        switch read(name + ".partitions.receipt", in: folder, owner: owner, limit: 65536) {
        case .read(let bytes): receipt = bytes
        case .absent: receipt = nil
        case .unsuitable: return nil
        }
        return RemovalInterruptedInstall.parse(
          transcript: transcript, target: target, receipt: receipt)
      }
    }

    static func interruptedStubInstalls(in directory: URL) -> RemovalInterruptedStubScan {
      interruptedStubInstalls(in: directory, owner: 0)
    }

    private static func isSafeRegularFile(_ name: String, in folder: Int32, owner: uid_t) -> Bool {
      let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
      guard fd >= 0 else { return false }
      defer { close(fd) }
      var status = stat()
      guard fstat(fd, &status) == 0,
        status.st_mode & S_IFMT == S_IFREG,
        status.st_uid == owner,
        status.st_mode & 0o022 == 0
      else {
        return false
      }
      return true
    }

    /// Scans the helper's execution-journals directory for interrupted bare-stub
    /// corroboration using a strict allowlist. Only canonical `<64-hex>.jsonl`
    /// journals and their exact pre-stub companions (`<journal>.performance.jsonl`,
    /// `<journal>.apfs-target-prepared.evidence`, and for `replace` journals
    /// `<journal>.existing-install-removed.evidence`) are permitted. Any
    /// unsuitable directory, unreadable/non-regular/corrupt journal, unsafe or
    /// orphan companion, later-stage evidence (`*.stub-and-esp-installed.evidence`,
    /// `*.recovery-handoff-prepared.evidence`), or `.partitions.receipt` sets
    /// `hasConflictingJournal = true` so bare-stub removal fails closed.
    ///
    /// Note: any `.partitions.receipt` (paired or orphan, including historical
    /// receipts from prior completed installs) conservatively vetoes bare-stub
    /// removal rather than inferring cross-plan supersession.
    static func interruptedStubInstalls(in directory: URL, owner: uid_t)
      -> RemovalInterruptedStubScan
    {
      let opened = openJournalDirectory(directory, owner: owner)
      switch opened {
      case .absent:
        return RemovalInterruptedStubScan(records: [], hasConflictingJournal: false)
      case .unsuitable:
        return RemovalInterruptedStubScan(records: [], hasConflictingJournal: true)
      case .opened(let folder, let names, let allEntries):
        defer { close(folder) }
        let journalSet = Set(names)
        var records = [RemovalInterruptedStub]()
        var hasConflict = false
        let allowedPerformanceSuffix = ".performance.jsonl"
        let allowedTargetEvidenceSuffix = ".apfs-target-prepared.evidence"
        let allowedRemovedEvidenceSuffix = ".existing-install-removed.evidence"
        for entry in allEntries {
          if journalSet.contains(entry) {
            continue
          }
          if entry.hasSuffix(allowedPerformanceSuffix) {
            let base = String(entry.dropLast(allowedPerformanceSuffix.count))
            if !journalSet.contains(base) || !isSafeRegularFile(entry, in: folder, owner: owner) {
              hasConflict = true
            }
          } else if entry.hasSuffix(allowedTargetEvidenceSuffix) {
            let base = String(entry.dropLast(allowedTargetEvidenceSuffix.count))
            if !journalSet.contains(base) {
              hasConflict = true
            }
          } else if entry.hasSuffix(allowedRemovedEvidenceSuffix) {
            let base = String(entry.dropLast(allowedRemovedEvidenceSuffix.count))
            if !journalSet.contains(base) {
              hasConflict = true
            }
          } else {
            // Any later-stage evidence (*.stub-and-esp-installed.evidence,
            // *.recovery-handoff-prepared.evidence), *.partitions.receipt,
            // non-canonical *.jsonl, or unknown file fails closed.
            hasConflict = true
          }
        }
        for name in names {
          switch read(name + ".partitions.receipt", in: folder, owner: owner, limit: 65536) {
          case .absent:
            break
          case .read, .unsuitable:
            hasConflict = true
            continue
          }
          guard case .read(let transcript) = read(name, in: folder, owner: owner, limit: 4 << 20)
          else {
            // A symlink, FIFO, wrong-owner, oversized, or unreadable journal in
            // execution-journals must fail closed for bare-stub removal.
            hasConflict = true
            continue
          }
          let target: Data?
          switch read(
            name + allowedTargetEvidenceSuffix, in: folder, owner: owner, limit: 65536)
          {
          case .read(let bytes): target = bytes
          case .absent: target = nil
          case .unsuitable:
            hasConflict = true
            continue
          }
          let removedEvidence: Data?
          switch read(
            name + allowedRemovedEvidenceSuffix, in: folder, owner: owner, limit: 65536)
          {
          case .read(let bytes): removedEvidence = bytes
          case .absent: removedEvidence = nil
          case .unsuitable:
            hasConflict = true
            continue
          }
          if let parsed = RemovalInterruptedStub.parse(
            transcript: transcript, target: target, removedEvidence: removedEvidence)
          {
            records.append(parsed)
          } else if target != nil || removedEvidence != nil {
            // Mutation evidence exists beside a journal that did not parse as a
            // clean interrupted bare stub -> fail closed.
            hasConflict = true
          } else if transcript.last != 10 {
            hasConflict = true
          } else if let envelopes = try? EngineTranscriptDecoder().decode(transcript) {
            // A pre-mutation-only journal (capabilities/inventory/plan, <= 3
            // records) never mutated the disk; anything past plan that isn't a
            // clean interrupted bare stub fails closed.
            if envelopes.count > 3 {
              hasConflict = true
            }
          } else {
            // Corrupt or unparseable journal fails closed.
            hasConflict = true
          }
        }
        return RemovalInterruptedStubScan(records: records, hasConflictingJournal: hasConflict)
      }
    }

    enum ProtectedFile {
      case read(Data)
      case absent, unsuitable
    }

    private static func read(_ name: String, in folder: Int32, owner: uid_t, limit: Int)
      -> ProtectedFile
    {
      let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
      guard fd >= 0 else { return errno == ENOENT ? .absent : .unsuitable }
      let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      var status = stat()
      guard fstat(fd, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
        status.st_uid == owner, status.st_mode & 0o022 == 0,
        status.st_size > 0, status.st_size <= limit,
        let bytes = try? handle.read(upToCount: limit + 1), bytes.count == Int(status.st_size)
      else { return .unsuitable }
      return .read(bytes)
    }

    func snapshot() throws -> RemovalSnapshot {
      let root = try plist(["info", "-plist", "/"])
      guard root["Internal"] as? Bool == true,
        let stores = root["APFSPhysicalStores"] as? [[String: Any]], stores.count == 1,
        let store = stores.first?["APFSPhysicalStore"] as? String,
        let rootReference = root["APFSContainerReference"] as? String
      else { throw invalid() }
      let physical = try plist(["info", "-plist", store])
      let disk = try string(physical, "ParentWholeDisk")
      let diskInfo = try plist(["info", "-plist", disk])
      guard diskInfo["Internal"] as? Bool == true,
        diskInfo["WholeDisk"] as? Bool == true,
        ["Physical", "Unknown"].contains(diskInfo["VirtualOrPhysical"] as? String ?? ""),
        diskInfo["Content"] as? String == "GUID_partition_scheme"
      else { throw invalid() }
      // Apple NVMe disks can report VirtualOrPhysical=Unknown in `info`.
      // Require membership in diskutil's independent internal/physical listing;
      // never infer that Unknown alone means a physical disk.
      let list = try plist(["list", "-plist", "internal", "physical"])
      guard let whole = list["AllDisksAndPartitions"] as? [[String: Any]],
        whole.filter({ $0["DeviceIdentifier"] as? String == disk }).count == 1,
        let entry = whole.first(where: { $0["DeviceIdentifier"] as? String == disk }),
        entry["Content"] as? String == "GUID_partition_scheme",
        let records = entry["Partitions"] as? [[String: Any]], records.count <= 32
      else { throw invalid() }
      let parts = try records.map { item -> RemovalPartition in
        let info = try plist(["info", "-plist", try string(item, "DeviceIdentifier")])
        guard try string(info, "ParentWholeDisk") == disk else { throw invalid() }
        let offset = try number(info, "PartitionMapPartitionOffset")
        let size = try number(info, "Size")
        guard size > 0, !offset.addingReportingOverflow(size).overflow else { throw invalid() }
        return RemovalPartition(
          identifier: try string(info, "DeviceIdentifier"), uuid: try uuid(info, "DiskUUID"),
          type: try string(info, "Content"), offset: offset, size: size,
          name: info["VolumeName"] as? String ?? "")
      }.sorted { $0.offset < $1.offset }
      let groups = try volumeGroups()
      let apfs = try plist(["apfs", "list", "-plist"])
      guard let rawContainers = apfs["Containers"] as? [[String: Any]] else { throw invalid() }
      var containers = [RemovalContainer]()
      var rootUUID: String?
      var macOSContainerCeiling: UInt64?
      var macOSContainerFree: UInt64?
      for raw in rawContainers {
        guard let physicalStores = raw["PhysicalStores"] as? [[String: Any]] else {
          throw invalid()
        }
        let matching = physicalStores.compactMap { item in
          parts.first { $0.identifier == item["DeviceIdentifier"] as? String }
        }
        if matching.isEmpty { continue }
        guard matching.count == 1, physicalStores.count == 1,
          let volumes = raw["Volumes"] as? [[String: Any]]
        else { throw invalid() }
        let parsed = try volumes.map { item -> RemovalVolume in
          guard let roles = item["Roles"] as? [String] else { throw invalid() }
          let volumeUUID = try uuid(item, "APFSVolumeUUID")
          return RemovalVolume(
            uuid: volumeUUID, name: try string(item, "Name"), roles: roles.sorted(),
            group: groups[volumeUUID], identifier: try string(item, "DeviceIdentifier"))
        }.sorted { $0.uuid < $1.uuid }
        let containerUUID = try uuid(raw, "APFSContainerUUID")
        if raw["ContainerReference"] as? String == rootReference {
          rootUUID = containerUUID
          let ceiling = try number(raw, "CapacityCeiling")
          let free = try number(raw, "CapacityFree")
          guard ceiling > 0, free <= ceiling else { throw invalid() }
          macOSContainerCeiling = ceiling
          macOSContainerFree = free
        }
        containers.append(
          RemovalContainer(uuid: containerUUID, storeUUID: matching[0].uuid, volumes: parsed))
      }
      guard let rootUUID else { throw invalid() }
      return RemovalSnapshot(
        disk: disk, devicePath: try string(diskInfo, "DeviceTreePath"),
        diskSize: try number(diskInfo, "Size"), macOSStoreUUID: try uuid(physical, "DiskUUID"),
        macOSContainerUUID: rootUUID, partitions: parts,
        containers: containers.sorted { $0.uuid < $1.uuid },
        macOSContainerCeiling: macOSContainerCeiling,
        macOSContainerFree: macOSContainerFree)
    }

    /// Volume UUID → volume-group UUID. A volume listed in two groups is invalid.
    private func volumeGroups() throws -> [String: String] {
      let listing = try plist(["apfs", "listVolumeGroups", "-plist"])
      guard let containers = listing["Containers"] as? [[String: Any]] else { throw invalid() }
      var result = [String: String]()
      for container in containers {
        for group in container["VolumeGroups"] as? [[String: Any]] ?? [] {
          let groupUUID = try uuid(group, "APFSVolumeGroupUUID")
          guard let volumes = group["Volumes"] as? [[String: Any]] else { throw invalid() }
          for volume in volumes {
            let volumeUUID = try uuid(volume, "DiskUUID")
            guard result.updateValue(groupUUID, forKey: volumeUUID) == nil else {
              throw invalid()
            }
          }
        }
      }
      return result
    }

    func evidence(for installation: RemovalInstallation, disk: String) throws -> RemovalEvidence {
      let esp = try withEFIPartition(installation.esp.identifier, uuid: installation.esp.uuid) {
        info in
        try string(info, "ParentWholeDisk") == disk && info["Content"] as? String == "EFI"
      } read: { tree in
        (
          try tree.read(["m1n1", "boot.bin"], limit: 64 << 20),
          try tree.read(["asahi", "stub_info.json"], limit: 1 << 20),
          try tree.read(["asahi", "installer.log"], limit: 32 << 20),
          // Optional provenance marker: an unreadable, oversized, or wrong-type
          // file degrades one-step eligibility without blocking manual removal.
          (try? tree.read(["omarchy", "install.conf"], limit: 64 << 10)) ?? nil
        )
      }
      let stub = try withVolume(installation.system.identifier, uuid: installation.system.uuid) {
        info in
        let stores = (info["APFSPhysicalStores"] as? [[String: Any]])?.compactMap {
          $0["APFSPhysicalStore"] as? String
        }
        return stores == [installation.stub.identifier]
      } read: { tree in
        let externalDataExists: Bool
        do {
          externalDataExists = try tree.exists(["Aurora", "Recovery", "InstallData"])
        } catch {
          // Match RecoveryInstallData.configuration: never fall back to legacy
          // embedded config if the external data path cannot be verified absent.
          externalDataExists = true
        }
        let installConfig: Data?
        if externalDataExists {
          installConfig =
            (try? tree.read(
              ["Aurora", "Recovery", "InstallData", "install-config.json"], limit: 64 << 10)) ?? nil
        } else {
          installConfig =
            (try? tree.read(
              [
                InstallerProductIdentity.recoveryAppBundleName, "Contents", "Resources",
                "install-config.json",
              ], limit: 64 << 10)) ?? nil
        }
        let recoveryPlist =
          (try? tree.read(
            [InstallerProductIdentity.recoveryAppBundleName, "Contents", "Info.plist"],
            limit: 64 << 10)) ?? nil
        return (
          try tree.exists("Library"),
          try tree.read(
            ["Finish Installation.app", "Contents", "Resources", "boot.bin"], limit: 64 << 20),
          installConfig,
          recoveryPlist
        )
      }
      return RemovalEvidence(
        files: RemovalInstallFiles(
          espBootObject: esp.0, stubInfo: esp.1, installerLog: esp.2, stubHasLibrary: stub.0,
          stubBootObject: stub.1,
          interruptedInstalls: installJournals.map(readInterruptedInstalls) ?? [],
          espOmarchyInstallConf: esp.3, stubInstallConfig: stub.2,
          stubRecoveryAppInfoPlist: stub.3))
    }

    private static func singleRawPhysicalStore(
      _ info: [String: Any], key: String, identifierKey: String
    ) -> String? {
      guard let rawStores = info[key] as? [[String: Any]], rawStores.count == 1,
        let identifier = rawStores[0][identifierKey] as? String, !identifier.isEmpty
      else {
        return nil
      }
      return identifier
    }

    private static func isConfirmedUnmounted(_ info: [String: Any]) -> Bool {
      guard let mountPoint = info["MountPoint"] as? String, mountPoint.isEmpty else {
        return false
      }
      return info["WritableVolume"] as? Bool != true
    }

    func bareStubEvidence(for bareStub: RemovalBareStub, disk: String) throws
      -> RemovalBareStubEvidence
    {
      try bareStubEvidence(for: bareStub, disk: disk, requireUnmounted: false)
    }

    private func requireNoAPFSSnapshots(_ volume: RemovalVolume) throws {
      let listing: [String: Any]
      do {
        listing = try plist(["apfs", "listSnapshots", volume.identifier, "-plist"])
      } catch {
        throw RemovalFailure(
          message:
            "macOS couldn’t check whether the unfinished startup partition has APFS snapshots. Close this window and try again."
        )
      }
      guard let snapshots = listing["Snapshots"] as? [[String: Any]] else {
        throw RemovalFailure(
          message:
            "macOS reported unreadable APFS snapshot data for the unfinished startup partition. Close this window and try again."
        )
      }
      guard snapshots.isEmpty else {
        throw RemovalFailure(
          message:
            "The unfinished startup partition still has \(snapshots.count) APFS snapshot\(snapshots.count == 1 ? "" : "s"), so it can’t be confirmed as empty."
        )
      }
    }

    func bareStubEvidence(
      for bareStub: RemovalBareStub, disk: String, requireUnmounted: Bool
    ) throws -> RemovalBareStubEvidence {
      try requireNoAPFSSnapshots(bareStub.volume)
      let inspection = try withVolume(
        bareStub.volume.identifier,
        uuid: bareStub.volume.uuid,
        requireUnmounted: requireUnmounted
      ) { info in
        let store = Self.singleRawPhysicalStore(
          info, key: "APFSPhysicalStores", identifierKey: "APFSPhysicalStore")
        let mountPoint = info["MountPoint"] as? String
        let volumeName = info["VolumeName"] as? String
        return store == bareStub.stub.identifier
          && mountPoint != "/"
          && volumeName == bareStub.name
      } read: { tree in
        try tree.inspectBareStubRoot(limit: 64)
      }
      let scan =
        installJournals.map(readInterruptedStubInstalls)
        ?? RemovalInterruptedStubScan(records: [], hasConflictingJournal: false)
      return RemovalBareStubEvidence(
        unexpectedEntries: inspection.unexpectedEntries,
        contentDigest: inspection.contentDigest,
        interruptedStubs: scan.records,
        hasConflictingJournal: scan.hasConflictingJournal
      )
    }

    /// Reads an EFI partition in place when macOS already mounted it, otherwise
    /// straight from its raw device. It must be the one the approved snapshot
    /// names, by BSD identifier and UUID, before and after it is read.
    private func withEFIPartition<T>(
      _ identifier: String, uuid expected: String, belongs: ([String: Any]) throws -> Bool,
      read body: (any RemovalFileReading) throws -> T
    ) throws -> T {
      let info = try reviewed(identifier, uuid: expected, belongs: belongs)
      if let mounted = info["MountPoint"] as? String, !mounted.isEmpty {
        return try body(openTree(mounted, identifier))
      }
      let volume: any RemovalFileReading
      do {
        volume = try openFAT(
          identifier, Int(try number(info, "DeviceBlockSize")), try number(info, "Size"))
      } catch {
        throw RemovalFailure(message: "\(identifier) couldn’t be read without mounting it.")
      }
      let result = try body(volume)
      _ = try reviewed(identifier, uuid: expected, belongs: belongs)
      return result
    }

    private func reviewed(
      _ identifier: String, uuid expected: String, belongs: ([String: Any]) throws -> Bool
    ) throws -> [String: Any] {
      let info = try plist(["info", "-plist", identifier])
      guard try string(info, "DeviceIdentifier") == identifier,
        try uuid(info, "DiskUUID") == expected, try belongs(info)
      else { throw RemovalFailure(message: "\(identifier) isn’t the volume that was reviewed.") }
      return info
    }

    /// Reads a volume in place when macOS already mounted it (unless
    /// `requireUnmounted` is true, in which case an unexpected mount refuses),
    /// otherwise mounts it read-only at a private directory and unmounts it
    /// again. The volume must be the one the approved snapshot names, by BSD
    /// identifier and UUID.
    private func withVolume<T>(
      _ identifier: String, uuid expected: String,
      requireUnmounted: Bool = false,
      belongs: ([String: Any]) throws -> Bool, read body: (RemovalFileTree) throws -> T
    ) throws -> T {
      let info = try reviewed(identifier, uuid: expected, belongs: belongs)
      if requireUnmounted {
        guard Self.isConfirmedUnmounted(info) else {
          throw RemovalFailure(
            message:
              "The unfinished startup partition was remounted before removal. Close this window and review removal again."
          )
        }
      } else if let mounted = info["MountPoint"] as? String, !mounted.isEmpty {
        return try body(openTree(mounted, identifier))
      }
      let directory = try makeMountPoint()
      let path = directory.resolvingSymlinksInPath().path
      func release() {
        if (try? plist(["info", "-plist", identifier]))?["MountPoint"] as? String == path {
          _ = try? run(["unmount", identifier])
        }
      }
      do {
        _ = try run(["mount", "readOnly", "nobrowse", "-mountPoint", path, identifier])
      } catch {
        release()
        _ = Darwin.rmdir(path)
        throw RemovalFailure(message: "\(identifier) couldn’t be mounted read-only.")
      }
      let result = Result<T, any Error>(catching: {
        let mounted = try plist(["info", "-plist", identifier])
        guard let actual = mounted["MountPoint"] as? String,
          URL(fileURLWithPath: actual).resolvingSymlinksInPath().path == path,
          mounted["WritableVolume"] as? Bool == false
        else { throw RemovalFailure(message: "\(identifier) wasn’t mounted read-only.") }
        return try body(openTree(path, identifier))
      })
      do { _ = try run(["unmount", identifier]) } catch {
        throw RemovalFailure(message: "\(identifier) couldn’t be unmounted after checking it.")
      }
      _ = Darwin.rmdir(path)
      return try result.get()
    }

    /// The persistent choice comes from `bless --getBoot`. A one-time choice
    /// (alt-boot-volume) counts only when it and boot-volume both name the
    /// running macOS: its APFS store and its volume group.
    func startup(_ snapshot: RemovalSnapshot) throws -> RemovalStartup {
      guard let variables = try? startupTools(.nvramPrint) else { return .unknown }
      var values = [String: [String]]()
      for line in String(decoding: variables, as: UTF8.self).split(whereSeparator: \.isNewline) {
        let fields = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
        values[String(fields[0]), default: []].append(fields.count > 1 ? String(fields[1]) : "")
      }
      guard let group = try? bootedGroup(snapshot) else { return .unknown }
      let macOS = RemovalBootTarget(store: snapshot.macOSStoreUUID, group: group)
      func target(_ name: String) -> RemovalBootTarget? {
        guard let found = values[name], found.count == 1 else { return nil }
        return RemovalBootTarget(nvram: found[0])
      }
      if values["alt-boot-volume"] != nil {
        guard target("alt-boot-volume") == macOS, target("boot-volume") == macOS else {
          return .nextStartupOverride
        }
      }
      guard let raw = try? startupTools(.blessGetBoot) else { return .unknown }
      let device = String(decoding: raw, as: UTF8.self).trimmingCharacters(
        in: .whitespacesAndNewlines)
      guard device.hasPrefix("/dev/disk"), !device.contains(" ") else { return .unknown }
      let identifier = String(device.dropFirst(5))
      guard let info = try? plist(["info", "-plist", identifier]),
        let stores = info["APFSPhysicalStores"] as? [[String: Any]], stores.count == 1,
        let store = stores[0]["APFSPhysicalStore"] as? String,
        let storeInfo = try? plist(["info", "-plist", store]),
        let storeUUID = try? uuid(storeInfo, "DiskUUID"),
        let parent = try? string(storeInfo, "ParentWholeDisk")
      else { return .unknown }
      if storeUUID == snapshot.macOSStoreUUID, parent == snapshot.disk {
        // Another macOS can share the container; the group tells them apart.
        guard (try? uuid(info, "APFSVolumeGroupID")) == group else { return .unknown }
        if values["boot-volume"] != nil, target("boot-volume") != macOS { return .unknown }
        return .macOS
      }
      let name = info["VolumeName"] as? String ?? ""
      return .other(name.isEmpty ? identifier : name)
    }

    /// The volume group of the running macOS, after proving `/` is still on
    /// the macOS store that removal returns the space to.
    private func bootedGroup(_ snapshot: RemovalSnapshot) throws -> String {
      let root = try plist(["info", "-plist", "/"])
      guard let stores = root["APFSPhysicalStores"] as? [[String: Any]], stores.count == 1,
        let store = stores[0]["APFSPhysicalStore"] as? String,
        let storeInfo = try? plist(["info", "-plist", store]),
        (try? uuid(storeInfo, "DiskUUID")) == snapshot.macOSStoreUUID,
        (try? string(storeInfo, "ParentWholeDisk")) == snapshot.disk
      else {
        throw RemovalFailure(
          message: "The running macOS isn’t the one removal returns the space to.")
      }
      return try uuid(root, "APFSVolumeGroupID")
    }

    func setMacOSStartup(
      _ snapshot: RemovalSnapshot, nextOnly: Bool, authorization: MachineOwnerAuthorization
    ) throws {
      try preCommand {
        try requireNoActiveResize()
        _ = try bootedGroup(snapshot)
        try requireNoActiveResize()
      }
      let arguments =
        ["--mount", "/", "--setBoot"] + (nextOnly ? ["--nextonly"] : [])
        + ["--user", authorization.username, "--stdinpass"]
      try blessSetBoot(arguments, authorization.password + Data([10]), authorization.password)
    }

    static func runBless(
      _ arguments: [String], input: Data, secret: Data, executable: String = "/usr/sbin/bless"
    ) throws {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: executable)
      process.arguments = arguments
      process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
      let inputPipe = Pipe()
      let outputPipe = Pipe()
      process.standardInput = inputPipe
      process.standardOutput = outputPipe
      process.standardError = outputPipe
      let output = BoundedStandardErrorCollector(limit: 16_384)
      do { try output.start(reading: outputPipe.fileHandleForReading) } catch {
        throw RemovalStartupRefusal(reason: "bless couldn’t be started")
      }
      defer { output.cancel() }
      let exited = DispatchSemaphore(value: 0)
      process.terminationHandler = { _ in exited.signal() }
      do { try process.run() } catch {
        throw RemovalStartupRefusal(reason: "bless couldn’t be started")
      }
      let writer = inputPipe.fileHandleForWriting
      _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
      try? writer.write(contentsOf: input)
      try? writer.close()
      if exited.wait(timeout: .now() + 120) == .timedOut {
        process.terminate()
        _ = exited.wait(timeout: .now() + 5)
        throw RemovalStartupRefusal(reason: "bless didn’t finish within two minutes")
      }
      let captured = output.finish()
      guard process.terminationReason == .exit, process.terminationStatus == 0 else {
        let text = EngineStandardErrorRedactor.redact(
          captured.data, truncated: captured.truncated, secrets: [secret])
        let last = text.split(whereSeparator: \.isNewline)
          .map { $0.trimmingCharacters(in: .whitespaces) }.last { !$0.isEmpty }
        throw RemovalStartupRefusal(
          reason: String(
            (last ?? "bless stopped with code \(process.terminationStatus)").prefix(300)))
      }
    }

    func growLimit(_ macOS: RemovalPartition, disk: String) throws -> UInt64 {
      try requireNoActiveResize()
      try requireIdentity(macOS, disk: disk)
      try requireNoActiveResize()
      let limits = try plist(["apfs", "resizeContainer", macOS.identifier, "limits", "-plist"])
      return try number(limits, "MaximumSize")
    }

    func unmountBareStubVolume(_ bareStub: RemovalBareStub, disk: String) throws {
      let info = try preCommand { () throws -> [String: Any] in
        try requireNoActiveAPFSPreparation()
        try requireIdentity(bareStub.stub, disk: disk)
        return try reviewed(bareStub.volume.identifier, uuid: bareStub.volume.uuid) { info in
          let store = Self.singleRawPhysicalStore(
            info, key: "APFSPhysicalStores", identifierKey: "APFSPhysicalStore")
          let mountPoint = info["MountPoint"] as? String
          let volumeName = info["VolumeName"] as? String
          return store == bareStub.stub.identifier
            && mountPoint != "/"
            && volumeName == bareStub.name
        }
      }
      if !Self.isConfirmedUnmounted(info) {
        do {
          // Non-force unmount: if anything has a file open on the volume, fail
          // closed before deletion rather than force-unmounting.
          _ = try run(["unmount", bareStub.volume.identifier])
        } catch {
          throw RemovalFailure(
            message:
              "The unfinished startup partition couldn’t be unmounted cleanly before removal. Close anything using it and try again.",
            nothingDeleted: true,
            refusedBeforeCommand: true
          )
        }
        let after = try reviewed(bareStub.volume.identifier, uuid: bareStub.volume.uuid) { info in
          let store = Self.singleRawPhysicalStore(
            info, key: "APFSPhysicalStores", identifierKey: "APFSPhysicalStore")
          let volumeName = info["VolumeName"] as? String
          return store == bareStub.stub.identifier
            && Self.isConfirmedUnmounted(info)
            && volumeName == bareStub.name
        }
        guard Self.isConfirmedUnmounted(after) else {
          throw RemovalFailure(
            message:
              "The unfinished startup partition remained mounted before removal. Close anything using it and try again.",
            nothingDeleted: true,
            refusedBeforeCommand: true
          )
        }
      }
    }

    func deleteBareStubContainer(_ bareStub: RemovalBareStub, disk: String) throws {
      try preCommand {
        try requireNoActiveAPFSPreparation()
        try requireIdentity(bareStub.stub, disk: disk)
        // Confirm the container still has a single raw physical store and only
        // the reviewed bare-stub volume with empty roles.
        let apfs = try plist(["apfs", "list", "-plist"])
        guard let containers = apfs["Containers"] as? [[String: Any]] else {
          throw RemovalFailure(message: "macOS couldn’t report the unfinished APFS container.")
        }
        var matching = [[String: Any]]()
        for raw in containers {
          guard let rawStores = raw["PhysicalStores"] as? [[String: Any]] else {
            throw RemovalFailure(message: "macOS reported malformed APFS physical stores.")
          }
          let referencesStub = rawStores.contains {
            $0["DeviceIdentifier"] as? String == bareStub.stub.identifier
          }
          if referencesStub {
            guard rawStores.count == 1,
              rawStores[0]["DeviceIdentifier"] as? String == bareStub.stub.identifier
            else {
              throw RemovalFailure(
                message:
                  "The unfinished startup partition’s APFS container changed since you reviewed it. Close this window and review removal again."
              )
            }
            matching.append(raw)
          }
        }
        guard matching.count == 1,
          let volumes = matching[0]["Volumes"] as? [[String: Any]],
          volumes.count == 1,
          let vol = volumes.first,
          (try? uuid(vol, "APFSVolumeUUID")) == bareStub.volume.uuid,
          (try? string(vol, "DeviceIdentifier")) == bareStub.volume.identifier,
          (try? string(vol, "Name")) == bareStub.name,
          let roles = vol["Roles"] as? [String],
          roles.isEmpty
        else {
          throw RemovalFailure(
            message:
              "The unfinished startup partition changed since you reviewed it. Close this window and review removal again."
          )
        }
        // Enumerate APFS snapshots BEFORE the final identity-bound unmounted
        // check so a writable remount during listSnapshots cannot slip past.
        try requireNoAPFSSnapshots(bareStub.volume)
        // `diskutil apfs list -plist` can omit MountPoint even for mounted
        // volumes; always perform a fresh identity-bound `diskutil info -plist`
        // check on the volume immediately before deletion.
        let volInfo = try reviewed(bareStub.volume.identifier, uuid: bareStub.volume.uuid) { info in
          let store = Self.singleRawPhysicalStore(
            info, key: "APFSPhysicalStores", identifierKey: "APFSPhysicalStore")
          let volumeName = info["VolumeName"] as? String
          return store == bareStub.stub.identifier && volumeName == bareStub.name
        }
        guard Self.isConfirmedUnmounted(volInfo) else {
          throw RemovalFailure(
            message:
              "The unfinished startup partition was remounted before removal. Close this window and review removal again."
          )
        }
        try requireNoActiveAPFSPreparation()
      }
      try mutate(["apfs", "deleteContainer", bareStub.stub.identifier])
    }

    func deleteContainer(_ stub: RemovalPartition, disk: String) throws {
      try preCommand {
        try requireNoActiveAPFSPreparation()
        try requireIdentity(stub, disk: disk)
        try requireNoActiveAPFSPreparation()
      }
      try mutate(["apfs", "deleteContainer", stub.identifier])
    }
    func erasePartition(_ partition: RemovalPartition, disk: String) throws {
      try preCommand {
        try requireNoActiveResize()
        try requireIdentity(partition, disk: disk)
        try requireNoActiveResize()
      }
      try mutate(["eraseVolume", "free", "none", partition.identifier])
    }
    func resizeContainer(
      _ macOS: RemovalPartition,
      expectedContainerUUID: String,
      expectedCeiling: UInt64,
      to bytes: UInt64,
      disk: String
    ) throws {
      try preCommand {
        try requireNoActiveResize()
        try requireIdentity(macOS, disk: disk)
        try requireNoActiveResize()
        let live = try liveContainerState(for: macOS)
        guard !expectedContainerUUID.isEmpty,
          live.uuid.uppercased() == expectedContainerUUID.uppercased(),
          live.ceiling == expectedCeiling,
          live.ceiling > 0,
          live.ceiling < bytes,
          bytes < macOS.size
        else {
          throw RemovalFailure(message: "macOS storage changed before resizing. Removal stopped.")
        }
        let actualDelta = macOS.size - bytes
        guard
          RemovalLayout.hasFreeSpaceMargin(
            forNotchDelta: actualDelta,
            containerFreeBytes: live.free
          )
        else {
          throw RemovalFailure(
            message:
              "macOS free space dropped below the required safety margin before resizing. Close this window and review removal again."
          )
        }
        try requireNoActiveResize()
      }
      try mutate(["apfs", "resizeContainer", macOS.identifier, String(bytes)])
    }
    func growContainer(
      _ macOS: RemovalPartition,
      expectedContainerUUID: String,
      expectedCeiling: UInt64?,
      disk: String
    ) throws {
      try preCommand {
        try requireNoActiveResize()
        try requireIdentity(macOS, disk: disk)
        try requireNoActiveResize()
        let live = try liveContainerState(for: macOS)
        guard !expectedContainerUUID.isEmpty,
          live.uuid.uppercased() == expectedContainerUUID.uppercased()
        else {
          throw RemovalFailure(message: "macOS storage changed before resizing. Removal stopped.")
        }
        if let expectedCeiling, live.ceiling != expectedCeiling {
          throw RemovalFailure(message: "macOS storage changed before resizing. Removal stopped.")
        }
        try requireNoActiveResize()
      }
      try mutate(["apfs", "resizeContainer", macOS.identifier, "0"])
    }

    private func requireNoActiveResize() throws {
      guard !effectiveSafetyProbe.hasActiveResizeProcess() else {
        throw RemovalFailure(message: RemovalText.activeResizeRunning)
      }
    }

    private func requireNoActiveAPFSPreparation() throws {
      guard !effectiveSafetyProbe.hasActiveAPFSPreparationProcess() else {
        throw RemovalFailure(message: RemovalText.activeResizeRunning)
      }
    }

    /// Wraps read-only mutation-boundary checks that run strictly before
    /// spawning `diskutil`, tagging any refusal with `refusedBeforeCommand`.
    private func preCommand<T>(_ work: () throws -> T) throws -> T {
      do {
        return try work()
      } catch var failure as RemovalFailure {
        failure.refusedBeforeCommand = true
        throw failure
      } catch {
        throw RemovalFailure(message: error.localizedDescription, refusedBeforeCommand: true)
      }
    }

    private func liveContainerState(
      for macOS: RemovalPartition
    ) throws -> (uuid: String, ceiling: UInt64, free: UInt64) {
      let apfs = try plist(["apfs", "list", "-plist"])
      guard let rawContainers = apfs["Containers"] as? [[String: Any]] else {
        throw RemovalFailure(message: "macOS storage state could not be verified. Removal stopped.")
      }
      let matching = rawContainers.filter { container in
        guard let stores = container["PhysicalStores"] as? [[String: Any]],
          stores.count == 1,
          let store = stores.first
        else { return false }
        let dev = store["DeviceIdentifier"] as? String
        let storeUUID = (store["DiskUUID"] as? String)?.uppercased()
        return dev == macOS.identifier && storeUUID == macOS.uuid.uppercased()
      }
      guard matching.count == 1,
        let containerUUID = try? uuid(matching[0], "APFSContainerUUID"),
        let ceiling = try? number(matching[0], "CapacityCeiling"),
        let free = try? number(matching[0], "CapacityFree"),
        free <= ceiling
      else {
        throw RemovalFailure(message: "macOS storage state could not be verified. Removal stopped.")
      }
      return (containerUUID, ceiling, free)
    }

    /// Commands take the BSD identifier from the snapshot just validated, after
    /// proving it is still that partition on that disk. A UUID argument could
    /// resolve to an attached clone.
    private func requireIdentity(_ part: RemovalPartition, disk: String) throws {
      let info = try plist(["info", "-plist", part.identifier])
      guard try string(info, "DeviceIdentifier") == part.identifier,
        try uuid(info, "DiskUUID") == part.uuid, try string(info, "ParentWholeDisk") == disk,
        try number(info, "PartitionMapPartitionOffset") == part.offset,
        try number(info, "Size") == part.size
      else { throw RemovalFailure(message: "The disk identity changed. Removal stopped.") }
    }

    private func mutate(_ arguments: [String]) throws { _ = try run(arguments) }
    private func plist(_ arguments: [String]) throws -> [String: Any] {
      guard
        let value = try PropertyListSerialization.propertyList(from: run(arguments), format: nil)
          as? [String: Any]
      else { throw invalid() }
      return value
    }
    private func run(_ arguments: [String]) throws -> Data { try commands(arguments) }

    /// Reading the disk, and mounting or unmounting the startup container to
    /// read it, may be given up on. A change to the partition map never is.
    static func isQuery(_ arguments: [String]) -> Bool {
      switch arguments.first {
      case "info", "list", "mount", "unmount": return true
      case "apfs":
        return ["list", "listVolumeGroups", "listSnapshots"].contains(
          arguments.dropFirst().first ?? "")
          || (arguments.count == 5 && arguments[1] == "resizeContainer"
            && arguments[3] == "limits")
      default: return false
      }
    }

    /// Runs a fixed tool. With `timeout`, a tool that hasn't finished in that
    /// many seconds is stopped and removal refuses, rather than waiting on a
    /// disk service that stopped answering. A failure quotes the tool's last
    /// line of standard error.
    static func systemRun(_ executable: String, _ arguments: [String], timeout: Int? = nil)
      throws -> Data
    {
      do {
        return try BoundedProcessRunner.run(
          executable: executable,
          arguments: arguments,
          timeout: timeout.map(TimeInterval.init)
        )
      } catch BoundedProcessError.setupFailed {
        throw RemovalFailure(message: "macOS could not start the disk operation.")
      } catch BoundedProcessError.timedOut {
        throw RemovalFailure(
          message: "macOS didn’t finish the disk operation within \(timeout ?? 0) seconds.")
      } catch BoundedProcessError.nonZeroExit(let status, let said) {
        throw RemovalFailure(
          message: "macOS could not complete the disk operation (code \(status))"
            + (said.map { ": \($0.prefix(300))" } ?? "."))
      } catch BoundedProcessError.outputTruncated {
        throw RemovalFailure(message: "The disk response was too large.")
      }
    }
    static func privateMountPoint() throws -> URL {
      var template = Array(
        FileManager.default.temporaryDirectory.appendingPathComponent("omarchy-removal-XXXXXX")
          .path.utf8CString)
      guard let created = mkdtemp(&template) else {
        throw RemovalFailure(
          message: "A private folder for checking the installation couldn’t be made.")
      }
      return URL(fileURLWithPath: String(cString: created), isDirectory: true)
    }
    private func string(_ value: [String: Any], _ key: String) throws -> String {
      guard let result = value[key] as? String, !result.isEmpty else { throw invalid() }
      return result
    }
    private func uuid(_ value: [String: Any], _ key: String) throws -> String {
      guard let result = UUID(uuidString: try string(value, key)) else { throw invalid() }
      return result.uuidString
    }
    private func number(_ value: [String: Any], _ key: String) throws -> UInt64 {
      guard let result = value[key] as? NSNumber,
        CFGetTypeID(result as CFTypeRef) != CFBooleanGetTypeID(),
        result.int64Value >= 0
      else { throw invalid() }
      return result.uint64Value
    }
    private func invalid() -> RemovalFailure {
      RemovalFailure(
        message: "The internal macOS disk layout could not be verified.")
    }
  }

  /// Read-only access below one mount root: every component is opened with
  /// O_NOFOLLOW and must stay on the root's device, so a link can't lead the
  /// helper elsewhere. Only ENOENT counts as "absent".
  final class RemovalFileTree: @unchecked Sendable {
    private let root: Int32
    private let device: dev_t

    /// Opens a mount root and proves it is the root of `device`'s mount.
    convenience init(mountPoint: String, device: String) throws {
      guard let resolved = realpath(mountPoint, nil) else { throw Self.failure(mountPoint) }
      let path = String(cString: resolved)
      free(resolved)
      let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard descriptor >= 0 else { throw Self.failure(path) }
      var filesystem = statfs()
      var opened = stat()
      var named = stat()
      guard fstatfs(descriptor, &filesystem) == 0, fstat(descriptor, &opened) == 0,
        Self.text(&filesystem.f_mntfromname) == "/dev/\(device)",
        Self.text(&filesystem.f_mntonname) == path,
        lstat(path, &named) == 0, named.st_dev == opened.st_dev, named.st_ino == opened.st_ino
      else {
        close(descriptor)
        throw RemovalFailure(message: "\(device) isn’t mounted where macOS reported it.")
      }
      try self.init(descriptor: descriptor)
    }

    /// Takes ownership of an open directory descriptor.
    init(descriptor: Int32) throws {
      var info = stat()
      guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
        close(descriptor)
        throw RemovalFailure(message: "A checked volume couldn’t be opened.")
      }
      root = descriptor
      device = info.st_dev
    }

    deinit { close(root) }

    func exists(_ name: String) throws -> Bool {
      var info = stat()
      if fstatat(root, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
      guard errno == ENOENT else { throw Self.failure(name) }
      return false
    }

    struct BareStubRootInspection: Equatable, Sendable {
      let unexpectedEntries: [String]
      let contentDigest: SHA256Digest
    }

    /// Inspects the mount root of a candidate bare stub volume without ever
    /// following symlinks or crossing devices. Only strictly empty directories
    /// from `emptyOnlyMetadataDirectories` and a bounded `.fseventsd` directory
    /// containing solely regular `fseventsd-uuid` / 16-hex event logs (<= 64 KiB
    /// total, <= 16 files, zero subdirectories) are permitted. Any other entry
    /// or non-empty metadata directory is recorded in `unexpectedEntries`, and
    /// `contentDigest` hashes every observed entry and metadata attribute so
    /// mid-review changes are detected at execution time.
    func inspectBareStubRoot(limit: Int = 64) throws -> BareStubRootInspection {
      let names = try listDirectoryEntries(at: root, limit: limit)
      var unexpected = [String]()
      var fingerprintLines = [String]()

      for name in names {
        var entryStat = stat()
        guard fstatat(root, name, &entryStat, AT_SYMLINK_NOFOLLOW) == 0 else {
          throw RemovalFailure(message: "A checked volume entry couldn’t be inspected.")
        }
        let kind = entryStat.st_mode & S_IFMT
        if name == ".fseventsd" {
          guard kind == S_IFDIR else {
            unexpected.append(name)
            fingerprintLines.append("unexpected:\(name):mode=\(kind)")
            continue
          }
          let subFD = openat(root, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
          guard subFD >= 0 else {
            throw RemovalFailure(
              message: "A checked volume’s .fseventsd directory couldn’t be opened.")
          }
          defer { close(subFD) }
          var subStat = stat()
          guard fstat(subFD, &subStat) == 0, subStat.st_dev == device else {
            throw RemovalFailure(
              message: "A checked volume’s .fseventsd directory left the volume.")
          }
          let children = try listDirectoryEntries(at: subFD, limit: 17)
          if children.count > 16 {
            unexpected.append(".fseventsd/*")
            fingerprintLines.append("fseventsd:too-many:\(children.count)")
            continue
          }
          var totalBytes: Int64 = 0
          var childSummary = [String]()
          for child in children {
            var childStat = stat()
            guard fstatat(subFD, child, &childStat, AT_SYMLINK_NOFOLLOW) == 0 else {
              throw RemovalFailure(
                message: "A checked volume’s .fseventsd entry couldn’t be inspected.")
            }
            let isAllowedName =
              child == "fseventsd-uuid"
              || child.range(of: #"\A[0-9a-fA-F]{16}\z"#, options: .regularExpression) != nil
            guard (childStat.st_mode & S_IFMT) == S_IFREG,
              isAllowedName,
              childStat.st_size >= 0
            else {
              unexpected.append(".fseventsd/\(child)")
              childSummary.append("bad:\(child)")
              continue
            }
            let fileFD = openat(subFD, child, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fileFD >= 0 else {
              throw RemovalFailure(
                message: "A checked volume’s .fseventsd entry couldn’t be read.")
            }
            defer { close(fileFD) }
            var openedStat = stat()
            guard fstat(fileFD, &openedStat) == 0,
              (openedStat.st_mode & S_IFMT) == S_IFREG,
              openedStat.st_dev == device,
              openedStat.st_ino == childStat.st_ino,
              openedStat.st_size >= 0
            else {
              unexpected.append(".fseventsd/\(child)")
              childSummary.append("bad:\(child)")
              continue
            }
            let remaining = Int64(64 * 1024) - totalBytes
            if openedStat.st_size > remaining {
              unexpected.append(".fseventsd/\(child)")
              childSummary.append("oversize:\(child):\(openedStat.st_size)")
              continue
            }
            var fileBytes = Data()
            var buffer = [UInt8](repeating: 0, count: 8192)
            var overflowed = false
            while true {
              let count = Darwin.read(fileFD, &buffer, buffer.count)
              if count > 0 {
                if Int64(fileBytes.count) + Int64(count) > remaining {
                  overflowed = true
                  break
                }
                fileBytes.append(contentsOf: buffer.prefix(count))
              } else if count == 0 {
                break
              } else if errno == EINTR {
                continue
              } else {
                throw RemovalFailure(
                  message: "A checked volume’s .fseventsd entry couldn’t be read.")
              }
            }
            guard !overflowed else {
              unexpected.append(".fseventsd/\(child)")
              childSummary.append("oversize:\(child)")
              continue
            }
            totalBytes += Int64(fileBytes.count)
            let fileDigest = SHA256Digest(hashing: fileBytes)
            childSummary.append("\(child):sz=\(fileBytes.count):sha256=\(fileDigest.rawValue)")
          }
          fingerprintLines.append("fseventsd:[\(childSummary.joined(separator: ","))]")
        } else if RemovalBareStubEvidence.emptyOnlyMetadataDirectories.contains(name) {
          guard kind == S_IFDIR else {
            unexpected.append(name)
            fingerprintLines.append("unexpected:\(name):mode=\(kind)")
            continue
          }
          let subFD = openat(root, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
          guard subFD >= 0 else {
            throw RemovalFailure(message: "A checked volume directory couldn’t be opened.")
          }
          defer { close(subFD) }
          var subStat = stat()
          guard fstat(subFD, &subStat) == 0, subStat.st_dev == device else {
            throw RemovalFailure(message: "A checked volume directory left the volume.")
          }
          let children = try listDirectoryEntries(at: subFD, limit: 1)
          if let first = children.first {
            unexpected.append("\(name)/\(first)")
            fingerprintLines.append("nonempty-meta:\(name):\(first)")
          } else {
            fingerprintLines.append("empty-meta:\(name)")
          }
        } else {
          unexpected.append(name)
          fingerprintLines.append("unexpected:\(name):mode=\(kind):sz=\(entryStat.st_size)")
        }
      }

      let canonical = Data(fingerprintLines.sorted().joined(separator: "\n").utf8)
      return BareStubRootInspection(
        unexpectedEntries: unexpected.sorted(),
        contentDigest: SHA256Digest(hashing: canonical)
      )
    }

    private func listDirectoryEntries(at directoryFD: Int32, limit: Int) throws -> [String] {
      let listing = openat(directoryFD, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard listing >= 0 else {
        throw RemovalFailure(message: "A checked volume couldn’t be listed.")
      }
      var info = stat()
      guard fstat(listing, &info) == 0, info.st_dev == device,
        let stream = fdopendir(listing)
      else {
        close(listing)
        throw RemovalFailure(message: "A checked volume couldn’t be listed.")
      }
      defer { closedir(stream) }
      var entries = [String]()
      while true {
        errno = 0
        guard let entry = readdir(stream) else {
          if errno != 0 {
            throw RemovalFailure(message: "A checked volume couldn’t be listed.")
          }
          break
        }
        let name = withUnsafeBytes(of: entry.pointee.d_name) {
          String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
        }
        if name == "." || name == ".." { continue }
        entries.append(name)
        if entries.count > limit {
          return entries.sorted()
        }
      }
      return entries.sorted()
    }

    func exists(_ components: [String]) throws -> Bool {
      guard !components.isEmpty else { return false }
      let path = components.joined(separator: "/")
      var directory = dup(root)
      guard directory >= 0 else { throw Self.failure(path) }
      defer { close(directory) }
      for (index, component) in components.enumerated() {
        let last = index == components.count - 1
        if last {
          var info = stat()
          if fstatat(directory, component, &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
          if errno == ENOENT { return false }
          throw Self.failure(path)
        }
        let next = openat(directory, component, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_DIRECTORY)
        if next < 0 {
          if errno == ENOENT { return false }
          throw Self.failure(path)
        }
        var info = stat()
        guard fstat(next, &info) == 0, info.st_dev == device,
          (info.st_mode & S_IFMT) == S_IFDIR
        else {
          close(next)
          throw Self.failure(path)
        }
        close(directory)
        directory = next
      }
      return false
    }

    func read(_ components: [String], limit: Int) throws -> Data? {
      let path = components.joined(separator: "/")
      var directory = dup(root)
      guard directory >= 0 else { throw Self.failure(path) }
      defer { close(directory) }
      for (index, component) in components.enumerated() {
        let last = index == components.count - 1
        let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | (last ? O_NONBLOCK : O_DIRECTORY)
        let next = openat(directory, component, flags)
        if next < 0 {
          if errno == ENOENT { return nil }
          throw Self.failure(path)
        }
        var info = stat()
        guard fstat(next, &info) == 0, info.st_dev == device,
          (info.st_mode & S_IFMT) == (last ? S_IFREG : S_IFDIR)
        else {
          close(next)
          throw Self.failure(path)
        }
        if !last {
          close(directory)
          directory = next
          continue
        }
        defer { close(next) }
        guard info.st_size >= 0, info.st_size <= off_t(limit) else { throw Self.failure(path) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        while true {
          let count = Darwin.read(next, &buffer, buffer.count)
          guard count >= 0 else { throw Self.failure(path) }
          if count == 0 { break }
          data.append(buffer, count: count)
          guard data.count <= limit else { throw Self.failure(path) }
        }
        return data
      }
      return nil
    }

    private static func failure(_ path: String) -> RemovalFailure {
      RemovalFailure(message: "\(path) couldn’t be read safely.")
    }

    private static func text<T>(_ value: inout T) -> String {
      withUnsafeBytes(of: &value) { bytes in
        String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
      }
    }
  }

  /// Where boot-volume and alt-boot-volume point: "<APFS type GUID>:<partition
  /// GUID, first three fields byte-swapped>:<volume group UUID>".
  struct RemovalBootTarget: Equatable, Sendable {
    let store: String
    let group: String

    init(store: String, group: String) {
      self.store = store
      self.group = group
    }

    init?(nvram value: String) {
      let fields = value.split(separator: ":", omittingEmptySubsequences: false)
      guard fields.count == 3, fields[0].uppercased() == "EF57347C-0000-AA11-AA11-00306543ECAC",
        let stored = UUID(uuidString: String(fields[1])),
        let group = UUID(uuidString: String(fields[2]))
      else { return nil }
      let b = stored.uuid
      store =
        UUID(
          uuid: (
            b.3, b.2, b.1, b.0, b.5, b.4, b.7, b.6, b.8, b.9, b.10, b.11, b.12, b.13, b.14, b.15
          )
        ).uuidString
      self.group = group.uuidString
    }
  }

  func requireRemovalAdministrator(_ authorization: MachineOwnerAuthorization) throws {
    let node = try ODNode(session: ODSession.default(), type: UInt32(kODNodeTypeLocalNodes))
    let user = try node.record(
      withRecordType: kODRecordTypeUsers, name: authorization.username, attributes: nil)
    let admin = try node.record(withRecordType: kODRecordTypeGroups, name: "admin", attributes: nil)
    do { try admin.isMemberRecord(user) } catch {
      throw RemovalFailure(message: "Use a macOS administrator account to remove Omarchy.")
    }
  }
#endif
