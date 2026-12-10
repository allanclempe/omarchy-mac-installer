#if os(macOS)
  import Darwin
  import Foundation

  /// Exact macOS APFS trapped-space geometry (`P > C`) bound to a store UUID so
  /// reboot authorization proves a reboot occurred since *this* geometry existed,
  /// never reusing unrelated older helper markers after a same-boot external resize.
  struct TrappedSpaceGeometry: Equatable, Sendable, Codable {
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

    var geometry: TrappedSpaceGeometry {
      TrappedSpaceGeometry(
        storeUUID: storeUUID,
        partitionBytes: partitionBytes,
        containerCeilingBytes: containerCeilingBytes
      )
    }
  }

  /// Reads and writes `<workingDirectory>/last-install-boot-session` and
  /// `<workingDirectory>/trapped-space-observation.json` so both `Remove Omarchy`
  /// trapped-space recovery and PR 2 engine retries can prove whether the Mac
  /// has rebooted since the resize that produced the current geometry.
  enum InstallBootSessionMarker {
    static let fileName = "last-install-boot-session"
    static let previousFileName = "previous-install-boot-session"
    static let trappedObservationFileName = "trapped-space-observation.json"
    static let executionJournalsDirectoryName = "execution-journals"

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
      try writeValue(normalized, toFileNamed: fileName, in: workingDirectory)
    }

    /// Rotates the prior `last-install-boot-session` value into
    /// `previous-install-boot-session` before recording the current boot
    /// session UUID in `last-install-boot-session`. This preserves the
    /// previous boot identity for PR 2 engine resume checks while still
    /// stamping `last-install-boot-session` immediately for `Remove Omarchy`.
    static func rotateAndWrite(uuid: String, in workingDirectory: URL) throws {
      guard let normalized = normalizeUUID(uuid) else {
        throw AppleSiliconHostInspectionError.invalidHardwareProperty("kern.bootsessionuuid")
      }
      let previousValue: String
      switch read(in: workingDirectory) {
      case .present(let existing):
        previousValue = existing
      case .absent:
        previousValue = "absent"
      case .unreadable:
        previousValue = "unreadable"
      }
      try writeValue(previousValue, toFileNamed: previousFileName, in: workingDirectory)
      try writeValue(normalized, toFileNamed: fileName, in: workingDirectory)
    }

    private static func writeValue(
      _ value: String,
      toFileNamed name: String,
      in workingDirectory: URL
    ) throws {
      let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else {
        throw AppleSiliconHostInspectionError.invalidHardwareProperty("kern.bootsessionuuid")
      }
      let markerURL = workingDirectory.appendingPathComponent(name, isDirectory: false)
      try writeRemovalRecord(Data((trimmed + "\n").utf8), to: markerURL, in: workingDirectory)
      _ = Darwin.chmod(markerURL.path, S_IRUSR | S_IWUSR)
    }

    enum MarkerReadResult: Equatable {
      case present(String)
      case absent
      case unreadable
    }

    static func read(in workingDirectory: URL) -> MarkerReadResult {
      readMarkerFile(named: fileName, in: workingDirectory)
    }

    private static func readMarkerFile(
      named name: String,
      in workingDirectory: URL
    ) -> MarkerReadResult {
      let markerURL = workingDirectory.appendingPathComponent(name, isDirectory: false)
      let fd = Darwin.open(markerURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
      guard fd >= 0 else {
        return errno == ENOENT ? .absent : .unreadable
      }
      defer { Darwin.close(fd) }
      var status = stat()
      guard fstat(fd, &status) == 0,
        (status.st_mode & S_IFMT) == S_IFREG,
        status.st_size > 0,
        status.st_size <= 256
      else {
        return .unreadable
      }
      var buffer = [UInt8](repeating: 0, count: Int(status.st_size))
      let count = buffer.withUnsafeMutableBytes {
        Darwin.read(fd, $0.baseAddress, Int(status.st_size))
      }
      guard count == Int(status.st_size) else { return .unreadable }
      let raw = String(decoding: buffer, as: UTF8.self)
      guard let normalized = normalizeUUID(raw) else { return .unreadable }
      return .present(normalized)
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
        let modified = Date(
          timeIntervalSince1970: TimeInterval(itemStat.st_mtimespec.tv_sec)
            + TimeInterval(itemStat.st_mtimespec.tv_nsec) / 1_000_000_000
        )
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

    enum ObservationReadResult: Equatable {
      case present(TrappedSpaceObservation)
      case absent
      case unreadable
    }

    static func readTrappedObservation(in workingDirectory: URL) -> ObservationReadResult {
      let url = workingDirectory.appendingPathComponent(
        trappedObservationFileName, isDirectory: false
      )
      let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
      guard fd >= 0 else {
        return errno == ENOENT ? .absent : .unreadable
      }
      defer { Darwin.close(fd) }
      var status = stat()
      guard fstat(fd, &status) == 0,
        (status.st_mode & S_IFMT) == S_IFREG,
        status.st_size > 0,
        status.st_size <= 4096
      else {
        return .unreadable
      }
      var buffer = [UInt8](repeating: 0, count: Int(status.st_size))
      let count = buffer.withUnsafeMutableBytes {
        Darwin.read(fd, $0.baseAddress, Int(status.st_size))
      }
      guard count == Int(status.st_size),
        let decoded = try? JSONDecoder().decode(TrappedSpaceObservation.self, from: Data(buffer)),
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
    let readObservation: @Sendable (URL) -> InstallBootSessionMarker.ObservationReadResult
    let writeObservation: @Sendable (TrappedSpaceObservation, URL) throws -> Void

    init(
      workingDirectory: URL? = nil,
      activeResizeDetector: ActiveAPFSResizeDetector = ActiveAPFSResizeDetector(),
      readBootSessionUUID: @escaping @Sendable () throws -> String =
        InstallBootSessionMarker.currentBootSessionUUID,
      readBootTime: @escaping @Sendable () throws -> Date =
        InstallBootSessionMarker.currentBootTime,
      readMarker: @escaping @Sendable (URL) -> InstallBootSessionMarker.MarkerReadResult =
        InstallBootSessionMarker.read(in:),
      readNewestJournalMtime:
        @escaping @Sendable (URL) -> InstallBootSessionMarker.JournalMtimeResult =
        InstallBootSessionMarker.newestExecutionJournalMtime(in:),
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
      self.readObservation = readObservation
      self.writeObservation = writeObservation
    }

    func hasActiveResizeProcess() -> Bool {
      activeResizeDetector.hasActiveResizeProcess()
    }

    func requireRebootBeforeTrappedSpaceRecovery(for geometry: TrappedSpaceGeometry) throws {
      guard !geometry.storeUUID.isEmpty,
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

      // Exact geometry-bound reboot proof: authorize trapped-space recovery
      // ONLY when this exact (storeUUID, partitionBytes, containerCeilingBytes)
      // was already recorded on an earlier boot (`bootSessionUUID != currentUUID`).
      // Pre-resize install logs cannot prove when an observed geometry arose, so
      // any first-seen or changed trapped geometry is recorded durably for the
      // current boot and requires a clean restart before repair.
      switch readObservation(workingDirectory) {
      case .unreadable:
        throw RemovalFailure(message: RemovalText.rebootStateUnverifiable)
      case .present(let observation):
        if observation.geometry == geometry {
          if observation.bootSessionUUID == currentUUID {
            throw RemovalFailure(message: RemovalText.restartRequiredBeforeTrappedSpaceRecovery)
          }
          return
        }
      case .absent:
        break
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
