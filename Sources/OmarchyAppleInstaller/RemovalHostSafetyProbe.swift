#if os(macOS)
  import Darwin
  import Foundation

  /// Exact macOS APFS trapped-space geometry (`P > C`) bound to the partition's
  /// store UUID, disk, BSD identifier, and byte offset so reboot authorization
  /// proves a reboot occurred since *this* resize geometry existed.
  struct TrappedSpaceGeometry: Equatable, Sendable, Codable {
    let disk: String
    let partitionIdentifier: String
    let partitionOffset: UInt64
    let storeUUID: String
    let partitionBytes: UInt64
    let containerCeilingBytes: UInt64

    var trappedBytes: UInt64 {
      partitionBytes > containerCeilingBytes ? partitionBytes - containerCeilingBytes : 0
    }
  }

  struct TrappedSpaceObservation: Equatable, Sendable, Codable {
    let bootSessionUUID: String
    let storeUUID: String
    let partitionBytes: UInt64
    let containerCeilingBytes: UInt64

    func matches(_ geometry: TrappedSpaceGeometry) -> Bool {
      storeUUID == geometry.storeUUID
        && partitionBytes == geometry.partitionBytes
        && containerCeilingBytes == geometry.containerCeilingBytes
    }
  }

  /// Reads and writes `<workingDirectory>/last-install-boot-session`, inspects
  /// pre-boot execution journals for predicted trapped-space geometry, and
  /// manages the fallback `<workingDirectory>/trapped-space-observation.json`
  /// record so `Remove Omarchy` never resizes a container from a same-boot
  /// stalled resize.
  enum InstallBootSessionMarker {
    static let fileName = "last-install-boot-session"
    static let trappedObservationFileName = "trapped-space-observation.json"
    static let executionJournalsDirectoryName = "execution-journals"
    /// Maximum allowed difference between a pre-boot journal's planned shrink
    /// length and the live trapped gap (`P - C`): one 4 KiB APFS block.
    static let journalGeometryToleranceBytes: UInt64 = 4_096

    /// Validates and canonicalizes a standard 36-character UUID string.
    /// Rejects truncated, empty, or malformed tokens so corrupted markers
    /// can never compare unequal and falsely authorize a same-boot repair.
    static func normalizeUUID(_ raw: String) -> String? {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard trimmed.count == 36, let parsed = UUID(uuidString: trimmed) else {
        return nil
      }
      return parsed.uuidString
    }

    static func currentBootSessionUUID() throws -> String {
      let raw = try SysctlHardwarePropertyReader().string(named: "kern.bootsessionuuid")
      guard let normalized = normalizeUUID(raw) else {
        throw AppleSiliconHostInspectionError.invalidHardwareProperty("kern.bootsessionuuid")
      }
      return normalized
    }

    static func currentBootTime() throws -> Date {
      var boot = timeval()
      var size = MemoryLayout<timeval>.size
      guard sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0,
        size == MemoryLayout<timeval>.size,
        boot.tv_sec > 0
      else {
        throw AppleSiliconHostInspectionError.hardwarePropertyUnavailable("kern.boottime")
      }
      return Date(
        timeIntervalSince1970: TimeInterval(boot.tv_sec) + TimeInterval(boot.tv_usec) / 1_000_000
      )
    }

    static func write(uuid: String, in workingDirectory: URL) throws {
      guard let normalized = normalizeUUID(uuid) else {
        throw AppleSiliconHostInspectionError.invalidHardwareProperty("kern.bootsessionuuid")
      }
      let markerURL = workingDirectory.appendingPathComponent(fileName, isDirectory: false)
      try writeRemovalRecord(Data((normalized + "\n").utf8), to: markerURL, in: workingDirectory)
      _ = Darwin.chmod(markerURL.path, S_IRUSR | S_IWUSR)
    }

    enum MarkerReadResult: Equatable {
      case present(String)
      case absent
      case unreadable
    }

    static func read(in workingDirectory: URL) -> MarkerReadResult {
      let url = workingDirectory.appendingPathComponent(fileName, isDirectory: false)
      switch readSmallRegularFile(at: url, maxBytes: 256) {
      case .absent:
        return .absent
      case .unreadable:
        return .unreadable
      case .data(let data):
        let raw = String(decoding: data, as: UTF8.self)
        guard let normalized = normalizeUUID(raw) else { return .unreadable }
        return .present(normalized)
      }
    }

    private enum SmallFileReadResult {
      case data(Data)
      case absent
      case unreadable
    }

    private static func readSmallRegularFile(at url: URL, maxBytes: Int) -> SmallFileReadResult {
      let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
      guard fd >= 0 else {
        return errno == ENOENT ? .absent : .unreadable
      }
      defer { Darwin.close(fd) }
      guard let data = readAllBytes(from: fd, maxBytes: maxBytes, requiredOwner: nil) else {
        return .unreadable
      }
      return .data(data)
    }

    private static func readAllBytes(
      from fd: Int32,
      maxBytes: Int,
      requiredOwner: uid_t?,
      requireModifiedBefore bootTime: Date? = nil
    ) -> Data? {
      var status = stat()
      guard fstat(fd, &status) == 0,
        (status.st_mode & S_IFMT) == S_IFREG,
        status.st_size > 0,
        status.st_size <= maxBytes
      else {
        return nil
      }
      if let requiredOwner {
        guard status.st_uid == requiredOwner, status.st_mode & 0o022 == 0 else {
          return nil
        }
      }
      if let bootTime {
        let modified = modificationDate(from: status)
        guard modified < bootTime else { return nil }
      }
      let expected = Int(status.st_size)
      var buffer = [UInt8](repeating: 0, count: expected)
      var offset = 0
      while offset < expected {
        let count = buffer.withUnsafeMutableBytes { raw -> Int in
          guard let base = raw.baseAddress else { return -1 }
          return Darwin.read(fd, base.advanced(by: offset), expected - offset)
        }
        if count <= 0 {
          if count < 0 && errno == EINTR { continue }
          return nil
        }
        offset += count
      }
      return Data(buffer)
    }

    private static func modificationDate(from status: stat) -> Date {
      Date(
        timeIntervalSince1970: TimeInterval(status.st_mtimespec.tv_sec)
          + TimeInterval(status.st_mtimespec.tv_nsec) / 1_000_000_000
      )
    }

    private static func unlinkAndSyncFile(named name: String, in workingDirectory: URL) throws {
      let url = workingDirectory.appendingPathComponent(name, isDirectory: false)
      if Darwin.unlink(url.path) == 0 {
        try synchronizeDirectory(workingDirectory)
        return
      }
      let code = errno
      if code == ENOENT {
        return
      }
      throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    /// Returns the newest modification time of ANY file in `execution-journals/`
    /// (including `.performance.jsonl`, transcripts, evidence, and receipts).
    /// Returns `.absent` only when the directory genuinely does not exist (`ENOENT`);
    /// any permission, `readdir`, or `fstatat` failure returns `.unreadable` so
    /// callers fail closed.
    enum JournalMtimeResult: Equatable {
      case absent
      case empty
      case newest(Date)
      case unreadable
    }

    static func newestExecutionJournalMtime(in workingDirectory: URL) -> JournalMtimeResult {
      let journalsDir = workingDirectory.appendingPathComponent(
        executionJournalsDirectoryName, isDirectory: true
      )
      let fd = Darwin.open(journalsDir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard fd >= 0 else {
        return errno == ENOENT ? .absent : .unreadable
      }
      defer { Darwin.close(fd) }
      var dirStat = stat()
      guard fstat(fd, &dirStat) == 0, (dirStat.st_mode & S_IFMT) == S_IFDIR else {
        return .unreadable
      }
      let listing = Darwin.dup(fd)
      guard listing >= 0, let stream = fdopendir(listing) else {
        if listing >= 0 { Darwin.close(listing) }
        return .unreadable
      }
      defer { closedir(stream) }

      var newest: Date?
      while true {
        errno = 0
        guard let entry = readdir(stream) else {
          if errno != 0 {
            return .unreadable
          }
          break
        }
        let name = withUnsafeBytes(of: entry.pointee.d_name) {
          String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
        }
        if name == "." || name == ".." { continue }
        var itemStat = stat()
        guard fstatat(fd, name, &itemStat, AT_SYMLINK_NOFOLLOW) == 0 else {
          return .unreadable
        }
        let modified = modificationDate(from: itemStat)
        if let existing = newest {
          if modified > existing { newest = modified }
        } else {
          newest = modified
        }
      }
      if let newest {
        return .newest(newest)
      }
      return .empty
    }

    /// Returns true if a root-owned (non-group/world-writable), pre-boot
    /// (`mtime < bootTime`) execution journal in `execution-journals/<64-hex>.jsonl`
    /// proves that an earlier Omarchy installer attempt started shrinking this
    /// exact macOS partition by `geometry.trappedBytes` (`± 4 KiB`) and stopped
    /// before `apfs-target-prepared` completed.
    static func hasMatchingPreBootResizeJournal(
      for geometry: TrappedSpaceGeometry,
      before bootTime: Date,
      in workingDirectory: URL,
      owner: uid_t = 0
    ) -> Bool {
      let journalsDir = workingDirectory.appendingPathComponent(
        executionJournalsDirectoryName, isDirectory: true
      )
      let folder = Darwin.open(journalsDir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard folder >= 0 else { return false }
      defer { Darwin.close(folder) }
      var dirStat = stat()
      guard fstat(folder, &dirStat) == 0,
        (dirStat.st_mode & S_IFMT) == S_IFDIR,
        dirStat.st_uid == owner,
        dirStat.st_mode & 0o022 == 0
      else { return false }
      let listing = Darwin.dup(folder)
      guard listing >= 0, let stream = fdopendir(listing) else {
        if listing >= 0 { Darwin.close(listing) }
        return false
      }
      defer { closedir(stream) }

      var journals = [String]()
      while let entry = readdir(stream) {
        let name = withUnsafeBytes(of: entry.pointee.d_name) {
          String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
        }
        if name.range(of: #"\A[a-f0-9]{64}\.jsonl\z"#, options: .regularExpression) != nil {
          journals.append(name)
        }
        guard journals.count <= 128 else { return false }
      }
      for name in journals.sorted() {
        let fileFD = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fileFD >= 0 else { continue }
        defer { Darwin.close(fileFD) }
        guard
          let transcript = readAllBytes(
            from: fileFD,
            maxBytes: 4 << 20,
            requiredOwner: owner,
            requireModifiedBefore: bootTime
          )
        else { continue }
        if transcriptMatchesTrappedResize(transcript, geometry: geometry) {
          return true
        }
      }
      return false
    }

    static func transcriptMatchesTrappedResize(
      _ data: Data,
      geometry: TrappedSpaceGeometry
    ) -> Bool {
      guard let envelopes = try? EngineTranscriptDecoder().decode(data) else {
        return false
      }
      var inventory: EngineInventoryMessage?
      var plan: EnginePlanMessage?
      var sawAPFSPreparationStarted = false
      for envelope in envelopes {
        switch envelope.message {
        case .inspection:
          break
        case .inventory(let inv):
          inventory = inv
        case .plan(let msg):
          plan = msg
        case .event(let event):
          if event.name == "apfs_preparation_started" {
            sawAPFSPreparationStarted = true
          }
        case .checkpoint, .completion:
          // Any checkpoint (including apfs-target-prepared) or completion means
          // this journal did not stall during the macOS APFS shrink.
          return false
        }
      }
      guard sawAPFSPreparationStarted,
        let inventory,
        let plan,
        plan.candidateKind == "resize",
        plan.storeIdentifier == geometry.disk,
        plan.sourceIdentifier == geometry.partitionIdentifier,
        inventory.systemStoreIdentifier == geometry.disk,
        let candidate = inventory.candidates.first(where: {
          $0.kind == "resize" && $0.sourceIdentifier == geometry.partitionIdentifier
        }),
        candidate.offsetBytes == geometry.partitionOffset,
        candidate.lengthBytes == geometry.partitionBytes
      else {
        return false
      }
      let trapped = geometry.trappedBytes
      let diff =
        plan.lengthBytes >= trapped ? plan.lengthBytes - trapped : trapped - plan.lengthBytes
      return diff <= journalGeometryToleranceBytes
    }

    enum ObservationReadResult: Equatable {
      case present(TrappedSpaceObservation)
      case absent
      case unreadable
    }

    static func readTrappedObservation(in workingDirectory: URL) -> ObservationReadResult {
      let url = workingDirectory.appendingPathComponent(
        trappedObservationFileName, isDirectory: false
      )
      switch readSmallRegularFile(at: url, maxBytes: 4096) {
      case .absent:
        return .absent
      case .unreadable:
        return .unreadable
      case .data(let data):
        guard
          let decoded = try? JSONDecoder().decode(TrappedSpaceObservation.self, from: data),
          let normalizedUUID = normalizeUUID(decoded.bootSessionUUID),
          !decoded.storeUUID.isEmpty,
          decoded.partitionBytes > 0,
          decoded.containerCeilingBytes > 0,
          decoded.containerCeilingBytes < decoded.partitionBytes
        else {
          return .unreadable
        }
        return .present(
          TrappedSpaceObservation(
            bootSessionUUID: normalizedUUID,
            storeUUID: decoded.storeUUID,
            partitionBytes: decoded.partitionBytes,
            containerCeilingBytes: decoded.containerCeilingBytes
          )
        )
      }
    }

    static func writeTrappedObservation(
      _ observation: TrappedSpaceObservation,
      in workingDirectory: URL
    ) throws {
      guard let normalizedUUID = normalizeUUID(observation.bootSessionUUID),
        !observation.storeUUID.isEmpty,
        observation.partitionBytes > 0,
        observation.containerCeilingBytes > 0,
        observation.containerCeilingBytes < observation.partitionBytes
      else {
        throw AppleSiliconHostInspectionError.invalidHardwareProperty("trapped-space-observation")
      }
      let canonical = TrappedSpaceObservation(
        bootSessionUUID: normalizedUUID,
        storeUUID: observation.storeUUID,
        partitionBytes: observation.partitionBytes,
        containerCeilingBytes: observation.containerCeilingBytes
      )
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      let data = try encoder.encode(canonical)
      let url = workingDirectory.appendingPathComponent(
        trappedObservationFileName, isDirectory: false
      )
      try writeRemovalRecord(data, to: url, in: workingDirectory)
      _ = Darwin.chmod(url.path, S_IRUSR | S_IWUSR)
    }

    static func clearTrappedObservation(in workingDirectory: URL) throws {
      try unlinkAndSyncFile(named: trappedObservationFileName, in: workingDirectory)
    }
  }

  /// Injectable safety seam guarding `Remove Omarchy` against concurrent APFS
  /// resizes and same-boot trapped-space repair attempts.
  protocol RemovalHostSafetyProbing: Sendable {
    func hasActiveResizeProcess() -> Bool
    func requireRebootBeforeTrappedSpaceRecovery(for geometry: TrappedSpaceGeometry) throws
  }

  struct SystemRemovalHostSafetyProbe: RemovalHostSafetyProbing {
    let workingDirectory: URL?
    let activeResizeDetector: ActiveAPFSResizeDetector
    let readBootSessionUUID: @Sendable () throws -> String
    let readBootTime: @Sendable () throws -> Date
    let readMarker: @Sendable (URL) -> InstallBootSessionMarker.MarkerReadResult
    let readNewestJournalMtime: @Sendable (URL) -> InstallBootSessionMarker.JournalMtimeResult
    let matchesPreBootJournal: @Sendable (TrappedSpaceGeometry, Date, URL) -> Bool
    let readObservation: @Sendable (URL) -> InstallBootSessionMarker.ObservationReadResult
    let writeObservation: @Sendable (TrappedSpaceObservation, URL) throws -> Void

    init(
      workingDirectory: URL? = nil,
      activeResizeDetector: ActiveAPFSResizeDetector = ActiveAPFSResizeDetector(),
      expectedJournalOwner: uid_t = 0,
      readBootSessionUUID: @escaping @Sendable () throws -> String =
        InstallBootSessionMarker.currentBootSessionUUID,
      readBootTime: @escaping @Sendable () throws -> Date =
        InstallBootSessionMarker.currentBootTime,
      readMarker: @escaping @Sendable (URL) -> InstallBootSessionMarker.MarkerReadResult =
        InstallBootSessionMarker.read(in:),
      readNewestJournalMtime:
        @escaping @Sendable (URL) -> InstallBootSessionMarker.JournalMtimeResult =
        InstallBootSessionMarker.newestExecutionJournalMtime(in:),
      matchesPreBootJournal: (@Sendable (TrappedSpaceGeometry, Date, URL) -> Bool)? = nil,
      readObservation:
        @escaping @Sendable (URL) -> InstallBootSessionMarker.ObservationReadResult =
        InstallBootSessionMarker.readTrappedObservation(in:),
      writeObservation: @escaping @Sendable (TrappedSpaceObservation, URL) throws -> Void = {
        observation, directory in
        try InstallBootSessionMarker.writeTrappedObservation(observation, in: directory)
      }
    ) {
      self.workingDirectory = workingDirectory
      self.activeResizeDetector = activeResizeDetector
      self.readBootSessionUUID = readBootSessionUUID
      self.readBootTime = readBootTime
      self.readMarker = readMarker
      self.readNewestJournalMtime = readNewestJournalMtime
      self.matchesPreBootJournal =
        matchesPreBootJournal
        ?? { geometry, bootTime, directory in
          InstallBootSessionMarker.hasMatchingPreBootResizeJournal(
            for: geometry,
            before: bootTime,
            in: directory,
            owner: expectedJournalOwner
          )
        }
      self.readObservation = readObservation
      self.writeObservation = writeObservation
    }

    func hasActiveResizeProcess() -> Bool {
      activeResizeDetector.hasActiveResizeProcess()
    }

    func requireRebootBeforeTrappedSpaceRecovery(for geometry: TrappedSpaceGeometry) throws {
      guard !geometry.disk.isEmpty,
        !geometry.partitionIdentifier.isEmpty,
        !geometry.storeUUID.isEmpty,
        geometry.partitionBytes > 0,
        geometry.containerCeilingBytes > 0,
        geometry.containerCeilingBytes < geometry.partitionBytes
      else {
        throw RemovalFailure(message: RemovalText.rebootStateUnverifiable)
      }

      let currentUUID: String
      do {
        guard let normalized = InstallBootSessionMarker.normalizeUUID(try readBootSessionUUID())
        else {
          throw RemovalFailure(message: RemovalText.rebootStateUnverifiable)
        }
        currentUUID = normalized
      } catch let failure as RemovalFailure {
        throw failure
      } catch {
        throw RemovalFailure(message: RemovalText.rebootStateUnverifiable)
      }

      let bootTime: Date
      do {
        bootTime = try readBootTime()
      } catch {
        throw RemovalFailure(message: RemovalText.rebootStateUnverifiable)
      }

      guard let workingDirectory else {
        throw RemovalFailure(message: RemovalText.rebootStateUnverifiable)
      }

      // Veto 1: any install run on this boot refuses trapped-space recovery.
      switch readMarker(workingDirectory) {
      case .present(let rawMarkerUUID):
        guard let markerUUID = InstallBootSessionMarker.normalizeUUID(rawMarkerUUID) else {
          throw RemovalFailure(message: RemovalText.rebootStateUnverifiable)
        }
        if markerUUID == currentUUID {
          throw RemovalFailure(message: RemovalText.restartRequiredBeforeTrappedSpaceRecovery)
        }
      case .unreadable:
        throw RemovalFailure(message: RemovalText.rebootStateUnverifiable)
      case .absent:
        break
      }

      // Veto 2: any file modified in execution-journals/ on or after bootTime
      // refuses trapped-space recovery (even if the boot marker is absent/stale).
      switch readNewestJournalMtime(workingDirectory) {
      case .absent, .empty:
        break
      case .unreadable:
        throw RemovalFailure(message: RemovalText.rebootStateUnverifiable)
      case .newest(let modified):
        guard bootTime > modified else {
          throw RemovalFailure(message: RemovalText.restartRequiredBeforeTrappedSpaceRecovery)
        }
      }

      // Corrupted or tampered observation files fail closed before any positive proof.
      let observationResult = readObservation(workingDirectory)
      let existingObservation: TrappedSpaceObservation?
      switch observationResult {
      case .unreadable:
        throw RemovalFailure(message: RemovalText.rebootStateUnverifiable)
      case .present(let observation):
        if observation.matches(geometry), observation.bootSessionUUID != currentUUID {
          return
        }
        existingObservation = observation
      case .absent:
        existingObservation = nil
      }

      // Single-reboot proof for Omarchy installer stalls: authorize on the first
      // post-reboot attempt when a root-owned pre-boot execution journal proves
      // an earlier installer attempt started shrinking this exact partition by
      // `P - C` (± 4 KiB) without completing `apfs-target-prepared`.
      if matchesPreBootJournal(geometry, bootTime, workingDirectory) {
        return
      }

      // Fallback for external/unknown trapped geometry (for example a stalled
      // Disk Utility or manual diskutil resize): record the observed geometry
      // durably on this boot and require one clean restart before repair.
      if let existingObservation,
        existingObservation.matches(geometry),
        existingObservation.bootSessionUUID == currentUUID
      {
        throw RemovalFailure(message: RemovalText.restartRequiredBeforeTrappedSpaceRecovery)
      }
      let observation = TrappedSpaceObservation(
        bootSessionUUID: currentUUID,
        storeUUID: geometry.storeUUID,
        partitionBytes: geometry.partitionBytes,
        containerCeilingBytes: geometry.containerCeilingBytes
      )
      do {
        try writeObservation(observation, workingDirectory)
      } catch {
        throw RemovalFailure(message: RemovalText.rebootStateUnverifiable)
      }
      throw RemovalFailure(message: RemovalText.restartRequiredBeforeTrappedSpaceRecovery)
    }
  }

  /// Deterministic test double for `RemovalHostSafetyProbing`.
  struct StubRemovalHostSafetyProbe: RemovalHostSafetyProbing {
    var activeResize: Bool
    var rebootFailure: RemovalFailure?

    init(activeResize: Bool = false, rebootFailure: RemovalFailure? = nil) {
      self.activeResize = activeResize
      self.rebootFailure = rebootFailure
    }

    func hasActiveResizeProcess() -> Bool { activeResize }

    func requireRebootBeforeTrappedSpaceRecovery(for geometry: TrappedSpaceGeometry) throws {
      _ = geometry
      if let rebootFailure { throw rebootFailure }
    }
  }
#endif
