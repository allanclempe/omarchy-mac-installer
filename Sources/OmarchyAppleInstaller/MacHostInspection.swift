#if os(macOS)
  import CoreFoundation
  import Darwin
  import Foundation

  public struct AppleSiliconHostInspection: Equatable, Sendable {
    public let identity: AppleMacIdentity
    public let eligibility: AppleSiliconInstallEligibility
    public let macOSVersion: String
    public let powerSource: MacPowerSource
    public let fileVaultEnabled: Bool
    public let storage: APFSStorageInspection
  }

  public struct AppleMacIdentity: Equatable, Sendable {
    public let model: String
    public let chip: String
    public let deviceIdentifier: String
  }

  public enum AppleSiliconInstallEligibility: Equatable, Sendable {
    case requiresSignedCatalog
    case blocked(reason: String)
  }

  public enum MacPowerSource: String, Equatable, Sendable {
    case ac = "AC Power"
    case battery = "Battery Power"
  }

  public struct APFSStorageInspection: Equatable, Sendable {
    public let containerIdentifier: String
    public let physicalStoreIdentifier: String
    public let isInternal: Bool
    public let containerSizeBytes: UInt64
    public let containerFreeBytes: UInt64
    public let minimumPreferredSizeBytes: UInt64
    public let physicalStoreSizeBytes: UInt64
    public let containerCeilingBytes: UInt64

    public init(
      containerIdentifier: String,
      physicalStoreIdentifier: String,
      isInternal: Bool,
      containerSizeBytes: UInt64,
      containerFreeBytes: UInt64,
      minimumPreferredSizeBytes: UInt64,
      physicalStoreSizeBytes: UInt64? = nil,
      containerCeilingBytes: UInt64? = nil
    ) {
      self.containerIdentifier = containerIdentifier
      self.physicalStoreIdentifier = physicalStoreIdentifier
      self.isInternal = isInternal
      self.containerSizeBytes = containerSizeBytes
      self.containerFreeBytes = containerFreeBytes
      self.minimumPreferredSizeBytes = minimumPreferredSizeBytes
      self.physicalStoreSizeBytes = physicalStoreSizeBytes ?? containerSizeBytes
      self.containerCeilingBytes = containerCeilingBytes ?? containerSizeBytes
    }

    public var shrinkableBytes: UInt64 {
      containerSizeBytes > minimumPreferredSizeBytes
        ? containerSizeBytes - minimumPreferredSizeBytes : 0
    }

    public var trappedContainerBytes: UInt64 {
      physicalStoreSizeBytes > containerCeilingBytes
        ? physicalStoreSizeBytes - containerCeilingBytes : 0
    }
  }

  /// Partition topology between the macOS APFS physical store and Apple Recovery.
  public enum MacOSTrappedTopology: Equatable, Sendable {
    /// Standard `[Apple_APFS_ISC, macOS, Apple_APFS_Recovery]` frame with
    /// `trailingFreeBytes` unallocated directly after macOS before Apple Recovery.
    case directToRecovery(trailingFreeBytes: UInt64)
    /// One or more partitions sit strictly between macOS and Apple Recovery.
    case middlePartitionsPresent
    /// The partition list parsed cleanly, but the disk frame does not match
    /// `[Apple_APFS_ISC, macOS, Apple_APFS_Recovery]` (for example an extra
    /// partition after Apple Recovery or missing ISC/Recovery frame).
    case unexpectedLayout
    /// The partition list or partition offsets could not be read.
    case unreadable
  }

  public enum AppleSiliconHostInspectionError: Error, Equatable, Sendable {
    case hardwarePropertyUnavailable(String)
    case invalidHardwareProperty(String)
    case commandFailed(String, Int32)
    case commandTimedOut(String, TimeInterval)
    case invalidCommandResponse(String)
    case unsafeContainerIdentifier(String)
    case unsupportedStorage(String)
  }

  public struct AppleSiliconHostInspector: Sendable {
    private let hardware: any HardwarePropertyReading
    private let commands: any ReadOnlyMacCommandRunning
    private let operatingSystem: any OperatingSystemVersionReading

    public init() {
      hardware = SysctlHardwarePropertyReader()
      commands = FoundationReadOnlyMacCommandRunner()
      operatingSystem = ProcessInfoOperatingSystemVersionReader()
    }

    init(
      hardware: any HardwarePropertyReading,
      commands: any ReadOnlyMacCommandRunning,
      operatingSystem: any OperatingSystemVersionReading
    ) {
      self.hardware = hardware
      self.commands = commands
      self.operatingSystem = operatingSystem
    }

    public func inspect() throws -> AppleSiliconHostInspection {
      let identity = try inspectIdentity()
      let storage = try ReadOnlyStorageProbe(commands: commands).inspect()
      let powerSource = try readPowerSource()
      let eligibility: AppleSiliconInstallEligibility

      // No model is refused here: the engine's chip and board tables and the
      // signed catalog decide which Macs install.
      if !storage.isInternal {
        eligibility = .blocked(
          reason: "Start this installer from macOS on your Mac’s internal storage."
        )
      } else {
        eligibility = .requiresSignedCatalog
      }

      return AppleSiliconHostInspection(
        identity: identity,
        eligibility: eligibility,
        macOSVersion: operatingSystem.versionString(),
        powerSource: powerSource,
        fileVaultEnabled: storage.fileVaultEnabled,
        storage: storage.inspection
      )
    }

    /// Inspects the partition topology between the macOS physical store and
    /// Apple Recovery on the internal physical disk, including any unallocated
    /// trailing gap directly after macOS when the three-partition
    /// `[Apple_APFS_ISC, macOS, Apple_APFS_Recovery]` frame holds.
    public func trappedTopology(physicalStoreIdentifier: String) -> MacOSTrappedTopology {
      guard let data = try? commands.run(.internalPhysicalDisks),
        let list = try? PropertyListSerialization.propertyList(
          from: data, options: [], format: nil
        ) as? [String: Any],
        let disks = list["AllDisksAndPartitions"] as? [[String: Any]]
      else {
        return .unreadable
      }
      let matchingDisks = disks.filter { disk in
        guard let partitions = disk["Partitions"] as? [[String: Any]] else { return false }
        return partitions.contains {
          ($0["DeviceIdentifier"] as? String) == physicalStoreIdentifier
        }
      }
      guard matchingDisks.count == 1,
        let partitions = matchingDisks[0]["Partitions"] as? [[String: Any]]
      else {
        return .unreadable
      }
      guard
        let macOSIndex = partitions.firstIndex(where: {
          ($0["DeviceIdentifier"] as? String) == physicalStoreIdentifier
            && ($0["Content"] as? String) == "Apple_APFS"
        }),
        let recoveryIndex = partitions.lastIndex(where: {
          ($0["Content"] as? String) == "Apple_APFS_Recovery"
        })
      else {
        return .unexpectedLayout
      }
      if recoveryIndex > macOSIndex + 1 {
        return .middlePartitionsPresent
      }
      guard partitions.count == 3,
        macOSIndex == 1,
        recoveryIndex == 2,
        (partitions[0]["Content"] as? String) == "Apple_APFS_ISC"
      else {
        return .unexpectedLayout
      }
      guard let recoveryIdentifier = partitions[2]["DeviceIdentifier"] as? String,
        let macOSID = APFSVolumeIdentifier(physicalStoreIdentifier),
        let recoveryID = APFSVolumeIdentifier(recoveryIdentifier),
        let macOSInfo = partitionInfo(for: macOSID),
        let recoveryInfo = partitionInfo(for: recoveryID),
        let macOSOffset = nonBooleanUInt64(macOSInfo["PartitionMapPartitionOffset"]),
        let macOSSize = nonBooleanUInt64(macOSInfo["Size"]),
        let recoveryOffset = nonBooleanUInt64(recoveryInfo["PartitionMapPartitionOffset"]),
        macOSSize <= UInt64.max - macOSOffset,
        recoveryOffset >= macOSOffset + macOSSize
      else {
        return .unreadable
      }
      return .directToRecovery(trailingFreeBytes: recoveryOffset - (macOSOffset + macOSSize))
    }

    private func partitionInfo(for identifier: APFSVolumeIdentifier) -> [String: Any]? {
      guard let data = try? commands.run(.physicalStoreInfo(identifier)) else {
        return nil
      }
      return try? PropertyListSerialization.propertyList(
        from: data, options: [], format: nil
      ) as? [String: Any]
    }

    private func nonBooleanUInt64(_ raw: Any?) -> UInt64? {
      guard let number = raw as? NSNumber,
        CFGetTypeID(number) != CFBooleanGetTypeID()
      else { return nil }
      let signed = number.int64Value
      return signed >= 0 ? UInt64(signed) : nil
    }

    private func inspectIdentity() throws -> AppleMacIdentity {
      let model = try nonemptyHardwareProperty("hw.model")
      let chip = try nonemptyHardwareProperty("machdep.cpu.brand_string")
      let rawTarget = try nonemptyHardwareProperty("hw.targettype").lowercased()
      let target =
        rawTarget.hasPrefix("apple,")
        ? String(rawTarget.dropFirst(6))
        : rawTarget

      guard !target.isEmpty,
        target.utf8.allSatisfy({ byte in
          (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 122)
        })
      else {
        throw AppleSiliconHostInspectionError.invalidHardwareProperty(
          "hw.targettype"
        )
      }

      return AppleMacIdentity(
        model: model,
        chip: chip,
        deviceIdentifier: "apple,\(target)"
      )
    }

    private func nonemptyHardwareProperty(_ name: String) throws -> String {
      let value = try hardware.string(named: name).trimmingCharacters(
        in: .whitespacesAndNewlines
      )
      guard !value.isEmpty else {
        throw AppleSiliconHostInspectionError.invalidHardwareProperty(name)
      }
      return value
    }

    private func readPowerSource() throws -> MacPowerSource {
      let output = String(
        decoding: try commands.run(.powerSource),
        as: UTF8.self
      )
      if output.contains("'AC Power'") {
        return .ac
      }
      if output.contains("'Battery Power'") {
        return .battery
      }
      throw AppleSiliconHostInspectionError.invalidCommandResponse("pmset-power")
    }
  }

  protocol HardwarePropertyReading: Sendable {
    func string(named name: String) throws -> String
  }

  struct SysctlHardwarePropertyReader: HardwarePropertyReading {
    func string(named name: String) throws -> String {
      var byteCount = 0
      guard sysctlbyname(name, nil, &byteCount, nil, 0) == 0,
        byteCount > 1
      else {
        throw AppleSiliconHostInspectionError.hardwarePropertyUnavailable(name)
      }

      var bytes = [CChar](repeating: 0, count: byteCount)
      guard sysctlbyname(name, &bytes, &byteCount, nil, 0) == 0 else {
        throw AppleSiliconHostInspectionError.hardwarePropertyUnavailable(name)
      }

      return String(
        decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) },
        as: UTF8.self
      )
    }
  }

  protocol OperatingSystemVersionReading: Sendable {
    func versionString() -> String
  }

  struct ProcessInfoOperatingSystemVersionReader: OperatingSystemVersionReading {
    func versionString() -> String {
      ProcessInfo.processInfo.operatingSystemVersionString
    }
  }

  /// Diagnoses resize failures without changing snapshots or allocation limits.
  public struct APFSSnapshotInspector: Sendable {
    private let commands: any ReadOnlyMacCommandRunning

    public init() {
      commands = FoundationReadOnlyMacCommandRunner()
    }

    init(commands: any ReadOnlyMacCommandRunning) {
      self.commands = commands
    }

    public func constraint(in storage: APFSStorageInspection) -> APFSSnapshotConstraint? {
      guard storage.isInternal,
        let container = APFSContainerIdentifier(storage.containerIdentifier),
        let listing = dictionary(for: .apfsVolumes(container)),
        let containers = listing["Containers"] as? [[String: Any]],
        let current = containers.first(where: {
          $0["ContainerReference"] as? String == container.rawValue
        }),
        let volumes = current["Volumes"] as? [[String: Any]]
      else {
        return nil
      }

      var constraint: APFSSnapshotConstraint?
      for volume in volumes {
        guard let name = volume["DeviceIdentifier"] as? String,
          let identifier = APFSVolumeIdentifier(name),
          let listing = dictionary(for: .apfsSnapshots(identifier)),
          let snapshots = listing["Snapshots"] as? [[String: Any]]
        else {
          // An unmounted or locked volume must not hide evidence from other volumes.
          continue
        }
        for snapshot in snapshots {
          guard let limiting = snapshot["LimitingContainerShrink"] as? NSNumber,
            CFGetTypeID(limiting) == CFBooleanGetTypeID(),
            limiting.boolValue
          else {
            continue
          }
          if let name = snapshot["SnapshotName"] as? String,
            name.hasPrefix("com.apple.TimeMachine."),
            name.hasSuffix(".local")
          {
            return .timeMachine
          }
          constraint = .other
        }
      }
      return constraint
    }

    private func dictionary(for command: ReadOnlyMacCommand) -> [String: Any]? {
      guard let data = try? commands.run(command) else {
        return nil
      }
      return try? PropertyListSerialization.propertyList(
        from: data, options: [], format: nil
      ) as? [String: Any]
    }
  }

  enum ReadOnlyMacCommand: Equatable, Sendable {
    case rootDiskInfo
    case physicalStoreInfo(APFSVolumeIdentifier)
    case internalPhysicalDisks
    case apfsResizeLimits(APFSContainerIdentifier)
    case apfsVolumes(APFSContainerIdentifier)
    case apfsSnapshots(APFSVolumeIdentifier)
    case powerSource

    var executableURL: URL {
      switch self {
      case .rootDiskInfo, .physicalStoreInfo, .internalPhysicalDisks, .apfsResizeLimits,
        .apfsVolumes, .apfsSnapshots:
        URL(fileURLWithPath: "/usr/sbin/diskutil")
      case .powerSource:
        URL(fileURLWithPath: "/usr/bin/pmset")
      }
    }

    var arguments: [String] {
      switch self {
      case .rootDiskInfo:
        ["info", "-plist", "/"]
      case .physicalStoreInfo(let store):
        ["info", "-plist", store.rawValue]
      case .internalPhysicalDisks:
        ["list", "-plist", "internal", "physical"]
      case .apfsResizeLimits(let container):
        ["apfs", "resizeContainer", container.rawValue, "limits", "-plist"]
      case .apfsVolumes(let container):
        ["apfs", "list", container.rawValue, "-plist"]
      case .apfsSnapshots(let volume):
        ["apfs", "listSnapshots", volume.rawValue, "-plist"]
      case .powerSource:
        ["-g", "batt"]
      }
    }

    var auditName: String {
      switch self {
      case .rootDiskInfo:
        "diskutil-info-root"
      case .physicalStoreInfo:
        "diskutil-info-physical-store"
      case .internalPhysicalDisks:
        "diskutil-list-internal-physical"
      case .apfsResizeLimits:
        "diskutil-apfs-resize-limits"
      case .apfsVolumes:
        "diskutil-apfs-list"
      case .apfsSnapshots:
        "diskutil-apfs-list-snapshots"
      case .powerSource:
        "pmset-power"
      }
    }
  }

  struct APFSContainerIdentifier: Equatable, Sendable {
    let rawValue: String

    init?(_ rawValue: String) {
      guard rawValue.hasPrefix("disk") else {
        return nil
      }
      let suffix = rawValue.dropFirst(4)
      guard !suffix.isEmpty, suffix.allSatisfy(\.isNumber) else {
        return nil
      }
      self.rawValue = rawValue
    }
  }

  struct APFSVolumeIdentifier: Equatable, Sendable {
    let rawValue: String

    init?(_ rawValue: String) {
      guard rawValue.hasPrefix("disk"),
        let separator = rawValue.lastIndex(of: "s"),
        separator > rawValue.index(rawValue.startIndex, offsetBy: 4)
      else {
        return nil
      }
      let disk = rawValue[rawValue.index(rawValue.startIndex, offsetBy: 4)..<separator]
      let partition = rawValue[rawValue.index(after: separator)...]
      guard !disk.isEmpty, !partition.isEmpty,
        disk.allSatisfy({ $0.isASCII && $0.isNumber }),
        partition.allSatisfy({ $0.isASCII && $0.isNumber })
      else {
        return nil
      }
      self.rawValue = rawValue
    }
  }

  protocol ReadOnlyMacCommandRunning: Sendable {
    func run(_ command: ReadOnlyMacCommand) throws -> Data
  }

  struct FoundationReadOnlyMacCommandRunner: ReadOnlyMacCommandRunning {
    static let defaultTimeout: TimeInterval = 120

    let timeout: TimeInterval

    init(timeout: TimeInterval = defaultTimeout) {
      self.timeout = timeout
    }

    func run(_ command: ReadOnlyMacCommand) throws -> Data {
      try runExecutable(
        command.executableURL.path,
        arguments: command.arguments,
        auditName: command.auditName
      )
    }

    func runExecutable(
      _ executablePath: String,
      arguments: [String],
      auditName: String
    ) throws -> Data {
      do {
        return try BoundedProcessRunner.run(
          executable: executablePath,
          arguments: arguments,
          timeout: timeout
        )
      } catch BoundedProcessError.timedOut(let limit) {
        throw AppleSiliconHostInspectionError.commandTimedOut(auditName, limit)
      } catch BoundedProcessError.nonZeroExit(let status, _) {
        throw AppleSiliconHostInspectionError.commandFailed(auditName, status)
      } catch {
        throw AppleSiliconHostInspectionError.invalidCommandResponse(auditName)
      }
    }
  }

  private struct ReadOnlyStorageProbe: Sendable {
    let commands: any ReadOnlyMacCommandRunning

    func inspect() throws -> (
      inspection: APFSStorageInspection,
      fileVaultEnabled: Bool,
      isInternal: Bool
    ) {
      let root = try propertyList(
        try commands.run(.rootDiskInfo),
        command: "diskutil-info-root"
      )
      let containerName = try string("APFSContainerReference", in: root)
      guard let container = APFSContainerIdentifier(containerName) else {
        throw AppleSiliconHostInspectionError.unsafeContainerIdentifier(
          containerName
        )
      }
      guard let stores = root["APFSPhysicalStores"] as? [[String: Any]],
        stores.count == 1,
        let physicalStore = stores[0]["APFSPhysicalStore"] as? String,
        let physicalStoreID = APFSVolumeIdentifier(physicalStore)
      else {
        throw AppleSiliconHostInspectionError.invalidCommandResponse(
          "diskutil-info-root.APFSPhysicalStores"
        )
      }

      let limits = try propertyList(
        try commands.run(.apfsResizeLimits(container)),
        command: "diskutil-apfs-resize-limits"
      )
      let apfsList = try propertyList(
        try commands.run(.apfsVolumes(container)),
        command: "diskutil-apfs-list"
      )
      guard let listedContainers = apfsList["Containers"] as? [[String: Any]],
        let matchingContainer = listedContainers.first(where: {
          ($0["ContainerReference"] as? String) == container.rawValue
        })
      else {
        throw AppleSiliconHostInspectionError.invalidCommandResponse(
          "diskutil-apfs-list.Containers"
        )
      }
      let containerCeiling = try unsignedInteger("CapacityCeiling", in: matchingContainer)

      let physicalStoreInfo = try propertyList(
        try commands.run(.physicalStoreInfo(physicalStoreID)),
        command: "diskutil-info-physical-store"
      )
      let physicalStoreSize = try unsignedInteger("Size", in: physicalStoreInfo)

      let size = try unsignedInteger("APFSContainerSize", in: root)
      let free = try unsignedInteger("APFSContainerFree", in: root)
      let minimum = try unsignedInteger("MinimumSizePreferred", in: limits)
      let isInternal = try boolean("Internal", in: root)
      let fileVault = try boolean("FileVault", in: root)

      let isTrapped = physicalStoreSize > containerCeiling
      let maxAllowedMinimum = isTrapped ? max(size, physicalStoreSize) : size
      guard size > 0, containerCeiling > 0, physicalStoreSize > 0,
        physicalStoreSize >= containerCeiling,
        free <= size, minimum <= maxAllowedMinimum
      else {
        throw AppleSiliconHostInspectionError.unsupportedStorage(
          "invalid-apfs-size-relationship"
        )
      }

      return (
        inspection: APFSStorageInspection(
          containerIdentifier: container.rawValue,
          physicalStoreIdentifier: physicalStore,
          isInternal: isInternal,
          containerSizeBytes: size,
          containerFreeBytes: free,
          minimumPreferredSizeBytes: minimum,
          physicalStoreSizeBytes: physicalStoreSize,
          containerCeilingBytes: containerCeiling
        ),
        fileVaultEnabled: fileVault,
        isInternal: isInternal
      )
    }

    private func propertyList(
      _ data: Data,
      command: String
    ) throws -> [String: Any] {
      guard
        let value = try? PropertyListSerialization.propertyList(
          from: data,
          options: [],
          format: nil
        ) as? [String: Any]
      else {
        throw AppleSiliconHostInspectionError.invalidCommandResponse(command)
      }
      return value
    }

    private func string(
      _ key: String,
      in values: [String: Any]
    ) throws -> String {
      guard let value = values[key] as? String else {
        throw AppleSiliconHostInspectionError.invalidCommandResponse(
          "diskutil.\(key)"
        )
      }
      return value
    }

    private func unsignedInteger(
      _ key: String,
      in values: [String: Any]
    ) throws -> UInt64 {
      guard let value = values[key] as? NSNumber,
        CFGetTypeID(value) != CFBooleanGetTypeID(),
        value.int64Value >= 0
      else {
        throw AppleSiliconHostInspectionError.invalidCommandResponse(
          "diskutil.\(key)"
        )
      }
      return value.uint64Value
    }

    private func boolean(
      _ key: String,
      in values: [String: Any]
    ) throws -> Bool {
      guard let value = values[key] as? NSNumber else {
        throw AppleSiliconHostInspectionError.invalidCommandResponse(
          "diskutil.\(key)"
        )
      }
      return value.boolValue
    }

  }
#endif
