#if os(macOS)
  import Foundation

  public enum OmarchyRemovalKind: String, Codable, Equatable, Sendable {
    /// A startup container, its EFI partition and its Linux partitions.
    case installation
    /// No installation left; only unallocated space directly after macOS.
    case freeSpace
  }

  public struct OmarchyRemovalItem: Codable, Equatable, Sendable {
    public let title: String
    public let detail: String
    public let bytes: UInt64
    public init(title: String, detail: String, bytes: UInt64) {
      self.title = title
      self.detail = detail
      self.bytes = bytes
    }
  }

  /// The helper owns the disk plan. The client can only return this expiring ticket.
  public struct OmarchyRemovalTicket: Codable, Equatable, Sendable {
    public let id: UUID
    public let kind: OmarchyRemovalKind
    public let reclaimBytes: UInt64
    public let macOSBytesAfter: UInt64
    public let deletions: [OmarchyRemovalItem]
    public let kept: [OmarchyRemovalItem]
    public let notes: [String]
    /// Done before anything is deleted: macOS becomes the startup disk.
    public let startupDisk: OmarchyRemovalItem?
    /// True only when the helper verified positive Omarchy provenance on the
    /// ESP or startup container; nil for older helpers or generic Asahi installs.
    public let verifiedOmarchy: Bool?
    public init(
      id: UUID, kind: OmarchyRemovalKind = .installation, reclaimBytes: UInt64,
      macOSBytesAfter: UInt64, deletions: [OmarchyRemovalItem] = [],
      kept: [OmarchyRemovalItem] = [], notes: [String] = [],
      startupDisk: OmarchyRemovalItem? = nil,
      verifiedOmarchy: Bool? = nil
    ) {
      self.id = id
      self.kind = kind
      self.reclaimBytes = reclaimBytes
      self.macOSBytesAfter = macOSBytesAfter
      self.deletions = deletions
      self.kept = kept
      self.notes = notes
      self.startupDisk = startupDisk
      self.verifiedOmarchy = verifiedOmarchy
    }
    /// A helper older than the app sends tickets without the plan fields.
    public init(from decoder: any Decoder) throws {
      let values = try decoder.container(keyedBy: CodingKeys.self)
      id = try values.decode(UUID.self, forKey: .id)
      kind = try values.decodeIfPresent(OmarchyRemovalKind.self, forKey: .kind) ?? .installation
      reclaimBytes = try values.decode(UInt64.self, forKey: .reclaimBytes)
      macOSBytesAfter = try values.decode(UInt64.self, forKey: .macOSBytesAfter)
      deletions = try values.decodeIfPresent([OmarchyRemovalItem].self, forKey: .deletions) ?? []
      kept = try values.decodeIfPresent([OmarchyRemovalItem].self, forKey: .kept) ?? []
      notes = try values.decodeIfPresent([String].self, forKey: .notes) ?? []
      startupDisk = try values.decodeIfPresent(OmarchyRemovalItem.self, forKey: .startupDisk)
      verifiedOmarchy = try values.decodeIfPresent(Bool.self, forKey: .verifiedOmarchy)
    }
    public var confirmation: String {
      kind == .freeSpace ? Self.freeSpaceConfirmation : Self.confirmation
    }
    public static let confirmation = "delete omarchy installation and data"
    public static let freeSpaceConfirmation = "return free space to macos"
  }

  public struct OmarchyRemovalReply: Codable, Sendable {
    public let ticket: OmarchyRemovalTicket?
    public let completed: Bool
    public let requiresReview: Bool
    public let message: String
    public init(
      ticket: OmarchyRemovalTicket? = nil, completed: Bool = false, requiresReview: Bool = false,
      message: String
    ) {
      self.ticket = ticket
      self.completed = completed
      self.requiresReview = requiresReview
      self.message = message
    }
  }

  /// What a kept helper's records say about a removal, for an app whose
  /// removal reply was lost. Only the helper can tell that a removal both
  /// completed and set aside the install journals of the installation it
  /// removed; the disk alone shows neither.
  public enum RemovalFinalization: String, Codable, Equatable, Sendable {
    /// Completed, and the earlier installation's journals are set aside:
    /// installing again is safe.
    case finalized
    /// The removal's record stops before it completed. Installing stays
    /// blocked until the record and the disk layout are checked.
    case unfinished
    /// Completed, but the earlier installation's journals couldn't be set
    /// aside yet. Each later request tries again; installing stays blocked
    /// until that works.
    case installRecordUncleared = "install-record-uncleared"
    /// The helper is running a job, perhaps still this removal.
    case busy
    /// No record of this removal, or the helper can't tell.
    case unknown
  }

  struct RemovalFailure: LocalizedError, Sendable {
    let message: String
    /// The message already says what changed, so nothing is appended to it.
    var complete = false
    /// The disk was checked after the failure and is exactly as approved, so
    /// the removal record can go.
    var nothingDeleted = false
    /// Refused by a read-only pre-command safety guard (active resize check,
    /// partition identity, or container UUID/ceiling verification) before
    /// spawning `diskutil`. Distinct from a `diskutil` execution failure.
    var refusedBeforeCommand = false
    var errorDescription: String? { message }
  }

  /// bless didn't make the change. `reason` is its last output line, with
  /// the password removed.
  struct RemovalStartupRefusal: Error, Sendable {
    let reason: String
  }

  struct RemovalPartition: Codable, Equatable, Sendable {
    let identifier: String
    let uuid: String
    let type: String
    let offset: UInt64
    var size: UInt64
    let name: String
    var end: UInt64 { offset + size }
    // BSD identifiers can change after deleting another partition. Identity cannot.
    static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.uuid == rhs.uuid && lhs.type == rhs.type && lhs.offset == rhs.offset
        && lhs.size == rhs.size && lhs.name == rhs.name
    }
  }

  struct RemovalVolume: Codable, Equatable, Sendable {
    let uuid: String
    let name: String
    let roles: [String]
    let group: String?
    let identifier: String
    init(uuid: String, name: String, roles: [String], group: String? = nil, identifier: String = "")
    {
      self.uuid = uuid
      self.name = name
      self.roles = roles
      self.group = group
      self.identifier = identifier
    }
    static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.uuid == rhs.uuid && lhs.name == rhs.name && lhs.roles == rhs.roles
        && lhs.group == rhs.group
    }
  }

  struct RemovalContainer: Codable, Equatable, Sendable {
    let uuid: String
    let storeUUID: String
    let volumes: [RemovalVolume]
  }

  struct RemovalSnapshot: Codable, Equatable, Sendable {
    let disk: String
    let devicePath: String
    let diskSize: UInt64
    let macOSStoreUUID: String
    let macOSContainerUUID: String
    var partitions: [RemovalPartition]
    var containers: [RemovalContainer]
    /// APFS `CapacityCeiling` for the running macOS container, stored outside
    /// `RemovalContainer` so `validate(..., expanded: true)` container equality
    /// never breaks when `growContainer` increases `CapacityCeiling`.
    var macOSContainerCeiling: UInt64?
    /// APFS `CapacityFree` for the running macOS container, used to size a
    /// trapped-space Step 1 notch below Apple `storagekitd`'s `-69605` free-space
    /// check (never compared in `validate(.unchanged)` because live free space
    /// fluctuates on a running boot volume).
    var macOSContainerFree: UInt64?

    init(
      disk: String,
      devicePath: String,
      diskSize: UInt64,
      macOSStoreUUID: String,
      macOSContainerUUID: String,
      partitions: [RemovalPartition],
      containers: [RemovalContainer],
      macOSContainerCeiling: UInt64? = nil,
      macOSContainerFree: UInt64? = nil
    ) {
      self.disk = disk
      self.devicePath = devicePath
      self.diskSize = diskSize
      self.macOSStoreUUID = macOSStoreUUID
      self.macOSContainerUUID = macOSContainerUUID
      self.partitions = partitions
      self.containers = containers
      self.macOSContainerCeiling = macOSContainerCeiling
      self.macOSContainerFree = macOSContainerFree
    }
  }

  /// One installation made by the Asahi installer engine: this app's own
  /// layout, older omarchy-mac installs and plain Asahi installs alike.
  struct RemovalInstallation: Codable, Equatable, Sendable {
    let name: String
    let stub: RemovalPartition
    let system: RemovalVolume
    let esp: RemovalPartition
    let linux: [RemovalPartition]
    var members: [RemovalPartition] { [stub, esp] + linux }

    /// The same partitions and volume with the BSD identifiers they have now.
    func live(in snapshot: RemovalSnapshot) -> RemovalInstallation? {
      func current(_ part: RemovalPartition) -> RemovalPartition? {
        snapshot.partitions.first { $0 == part }
      }
      guard let stub = current(stub), let esp = current(esp),
        let system = snapshot.containers.first(where: { $0.storeUUID == stub.uuid })?.volumes
          .first(where: { $0 == system })
      else { return nil }
      let linux = self.linux.compactMap(current)
      guard linux.count == self.linux.count else { return nil }
      return RemovalInstallation(name: name, stub: stub, system: system, esp: esp, linux: linux)
    }
  }

  /// A single bare APFS startup container (`Omarchy`, one un-roled volume) left
  /// behind when `prepare_target` created the stub and stopped before creating
  /// the ESP or Linux partitions.
  struct RemovalBareStub: Codable, Equatable, Sendable {
    let name: String
    let stub: RemovalPartition
    let volume: RemovalVolume
    var members: [RemovalPartition] { [stub] }

    func live(in snapshot: RemovalSnapshot) -> RemovalBareStub? {
      guard let stub = snapshot.partitions.first(where: { $0 == self.stub }),
        let volume = snapshot.containers.first(where: { $0.storeUUID == stub.uuid })?.volumes
          .first(where: { $0 == self.volume })
      else { return nil }
      return RemovalBareStub(name: name, stub: stub, volume: volume)
    }
  }

  enum RemovalStartup: Codable, Equatable, Sendable {
    case macOS
    case other(String)
    case nextStartupOverride
    case unknown
  }

  struct TrappedSpacePlan: Codable, Equatable, Sendable {
    /// Original APFS `CapacityCeiling` (`0 < initialCeiling < macOS.size`).
    let initialCeiling: UInt64
    /// Set only for two-step notch recovery (`initialCeiling < notchBytes <
    /// macOS.size`, leaving `>= 1 GiB` GPT gap); nil when an adjacent
    /// `>= 1 GiB` free gap already allows a single-step grow.
    let notchBytes: UInt64?
  }

  struct OmarchyRemovalPlan: Codable, Equatable, Sendable {
    let kind: OmarchyRemovalKind
    let snapshot: RemovalSnapshot
    let installation: RemovalInstallation?
    let evidence: RemovalEvidence?
    let bareStub: RemovalBareStub?
    let bareStubEvidence: RemovalBareStubEvidence?
    let members: [RemovalPartition]
    let macOS: RemovalPartition
    let targetMacOSBytes: UInt64
    /// What the Mac started up from at review when that wasn't the running
    /// macOS. Execution sets macOS as the startup disk before deleting.
    let startup: RemovalStartup?
    /// Non-nil whenever the reviewed macOS APFS container had trapped space
    /// (`0 < C < P`), across `.trappedSpace`, `.freeSpace`, and `.installation`.
    let trappedSpace: TrappedSpacePlan?
    /// Non-nil when this `.freeSpace` plan resumes Step 2 of a verified
    /// interrupted tight-notch recovery (`< 1 GiB` gap); revalidated at
    /// confirmation so clearing the checkpoint revokes any outstanding ticket,
    /// and retains a self-installed helper on completion.
    let tightNotchResumeCheckpoint: InterruptedTightNotchCheckpoint?

    /// True whenever the reviewed macOS APFS container had trapped space (`C < P`),
    /// regardless of whether removal is `.trappedSpace`, `.freeSpace`, or `.installation`.
    var requiresTrappedSpaceRebootGate: Bool { trappedSpace != nil }

    /// True when the plan is a trapped-space recovery (2-step notch, mixed
    /// trailing-gap + trapped-ceiling grow, or resumed Step 2 of a verified
    /// interrupted tight-notch recovery) rather than deleting an Omarchy install.
    var isTrappedSpaceRecovery: Bool {
      kind == .freeSpace && (trappedSpace != nil || tightNotchResumeCheckpoint != nil)
    }

    private static func trappedGeometry(
      in snapshot: RemovalSnapshot,
      macOS: RemovalPartition,
      ceiling: UInt64
    ) -> TrappedSpaceGeometry {
      TrappedSpaceGeometry(
        disk: snapshot.disk,
        partitionIdentifier: macOS.identifier,
        partitionOffset: macOS.offset,
        storeUUID: snapshot.macOSStoreUUID,
        containerUUID: snapshot.macOSContainerUUID,
        partitionBytes: macOS.size,
        containerCeilingBytes: ceiling
      )
    }

    /// Read-only. Every check that can refuse happens here, before a ticket exists.
    init(disks: any RemovalDiskOperating) throws {
      // Strictly before disks.snapshot(): never issue diskutil calls while a
      // mutating resize is running (or if the process table cannot be verified).
      guard !disks.hasActiveResizeProcess() else {
        throw RemovalFailure(message: RemovalText.activeResizeRunning)
      }
      let snapshot = try disks.snapshot()
      self.snapshot = snapshot
      // When the live macOS container is healthy (not trapped), clear any stale
      // pre-boot trapped-space observation so an earlier externally repaired
      // incident can never authorize a later same-boot recovery. Also inspect
      // any tight-notch Step 1 checkpoint: preserve it on an exact match or an
      // unreadable I/O error (refusing review instead of erasing proof), and
      // unlink it only on a verified geometry mismatch.
      var verifiedTightNotchResume: InterruptedTightNotchCheckpoint?
      if let liveMacOS = snapshot.partitions.first(where: { $0.uuid == snapshot.macOSStoreUUID }),
        let ceiling = snapshot.macOSContainerCeiling,
        ceiling == liveMacOS.size
      {
        do {
          try disks.clearTrappedObservation()
        } catch {
          throw RemovalFailure(message: RemovalText.rebootStateUnverifiable)
        }
        let sortedParts = snapshot.partitions.sorted { $0.offset < $1.offset }
        let candidateTarget: UInt64 = {
          guard sortedParts.count == 3,
            sortedParts[0].type == "Apple_APFS_ISC",
            sortedParts[1].uuid == liveMacOS.uuid,
            sortedParts[2].type == "Apple_APFS_Recovery",
            sortedParts[2].offset >= liveMacOS.end
          else { return liveMacOS.size }
          return sortedParts[2].offset - liveMacOS.offset
        }()
        switch disks.interruptedTightNotchState(
          macOS: liveMacOS,
          target: candidateTarget,
          in: snapshot
        ) {
        case .matches(let checkpoint):
          verifiedTightNotchResume = checkpoint
        case .unreadable:
          throw RemovalFailure(message: RemovalText.rebootStateUnverifiable)
        case .mismatch:
          do {
            try disks.clearInterruptedTightNotch()
          } catch {
            throw RemovalFailure(message: RemovalText.rebootStateUnverifiable)
          }
        case .absent:
          break
        }
      }
      let recognized = try RemovalLayout.recognize(snapshot) { macOS, target in
        guard let checkpoint = verifiedTightNotchResume else { return false }
        return checkpoint.matchesLivePartitionSize(macOS.size)
          && checkpoint.targetMacOSBytes == target
      }
      switch recognized {
      case .freeSpace(let macOS, let target, let trappedCeiling):
        if let trappedCeiling {
          try disks.requireRebootBeforeTrappedSpaceRecovery(
            for: Self.trappedGeometry(in: snapshot, macOS: macOS, ceiling: trappedCeiling)
          )
        }
        guard !disks.hasActiveResizeProcess() else {
          throw RemovalFailure(message: RemovalText.activeResizeRunning)
        }
        let limit = try disks.growLimit(macOS, disk: snapshot.disk)
        guard limit.addingReportingOverflow(1_048_576).partialValue >= target else {
          throw RemovalFailure(
            message: RemovalText.growthLimited(free: target - macOS.size, limit: limit))
        }
        kind = .freeSpace
        installation = nil
        evidence = nil
        bareStub = nil
        bareStubEvidence = nil
        members = []
        self.macOS = macOS
        targetMacOSBytes = target
        startup = nil
        trappedSpace = trappedCeiling.map {
          TrappedSpacePlan(initialCeiling: $0, notchBytes: nil)
        }
        tightNotchResumeCheckpoint =
          (trappedCeiling == nil && target > macOS.size
            && target - macOS.size < RemovalLayout.minimumFreeSpace)
          ? verifiedTightNotchResume : nil
      case .trappedSpace(let macOS, let ceiling, let notch, let target):
        try disks.requireRebootBeforeTrappedSpaceRecovery(
          for: Self.trappedGeometry(in: snapshot, macOS: macOS, ceiling: ceiling)
        )
        kind = .freeSpace
        installation = nil
        evidence = nil
        bareStub = nil
        bareStubEvidence = nil
        members = []
        self.macOS = macOS
        targetMacOSBytes = target
        startup = nil
        trappedSpace = TrappedSpacePlan(initialCeiling: ceiling, notchBytes: notch)
        tightNotchResumeCheckpoint = nil
      case .installation(let found, let macOS, let target, let trappedCeiling):
        if let trappedCeiling {
          try disks.requireRebootBeforeTrappedSpaceRecovery(
            for: Self.trappedGeometry(in: snapshot, macOS: macOS, ceiling: trappedCeiling)
          )
        }
        guard !disks.hasActiveResizeProcess() else {
          throw RemovalFailure(message: RemovalText.activeResizeRunning)
        }
        let evidence: RemovalEvidence
        do { evidence = try disks.evidence(for: found, disk: snapshot.disk) } catch {
          let detail = (error as? RemovalFailure)?.message ?? "macOS couldn't read them"
          throw RemovalFailure(message: RemovalText.unreadable(found, detail: detail))
        }
        if let reason = evidence.problem(for: found) {
          throw RemovalFailure(message: RemovalText.unconfirmed(found, reason: reason))
        }
        guard !disks.hasActiveResizeProcess() else {
          throw RemovalFailure(message: RemovalText.activeResizeRunning)
        }
        let startup = try disks.startup(snapshot)
        kind = .installation
        installation = found
        self.evidence = evidence
        bareStub = nil
        bareStubEvidence = nil
        members = found.members
        self.macOS = macOS
        targetMacOSBytes = target
        self.startup = startup == .macOS ? nil : startup
        trappedSpace = trappedCeiling.map {
          TrappedSpacePlan(initialCeiling: $0, notchBytes: nil)
        }
        tightNotchResumeCheckpoint = nil
      case .bareStub(let found, let macOS, let target, let trappedCeiling):
        if let trappedCeiling {
          try disks.requireRebootBeforeTrappedSpaceRecovery(
            for: Self.trappedGeometry(in: snapshot, macOS: macOS, ceiling: trappedCeiling)
          )
        }
        guard !disks.hasActiveAPFSPreparationProcess() else {
          throw RemovalFailure(message: RemovalText.activeResizeRunning)
        }
        let sortedParts = snapshot.partitions.sorted { $0.offset < $1.offset }
        guard let recovery = sortedParts.last else {
          throw RemovalFailure(message: RemovalText.inconsistent(sortedParts, snapshot))
        }
        let bareEvidence: RemovalBareStubEvidence
        do { bareEvidence = try disks.bareStubEvidence(for: found, disk: snapshot.disk) } catch {
          let detail = (error as? RemovalFailure)?.message ?? "macOS couldn't read it"
          throw RemovalFailure(message: RemovalText.unreadableBareStub(found, detail: detail))
        }
        if let reason = bareEvidence.problem(
          for: found, macOS: macOS, recovery: recovery, disk: snapshot.disk)
        {
          throw RemovalFailure(message: RemovalText.unconfirmedBareStub(found, reason: reason))
        }
        guard !disks.hasActiveAPFSPreparationProcess() else {
          throw RemovalFailure(message: RemovalText.activeResizeRunning)
        }
        let startup = try disks.startup(snapshot)
        kind = .installation
        installation = nil
        evidence = nil
        bareStub = found
        bareStubEvidence = bareEvidence
        members = found.members
        self.macOS = macOS
        targetMacOSBytes = target
        self.startup = startup == .macOS ? nil : startup
        trappedSpace = trappedCeiling.map {
          TrappedSpacePlan(initialCeiling: $0, notchBytes: nil)
        }
        tightNotchResumeCheckpoint = nil
      }
    }

    var reclaimBytes: UInt64 {
      if let trappedSpace {
        return targetMacOSBytes - trappedSpace.initialCeiling
      }
      return targetMacOSBytes - macOS.size
    }

    var summary: String {
      if let installation {
        if startup != nil {
          return
            "The \(installation.name) installation was found. Removing it first sets macOS as the startup disk, then deletes it permanently and reallocates the space back to macOS."
        }
        return
          "The \(installation.name) installation was found. Removing it deletes it permanently and reallocates the space back to macOS."
      }
      if let bareStub {
        if startup != nil {
          return
            "An unfinished \(bareStub.name) startup partition was found. Removing it first sets macOS as the startup disk, then deletes the empty partition and reallocates the space back to macOS."
        }
        return
          "An unfinished \(bareStub.name) startup partition was found. Removing it deletes the empty partition and reallocates the space back to macOS."
      }
      if isTrappedSpaceRecovery, let trappedSpace {
        let ceiling = trappedSpace.initialCeiling
        let trapped = macOS.size > ceiling ? macOS.size - ceiling : 0
        let adjacentGap = targetMacOSBytes > macOS.size ? targetMacOSBytes - macOS.size : 0
        if trappedSpace.notchBytes != nil {
          if adjacentGap > 0 {
            return
              "No installation was found, but \(RemovalText.size(trapped)) inside your macOS partition is trapped from an interrupted resize (container \(RemovalText.size(ceiling)) inside a \(RemovalText.size(macOS.size)) partition) alongside \(RemovalText.size(adjacentGap)) of adjacent unallocated space (\(RemovalText.size(reclaimBytes)) total). macOS can reclaim it in two steps. Nothing will be deleted."
          }
          return
            "No installation was found, but \(RemovalText.size(trapped)) inside your macOS partition is trapped from an interrupted resize (container \(RemovalText.size(ceiling)) inside a \(RemovalText.size(macOS.size)) partition). macOS can reclaim it in two steps. Nothing will be deleted."
        }
        return
          "No installation was found, but \(RemovalText.size(trapped)) inside your macOS partition is trapped from an earlier resize (container \(RemovalText.size(ceiling)) inside a \(RemovalText.size(macOS.size)) partition) and \(RemovalText.size(adjacentGap)) directly after macOS is unallocated (\(RemovalText.size(reclaimBytes)) total). macOS can reclaim all of it in one resize step. Nothing will be deleted."
      }
      return
        "No installation was found, but \(RemovalText.size(reclaimBytes)) directly after macOS is unallocated. macOS can take it back. Nothing will be deleted."
    }

    func ticket(id: UUID) -> OmarchyRemovalTicket {
      let parts = snapshot.partitions.sorted { $0.offset < $1.offset }
      var deletions = [OmarchyRemovalItem]()
      var notes = [String]()
      if let installation {
        deletions.append(
          OmarchyRemovalItem(
            title: "Startup container “\(installation.name)”",
            detail: "\(installation.stub.identifier) · APFS", bytes: installation.stub.size))
        let espName = installation.esp.name.isEmpty ? "" : " “\(installation.esp.name)”"
        deletions.append(
          OmarchyRemovalItem(
            title: "EFI partition\(espName)", detail: installation.esp.identifier,
            bytes: installation.esp.size))
        for part in installation.linux {
          deletions.append(
            OmarchyRemovalItem(title: "Linux partition", detail: part.identifier, bytes: part.size))
        }
        if installation.linux.isEmpty {
          notes.append(
            "This installation has no Linux partitions of its own. If a Linux system elsewhere, for example on an external disk, starts through it, that system won’t start after removal. Its data isn’t touched."
          )
        }
        if evidence?.provenByStoppedInstall(installation) == true {
          notes.append(
            "An earlier install stopped partway, before it finished writing to its EFI partition. This installer’s own record of that install identifies these partitions."
          )
        }
      } else if let bareStub {
        deletions.append(
          OmarchyRemovalItem(
            title: "Unfinished startup container “\(bareStub.name)”",
            detail: "\(bareStub.stub.identifier) · empty APFS", bytes: bareStub.stub.size))
        notes.append(
          "An earlier install stopped right after creating this empty startup container, before creating the EFI or Linux partitions. This installer’s own record confirms it."
        )
      } else if isTrappedSpaceRecovery, let trappedSpace {
        let ceiling = trappedSpace.initialCeiling
        let trapped = macOS.size > ceiling ? macOS.size - ceiling : 0
        let adjacentGap = targetMacOSBytes > macOS.size ? targetMacOSBytes - macOS.size : 0
        if trappedSpace.notchBytes != nil {
          notes.append(
            adjacentGap > 0
              ? "macOS reclaims the \(RemovalText.size(trapped)) trapped inside its partition and \(RemovalText.size(adjacentGap)) of adjacent unallocated space in two resize steps without deleting any files."
              : "macOS reclaims the trapped space inside its partition in two resize steps without deleting any files."
          )
        } else {
          notes.append(
            "macOS reclaims both the \(RemovalText.size(trapped)) trapped inside its partition and the \(RemovalText.size(adjacentGap)) of unallocated space directly after it in one resize step without deleting any files."
          )
        }
      } else {
        notes.append(
          "macOS takes all the unallocated space directly after it, whatever put it there.")
      }
      if trappedSpace != nil {
        notes.append(
          "Only continue if you have restarted your Mac since the interrupted disk resize."
        )
      }
      let currentMacOSDisplayBytes = trappedSpace?.initialCeiling ?? macOS.size
      let kept = [
        OmarchyRemovalItem(
          title: "macOS “\(macOSName)”",
          detail: "\(macOS.identifier) · grows to \(RemovalText.size(targetMacOSBytes))",
          bytes: currentMacOSDisplayBytes),
        OmarchyRemovalItem(
          title: "Apple system container", detail: parts[0].identifier, bytes: parts[0].size),
        OmarchyRemovalItem(
          title: "Apple Recovery", detail: parts[parts.count - 1].identifier,
          bytes: parts[parts.count - 1].size),
      ]
      return OmarchyRemovalTicket(
        id: id, kind: kind, reclaimBytes: reclaimBytes, macOSBytesAfter: targetMacOSBytes,
        deletions: deletions, kept: kept, notes: notes,
        startupDisk: startup.map {
          OmarchyRemovalItem(
            title: "Set macOS “\(macOSName)” as the startup disk",
            detail: RemovalText.startupNow($0), bytes: 0)
        },
        verifiedOmarchy: bareStub != nil
          ? true
          : installation.flatMap {
            evidence?.provesOmarchy(for: $0) == true ? true : nil
          })
    }

    var macOSName: String {
      snapshot.containers.first { $0.uuid == snapshot.macOSContainerUUID }?.volumes
        .first { $0.roles == ["System"] }?.name ?? "macOS"
    }

    enum MacOSValidationMode {
      case unchanged
      case expanded
      case trappedStep1(notchBytes: UInt64)
      case trappedComplete
    }

    /// Every intermediate state must be exactly the approved layout minus the
    /// partitions already removed. This also proves the gap is adjacent to macOS.
    func validate(
      _ current: RemovalSnapshot,
      removed: Set<String>,
      expanded: Bool = false
    ) throws {
      try validate(current, removed: removed, macOSMode: expanded ? .expanded : .unchanged)
    }

    func validate(
      _ current: RemovalSnapshot,
      removed: Set<String>,
      macOSMode: MacOSValidationMode
    ) throws {
      guard current.disk == snapshot.disk, current.devicePath == snapshot.devicePath,
        current.diskSize == snapshot.diskSize, current.macOSStoreUUID == snapshot.macOSStoreUUID,
        current.macOSContainerUUID == snapshot.macOSContainerUUID
      else { throw RemovalFailure(message: "The disk identity changed. Removal stopped.") }
      var expected = snapshot.partitions.filter { !removed.contains($0.uuid) }
      switch macOSMode {
      case .unchanged:
        guard current.macOSContainerCeiling == snapshot.macOSContainerCeiling else {
          throw RemovalFailure(
            message:
              "macOS storage changed since you reviewed removal. Close this window and review again."
          )
        }
        if let ceiling = current.macOSContainerCeiling {
          guard let actual = current.partitions.first(where: { $0.uuid == macOS.uuid }),
            ceiling > 0, ceiling <= actual.size
          else {
            throw RemovalFailure(message: "macOS storage state is inconsistent. Removal stopped.")
          }
        }
      case .expanded:
        guard let actual = current.partitions.first(where: { $0.uuid == macOS.uuid }),
          actual.size > macOS.size, actual.size <= targetMacOSBytes,
          targetMacOSBytes - actual.size <= 1_048_576,
          let index = expected.firstIndex(where: { $0.uuid == macOS.uuid })
        else { throw RemovalFailure(message: "macOS did not reclaim the expected space.") }
        if let ceiling = current.macOSContainerCeiling, ceiling != actual.size {
          throw RemovalFailure(
            message:
              "macOS APFS container ceiling did not match its partition size after expansion."
          )
        }
        expected[index].size = actual.size
      case .trappedStep1(let notchBytes):
        guard let actual = current.partitions.first(where: { $0.uuid == macOS.uuid }),
          let index = expected.firstIndex(where: { $0.uuid == macOS.uuid }),
          let originalCeiling = trappedSpace?.initialCeiling,
          actual.offset == macOS.offset,
          actual.type == macOS.type,
          actual.name == macOS.name,
          actual.size < macOS.size,
          actual.size >= originalCeiling
        else {
          throw RemovalFailure(
            message: "macOS did not reach the expected intermediate size during recovery.")
        }
        let delta =
          actual.size >= notchBytes ? actual.size - notchBytes : notchBytes - actual.size
        guard delta <= 1_048_576 else {
          throw RemovalFailure(
            message: "macOS did not reach the expected intermediate size during recovery.")
        }
        guard let ceiling = current.macOSContainerCeiling,
          ceiling == actual.size,
          ceiling >= originalCeiling
        else {
          throw RemovalFailure(
            message: "macOS APFS container ceiling did not match its partition after step 1.")
        }
        let expectedGap = macOS.size - notchBytes
        let requiredGap =
          expectedGap >= RemovalLayout.minimumFreeSpace
          ? RemovalLayout.minimumFreeSpace
          : RemovalLayout.minimumVerifiedNotchGap
        let sorted = current.partitions.sorted { $0.offset < $1.offset }
        guard let recovery = sorted.last,
          recovery.offset >= actual.end,
          recovery.offset - actual.end >= requiredGap
        else {
          throw RemovalFailure(
            message: "Step 1 did not leave enough free space before Apple Recovery.")
        }
        expected[index].size = actual.size
      case .trappedComplete:
        guard let actual = current.partitions.first(where: { $0.uuid == macOS.uuid }),
          let index = expected.firstIndex(where: { $0.uuid == macOS.uuid }),
          actual.offset == macOS.offset,
          actual.type == macOS.type,
          actual.name == macOS.name,
          actual.size >= macOS.size,
          actual.size <= targetMacOSBytes,
          targetMacOSBytes - actual.size <= 1_048_576
        else { throw RemovalFailure(message: "macOS did not reclaim the trapped space.") }
        guard let ceiling = current.macOSContainerCeiling, ceiling == actual.size else {
          throw RemovalFailure(
            message: "macOS APFS container ceiling still does not match its partition size.")
        }
        expected[index].size = actual.size
      }
      guard
        expected.sorted(by: { $0.offset < $1.offset })
          == current.partitions.sorted(by: { $0.offset < $1.offset }),
        snapshot.containers.filter({ !removed.contains($0.storeUUID) }).sorted(by: {
          $0.uuid < $1.uuid
        })
          == current.containers.sorted(by: { $0.uuid < $1.uuid })
      else {
        throw RemovalFailure(message: "The disk layout changed unexpectedly. Removal stopped.")
      }
    }

    func live(_ part: RemovalPartition, in current: RemovalSnapshot) throws -> RemovalPartition {
      guard let found = current.partitions.first(where: { $0 == part }) else {
        throw RemovalFailure(message: "The disk layout changed unexpectedly. Removal stopped.")
      }
      return found
    }
  }

  protocol RemovalDiskOperating: Sendable {
    func hasActiveResizeProcess() -> Bool
    func hasActiveAPFSPreparationProcess() -> Bool
    func requireRebootBeforeTrappedSpaceRecovery(
      for geometry: TrappedSpaceGeometry,
      allowRecordingObservation: Bool
    ) throws
    func clearTrappedObservation() throws
    func recordInterruptedTightNotch(_ checkpoint: InterruptedTightNotchCheckpoint) throws
    func clearInterruptedTightNotch() throws
    func interruptedTightNotchState(
      macOS: RemovalPartition,
      target: UInt64,
      in snapshot: RemovalSnapshot
    ) -> InterruptedTightNotchMatchState
    func snapshot() throws -> RemovalSnapshot
    func evidence(for installation: RemovalInstallation, disk: String) throws -> RemovalEvidence
    func bareStubEvidence(for bareStub: RemovalBareStub, disk: String) throws
      -> RemovalBareStubEvidence
    func bareStubEvidence(
      for bareStub: RemovalBareStub, disk: String, requireUnmounted: Bool
    ) throws -> RemovalBareStubEvidence
    func startup(_ snapshot: RemovalSnapshot) throws -> RemovalStartup
    /// Makes the running macOS the startup disk (`nextOnly`: for the next
    /// restart only), authorized by a local owner.
    func setMacOSStartup(
      _ snapshot: RemovalSnapshot, nextOnly: Bool, authorization: MachineOwnerAuthorization)
      throws
    func growLimit(_ macOS: RemovalPartition, disk: String) throws -> UInt64
    func unmountBareStubVolume(_ bareStub: RemovalBareStub, disk: String) throws
    func deleteBareStubContainer(_ bareStub: RemovalBareStub, disk: String) throws
    func deleteContainer(_ stub: RemovalPartition, disk: String) throws
    func erasePartition(_ partition: RemovalPartition, disk: String) throws
    func resizeContainer(
      _ macOS: RemovalPartition,
      expectedContainerUUID: String,
      expectedCeiling: UInt64,
      to bytes: UInt64,
      disk: String
    ) throws
    func growContainer(
      _ macOS: RemovalPartition,
      expectedContainerUUID: String,
      expectedCeiling: UInt64?,
      disk: String
    ) throws
  }

  extension RemovalDiskOperating {
    func hasActiveResizeProcess() -> Bool { false }
    func hasActiveAPFSPreparationProcess() -> Bool { hasActiveResizeProcess() }
    func bareStubEvidence(for bareStub: RemovalBareStub, disk: String) throws
      -> RemovalBareStubEvidence
    {
      _ = (bareStub, disk)
      throw RemovalFailure(
        message: "Unfinished startup container verification is unsupported here.")
    }
    func bareStubEvidence(
      for bareStub: RemovalBareStub, disk: String, requireUnmounted: Bool
    ) throws -> RemovalBareStubEvidence {
      _ = requireUnmounted
      return try bareStubEvidence(for: bareStub, disk: disk)
    }
    func unmountBareStubVolume(_ bareStub: RemovalBareStub, disk: String) throws {
      _ = (bareStub, disk)
    }
    func deleteBareStubContainer(_ bareStub: RemovalBareStub, disk: String) throws {
      try deleteContainer(bareStub.stub, disk: disk)
    }
    func requireRebootBeforeTrappedSpaceRecovery(
      for geometry: TrappedSpaceGeometry,
      allowRecordingObservation: Bool
    ) throws {
      _ = (geometry, allowRecordingObservation)
    }
    func requireRebootBeforeTrappedSpaceRecovery(for geometry: TrappedSpaceGeometry) throws {
      try requireRebootBeforeTrappedSpaceRecovery(for: geometry, allowRecordingObservation: true)
    }
    func clearTrappedObservation() throws {}
    func recordInterruptedTightNotch(_ checkpoint: InterruptedTightNotchCheckpoint) throws {}
    func clearInterruptedTightNotch() throws {}
    func interruptedTightNotchState(
      macOS: RemovalPartition,
      target: UInt64,
      in snapshot: RemovalSnapshot
    ) -> InterruptedTightNotchMatchState {
      .absent
    }
    func resizeContainer(
      _ macOS: RemovalPartition,
      expectedContainerUUID: String,
      expectedCeiling: UInt64,
      to bytes: UInt64,
      disk: String
    ) throws {
      _ = (macOS, expectedContainerUUID, expectedCeiling, bytes, disk)
      throw RemovalFailure(message: "Targeted APFS container resize is unsupported here.")
    }
    func growContainer(_ macOS: RemovalPartition, disk: String) throws {
      try growContainer(macOS, expectedContainerUUID: "", expectedCeiling: nil, disk: disk)
    }
  }

  struct OmarchyRemovalExecutor: Sendable {
    let disks: any RemovalDiskOperating

    func execute(
      _ plan: OmarchyRemovalPlan, authorization: MachineOwnerAuthorization? = nil,
      record: (String) throws -> Void
    ) throws {
      guard !disks.hasActiveResizeProcess() else {
        throw RemovalFailure(message: RemovalText.activeResizeRunning)
      }
      let first = try disks.snapshot()
      try plan.validate(first, removed: [])
      if let trappedSpace = plan.trappedSpace {
        let liveMacOS = try plan.live(plan.macOS, in: first)
        try disks.requireRebootBeforeTrappedSpaceRecovery(
          for: TrappedSpaceGeometry(
            disk: first.disk,
            partitionIdentifier: liveMacOS.identifier,
            partitionOffset: liveMacOS.offset,
            storeUUID: first.macOSStoreUUID,
            containerUUID: first.macOSContainerUUID,
            partitionBytes: liveMacOS.size,
            containerCeilingBytes: trappedSpace.initialCeiling
          ),
          allowRecordingObservation: false
        )
      }
      if let expectedCheckpoint = plan.tightNotchResumeCheckpoint {
        let liveMacOS = try plan.live(plan.macOS, in: first)
        guard
          disks.interruptedTightNotchState(
            macOS: liveMacOS,
            target: plan.targetMacOSBytes,
            in: first
          ) == .matches(expectedCheckpoint)
        else {
          throw RemovalFailure(
            message:
              "The earlier trapped-space recovery checkpoint changed or was cleared. Close this window and review removal again.",
            nothingDeleted: true
          )
        }
      }
      if let notchBytes = plan.trappedSpace?.notchBytes {
        try reclaimTrappedSpace(
          plan,
          initialSnapshot: first,
          notchBytes: notchBytes,
          record: record
        )
        return
      }
      if let installation = plan.installation {
        // The ticket may be minutes old: the files that proved this is one
        // installation, and the startup choice, must still be exactly as approved.
        guard !disks.hasActiveResizeProcess() else {
          throw RemovalFailure(message: RemovalText.activeResizeRunning)
        }
        guard let live = installation.live(in: first),
          try disks.evidence(for: live, disk: first.disk) == plan.evidence
        else {
          throw RemovalFailure(
            message:
              "The installation changed since you reviewed it. Close this window and review removal again."
          )
        }
        guard !disks.hasActiveResizeProcess() else {
          throw RemovalFailure(message: RemovalText.activeResizeRunning)
        }
        if try handleStartupSelectionBeforeRemoval(
          plan,
          snapshot: first,
          authorization: authorization,
          isActiveBusy: { disks.hasActiveResizeProcess() },
          record: record
        ) {
          return
        }
      } else if let bareStub = plan.bareStub {
        guard !disks.hasActiveAPFSPreparationProcess() else {
          throw RemovalFailure(message: RemovalText.activeResizeRunning)
        }
        guard let live = bareStub.live(in: first),
          try disks.bareStubEvidence(for: live, disk: first.disk) == plan.bareStubEvidence
        else {
          throw RemovalFailure(
            message:
              "The unfinished startup partition changed since you reviewed it. Close this window and review removal again."
          )
        }
        guard !disks.hasActiveAPFSPreparationProcess() else {
          throw RemovalFailure(message: RemovalText.activeResizeRunning)
        }
        if try handleStartupSelectionBeforeRemoval(
          plan,
          snapshot: first,
          authorization: authorization,
          isActiveBusy: { disks.hasActiveAPFSPreparationProcess() },
          record: record
        ) {
          return
        }
      }
      try removeAndReturnSpace(plan, record: record)
    }

    private func handleStartupSelectionBeforeRemoval(
      _ plan: OmarchyRemovalPlan,
      snapshot: RemovalSnapshot,
      authorization: MachineOwnerAuthorization?,
      isActiveBusy: () -> Bool,
      record: (String) throws -> Void
    ) throws -> Bool {
      let startup = try disks.startup(snapshot)
      guard startup != .macOS else { return false }
      guard let reviewed = plan.startup, startup == reviewed else {
        throw RemovalFailure(message: RemovalText.startupChanged)
      }
      guard let authorization else {
        throw RemovalFailure(
          message: "A macOS administrator account is needed to set the startup disk.")
      }
      guard !isActiveBusy() else {
        throw RemovalFailure(message: RemovalText.activeResizeRunning)
      }
      try setMacOSStartup(plan, snapshot: snapshot, authorization: authorization)
      var recorded = false
      do {
        try removeAndReturnSpace(plan) { phase in
          try record(phase)
          recorded = true
        }
      } catch let error
        where !recorded || (error as? RemovalFailure)?.nothingDeleted == true
      {
        let rawDetail = (error as? RemovalFailure)?.message ?? error.localizedDescription
        let detail =
          rawDetail == RemovalText.activeResizeRunning
          ? RemovalText.activeResizeRunningStopped : rawDetail
        throw RemovalFailure(
          message:
            "\(detail) Your Mac now starts up from macOS “\(plan.macOSName)”. Nothing was deleted.",
          complete: true, nothingDeleted: recorded)
      }
      return true
    }

    /// Two-step trapped-space recovery: Step 1 grows the APFS container to a
    /// verified notch (`C < notch < P`, leaving `>= 1 GiB` before Recovery),
    /// then Step 2 grows it back to full partition size (`0`).
    private func reclaimTrappedSpace(
      _ plan: OmarchyRemovalPlan,
      initialSnapshot: RemovalSnapshot,
      notchBytes: UInt64,
      record: (String) throws -> Void
    ) throws {
      let macOS = try plan.live(plan.macOS, in: initialSnapshot)
      guard let expectedCeiling = plan.trappedSpace?.initialCeiling else {
        throw RemovalFailure(message: "macOS storage state is inconsistent. Removal stopped.")
      }
      guard !disks.hasActiveResizeProcess() else {
        throw RemovalFailure(message: RemovalText.activeResizeRunning)
      }
      try record("reclaiming-trapped-space-step1")
      // Match `.trappedStep1` validation exactly: a Step 1 notch only permits a
      // `< 1 GiB` gap when the planned notch delta itself is `< 1 GiB` (when
      // `macOS.size - notchBytes >= 1 GiB`, `.trappedStep1` requires the full
      // `>= 1 GiB` gap and never accepts a tight gap).
      let mayLeaveTightNotch =
        macOS.size > notchBytes
        && macOS.size - notchBytes < RemovalLayout.minimumFreeSpace
        && plan.targetMacOSBytes > notchBytes
        && plan.targetMacOSBytes - notchBytes
          < RemovalLayout.minimumFreeSpace + InstallBootSessionMarker.tightNotchAlignmentTolerance
      func clearProvisionalCheckpointDurably() -> Bool {
        guard mayLeaveTightNotch else { return true }
        do {
          try disks.clearInterruptedTightNotch()
          return true
        } catch {
          return false
        }
      }
      if mayLeaveTightNotch {
        do {
          try disks.recordInterruptedTightNotch(
            InterruptedTightNotchCheckpoint(
              storeUUID: initialSnapshot.macOSStoreUUID,
              containerUUID: initialSnapshot.macOSContainerUUID,
              partitionOffset: macOS.offset,
              postNotchPartitionBytes: notchBytes,
              targetMacOSBytes: plan.targetMacOSBytes,
              validated: false,
              originalPartitionBytes: macOS.size,
              originalCeilingBytes: expectedCeiling
            )
          )
        } catch {
          // If the write failed after publishing the file and cleanup cannot
          // durably remove it, retain removal-<id>.json for reconciliation.
          let cleared = clearProvisionalCheckpointDurably()
          throw RemovalFailure(
            message:
              "Could not save the recovery checkpoint before resizing macOS. Removal stopped.",
            nothingDeleted: cleared
          )
        }
      }
      do {
        try disks.resizeContainer(
          macOS,
          expectedContainerUUID: initialSnapshot.macOSContainerUUID,
          expectedCeiling: expectedCeiling,
          to: notchBytes,
          disk: initialSnapshot.disk
        )
      } catch let error as RemovalFailure where error.refusedBeforeCommand {
        let cleared = clearProvisionalCheckpointDurably()
        throw RemovalFailure(
          message: error.message,
          complete: error.complete,
          nothingDeleted: cleared,
          refusedBeforeCommand: true
        )
      } catch {
        let mapped = refusedBeforeMutation(plan, error)
        if let failure = mapped as? RemovalFailure, failure.nothingDeleted,
          !clearProvisionalCheckpointDurably()
        {
          throw RemovalFailure(
            message: failure.message,
            complete: failure.complete,
            nothingDeleted: false,
            refusedBeforeCommand: failure.refusedBeforeCommand
          )
        }
        throw mapped
      }

      guard !disks.hasActiveResizeProcess() else {
        throw RemovalFailure(message: RemovalText.activeResizeRunningStopped)
      }
      let afterStep1 = try disks.snapshot()
      try plan.validate(afterStep1, removed: [], macOSMode: .trappedStep1(notchBytes: notchBytes))
      try? disks.clearTrappedObservation()
      guard let postNotchMacOS = afterStep1.partitions.first(where: { $0.uuid == plan.macOS.uuid }),
        let postNotchCeiling = afterStep1.macOSContainerCeiling
      else {
        throw RemovalFailure(message: "The disk layout changed unexpectedly. Removal stopped.")
      }
      if plan.targetMacOSBytes > postNotchMacOS.size,
        plan.targetMacOSBytes - postNotchMacOS.size < RemovalLayout.minimumFreeSpace
      {
        try disks.recordInterruptedTightNotch(
          InterruptedTightNotchCheckpoint(
            storeUUID: afterStep1.macOSStoreUUID,
            containerUUID: afterStep1.macOSContainerUUID,
            partitionOffset: postNotchMacOS.offset,
            postNotchPartitionBytes: postNotchMacOS.size,
            targetMacOSBytes: plan.targetMacOSBytes,
            validated: true
          )
        )
      } else if mayLeaveTightNotch {
        try? disks.clearInterruptedTightNotch()
      }
      try record("returning-space-to-macos")
      guard !disks.hasActiveResizeProcess() else {
        throw RemovalFailure(message: RemovalText.activeResizeRunningStopped)
      }
      do {
        try disks.growContainer(
          postNotchMacOS,
          expectedContainerUUID: afterStep1.macOSContainerUUID,
          expectedCeiling: postNotchCeiling,
          disk: afterStep1.disk
        )
      } catch {
        throw rewritePostMutationActiveResize(error)
      }
      guard !disks.hasActiveResizeProcess() else {
        throw RemovalFailure(message: RemovalText.activeResizeRunningStopped)
      }
      try plan.validate(disks.snapshot(), removed: [], macOSMode: .trappedComplete)
      try? disks.clearInterruptedTightNotch()
      try record("complete")
    }

    private func rewritePostMutationActiveResize(_ error: Error) -> Error {
      if let failure = error as? RemovalFailure,
        failure.message == RemovalText.activeResizeRunning
      {
        return RemovalFailure(message: RemovalText.activeResizeRunningStopped)
      }
      return error
    }

    /// If a first-step resize fails before changing any partition, container,
    /// or APFS ceiling, mark `nothingDeleted: true` so the helper deletes its
    /// removal record instead of permanently locking out future installs and
    /// removals. Never runs `disks.snapshot()` while an active resize is live.
    private func refusedBeforeMutation(_ plan: OmarchyRemovalPlan, _ error: Error) -> Error {
      guard !disks.hasActiveResizeProcess(),
        let now = try? disks.snapshot(),
        (try? plan.validate(now, removed: [])) != nil,
        now.macOSContainerCeiling == plan.snapshot.macOSContainerCeiling
      else {
        return error
      }
      return RemovalFailure(
        message: (error as? RemovalFailure)?.message ?? error.localizedDescription,
        nothingDeleted: true
      )
    }

    private func wrapBareStubPreDelete<T>(_ operation: () throws -> T) throws -> T {
      do {
        return try operation()
      } catch let error as RemovalFailure {
        throw RemovalFailure(
          message: error.message,
          complete: error.complete,
          nothingDeleted: true,
          refusedBeforeCommand: true
        )
      } catch {
        throw RemovalFailure(
          message: error.localizedDescription,
          nothingDeleted: true,
          refusedBeforeCommand: true
        )
      }
    }

    private func removeAndReturnSpace(
      _ plan: OmarchyRemovalPlan, record: (String) throws -> Void
    ) throws {
      var removed = Set<String>()
      // Delete the startup container first: if a volume is busy, diskutil refuses
      // before the Linux partitions are touched. No force-unmount or -force fallback.
      for (index, member) in plan.members.enumerated() {
        let isBusy =
          (plan.bareStub != nil && index == 0)
          ? disks.hasActiveAPFSPreparationProcess()
          : disks.hasActiveResizeProcess()
        guard !isBusy else {
          throw RemovalFailure(
            message: index == 0
              ? RemovalText.activeResizeRunning
              : RemovalText.activeResizeRunningStopped
          )
        }
        let current = try disks.snapshot()
        try plan.validate(current, removed: removed)
        if index == 0, let bareStub = plan.bareStub {
          // Revalidate bare-stub emptiness, content digest, journal proof, and
          // absence of active APFS preparation immediately before recording and
          // deleting (covering any delay during startup-disk selection).
          guard let liveBareStub = bareStub.live(in: current),
            try disks.bareStubEvidence(for: liveBareStub, disk: current.disk)
              == plan.bareStubEvidence
          else {
            throw RemovalFailure(
              message:
                "The unfinished startup partition changed since you reviewed it. Close this window and review removal again."
            )
          }
          guard !disks.hasActiveAPFSPreparationProcess() else {
            throw RemovalFailure(message: RemovalText.activeResizeRunning)
          }
        }
        let target = try plan.live(member, in: current)
        try record("removing-\(member.uuid)")
        if index == 0 {
          if let bareStub = plan.bareStub {
            // Revalidate after recording and freeze concurrent writes by
            // unmounting any writable mount before final read-only inspection
            // and container deletion.
            let postRecord = try wrapBareStubPreDelete { try disks.snapshot() }
            try wrapBareStubPreDelete { try plan.validate(postRecord, removed: removed) }
            guard let liveBareStub = bareStub.live(in: postRecord) else {
              throw RemovalFailure(
                message:
                  "The unfinished startup partition changed since you reviewed it. Close this window and review removal again.",
                nothingDeleted: true,
                refusedBeforeCommand: true
              )
            }
            guard !disks.hasActiveAPFSPreparationProcess() else {
              throw RemovalFailure(
                message: RemovalText.activeResizeRunning,
                nothingDeleted: true,
                refusedBeforeCommand: true
              )
            }
            try wrapBareStubPreDelete {
              try disks.unmountBareStubVolume(liveBareStub, disk: postRecord.disk)
            }
            let finalEvidence = try wrapBareStubPreDelete {
              try disks.bareStubEvidence(
                for: liveBareStub, disk: postRecord.disk, requireUnmounted: true)
            }
            guard finalEvidence == plan.bareStubEvidence else {
              throw RemovalFailure(
                message:
                  "The unfinished startup partition changed since you reviewed it. Close this window and review removal again.",
                nothingDeleted: true,
                refusedBeforeCommand: true
              )
            }
            guard !disks.hasActiveAPFSPreparationProcess() else {
              throw RemovalFailure(
                message: RemovalText.activeResizeRunning,
                nothingDeleted: true,
                refusedBeforeCommand: true
              )
            }
            do {
              try disks.deleteBareStubContainer(liveBareStub, disk: postRecord.disk)
            } catch let error as RemovalFailure where error.refusedBeforeCommand {
              throw RemovalFailure(
                message: error.message,
                complete: error.complete,
                nothingDeleted: true,
                refusedBeforeCommand: true
              )
            } catch {
              throw refusedDelete(plan, error)
            }
          } else {
            // Without a new name, current macOS deletes the physical store too.
            do {
              try disks.deleteContainer(target, disk: current.disk)
            } catch let error as RemovalFailure where error.refusedBeforeCommand {
              throw RemovalFailure(
                message: error.message,
                complete: error.complete,
                nothingDeleted: true,
                refusedBeforeCommand: true
              )
            } catch {
              throw refusedDelete(plan, error)
            }
          }
        } else {
          do {
            try disks.erasePartition(target, disk: current.disk)
          } catch {
            throw rewritePostMutationActiveResize(error)
          }
        }
        removed.insert(member.uuid)
        guard !disks.hasActiveResizeProcess() else {
          throw RemovalFailure(message: RemovalText.activeResizeRunningStopped)
        }
        try plan.validate(disks.snapshot(), removed: removed)
      }
      // With nothing deleted yet (free space only), a refused preflight must
      // not leave a journal behind that blocks later installs.
      if !plan.members.isEmpty { try record("returning-space-to-macos") }
      guard !disks.hasActiveResizeProcess() else {
        throw RemovalFailure(
          message: plan.members.isEmpty
            ? RemovalText.activeResizeRunning
            : RemovalText.activeResizeRunningStopped
        )
      }
      let current = try disks.snapshot()
      try plan.validate(current, removed: removed)
      let macOS = try plan.live(plan.macOS, in: current)
      guard !disks.hasActiveResizeProcess() else {
        throw RemovalFailure(
          message: plan.members.isEmpty
            ? RemovalText.activeResizeRunning
            : RemovalText.activeResizeRunningStopped
        )
      }
      let limit: UInt64
      do {
        limit = try disks.growLimit(macOS, disk: current.disk)
      } catch {
        throw plan.members.isEmpty ? error : rewritePostMutationActiveResize(error)
      }
      guard limit.addingReportingOverflow(1_048_576).partialValue >= plan.targetMacOSBytes else {
        throw RemovalFailure(
          message:
            "macOS reports it can only grow to \(RemovalText.size(limit)), not \(RemovalText.size(plan.targetMacOSBytes))."
        )
      }
      if plan.members.isEmpty {
        guard !disks.hasActiveResizeProcess() else {
          throw RemovalFailure(message: RemovalText.activeResizeRunning)
        }
        try record("returning-space-to-macos")
        do {
          try disks.growContainer(
            macOS,
            expectedContainerUUID: current.macOSContainerUUID,
            expectedCeiling: current.macOSContainerCeiling,
            disk: current.disk
          )
        } catch let error as RemovalFailure where error.refusedBeforeCommand {
          throw RemovalFailure(
            message: error.message,
            complete: error.complete,
            nothingDeleted: true,
            refusedBeforeCommand: true
          )
        }
      } else {
        guard !disks.hasActiveResizeProcess() else {
          throw RemovalFailure(message: RemovalText.activeResizeRunningStopped)
        }
        do {
          try disks.growContainer(
            macOS,
            expectedContainerUUID: current.macOSContainerUUID,
            expectedCeiling: current.macOSContainerCeiling,
            disk: current.disk
          )
        } catch {
          throw rewritePostMutationActiveResize(error)
        }
      }
      guard !disks.hasActiveResizeProcess() else {
        throw RemovalFailure(message: RemovalText.activeResizeRunningStopped)
      }
      try plan.validate(disks.snapshot(), removed: removed, expanded: true)
      try? disks.clearTrappedObservation()
      try? disks.clearInterruptedTightNotch()
      try record("complete")
    }

    /// diskutil refuses a busy container before deleting anything. Only a disk
    /// that still matches the approved layout and evidence counts as untouched.
    private func refusedDelete(_ plan: OmarchyRemovalPlan, _ error: Error) -> Error {
      if let installation = plan.installation {
        guard !disks.hasActiveResizeProcess(),
          let now = try? disks.snapshot(),
          !disks.hasActiveResizeProcess(),
          (try? plan.validate(now, removed: [])) != nil, let live = installation.live(in: now),
          (try? disks.evidence(for: live, disk: now.disk)) == plan.evidence
        else { return error }
      } else if let bareStub = plan.bareStub {
        guard !disks.hasActiveAPFSPreparationProcess(),
          let now = try? disks.snapshot(),
          !disks.hasActiveAPFSPreparationProcess(),
          (try? plan.validate(now, removed: [])) != nil, let live = bareStub.live(in: now),
          (try? disks.bareStubEvidence(for: live, disk: now.disk)) == plan.bareStubEvidence
        else { return error }
      } else {
        return error
      }
      return RemovalFailure(
        message: (error as? RemovalFailure)?.message ?? error.localizedDescription,
        nothingDeleted: true)
    }

    /// Nothing is deleted unless macOS then reports the running macOS as both
    /// the startup disk and the next restart's choice.
    private func setMacOSStartup(
      _ plan: OmarchyRemovalPlan, snapshot: RemovalSnapshot,
      authorization: MachineOwnerAuthorization
    ) throws {
      let name = plan.macOSName
      do {
        try disks.setMacOSStartup(snapshot, nextOnly: false, authorization: authorization)
      } catch let refusal as RemovalStartupRefusal {
        throw RemovalFailure(
          message: RemovalText.startupRefused(name, reason: refusal.reason), complete: true)
      }
      guard !disks.hasActiveResizeProcess() else {
        throw RemovalFailure(
          message:
            "\(RemovalText.activeResizeRunningStopped) macOS accepted the startup disk change for “\(name)”, but the installer couldn’t confirm startup state safely before verifying no disk resize is running. Nothing was deleted.",
          complete: true
        )
      }
      var now = try disks.startup(snapshot)
      if now == .nextStartupOverride {
        guard !disks.hasActiveResizeProcess() else {
          throw RemovalFailure(
            message:
              "\(RemovalText.activeResizeRunningStopped) macOS accepted the startup disk change for “\(name)”, but its one-time next-startup override couldn’t be cleared safely before confirming. Nothing was deleted.",
            complete: true
          )
        }
        do {
          try disks.setMacOSStartup(snapshot, nextOnly: true, authorization: authorization)
        } catch let failure as RemovalFailure
          where failure.message == RemovalText.activeResizeRunning
        {
          throw RemovalFailure(
            message:
              "\(RemovalText.activeResizeRunningStopped) macOS accepted the startup disk change for “\(name)”, but its one-time next-startup override couldn’t be cleared safely before verifying no disk resize is running. Nothing was deleted.",
            complete: true
          )
        } catch {
          let reason = (error as? RemovalStartupRefusal)?.reason ?? error.localizedDescription
          throw RemovalFailure(
            message: RemovalText.startupUnconfirmed(name, now, reason: reason), complete: true)
        }
        guard !disks.hasActiveResizeProcess() else {
          throw RemovalFailure(
            message:
              "\(RemovalText.activeResizeRunningStopped) macOS accepted the startup disk change for “\(name)”, but the installer couldn’t confirm the updated startup state safely before verifying no disk resize is running. Nothing was deleted.",
            complete: true
          )
        }
        now = try disks.startup(snapshot)
      }
      guard now == .macOS else {
        throw RemovalFailure(
          message: RemovalText.startupUnconfirmed(name, now, reason: nil), complete: true)
      }
    }
  }
#endif
