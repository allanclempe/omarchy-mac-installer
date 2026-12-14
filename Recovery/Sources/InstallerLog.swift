import Darwin
import Foundation

// Only sanitized command output enters this log. The file keeps the current
// attempt in full; the UI receives a bounded tail, at most five times a second.
final class InstallerLog {
  static let shared = InstallerLog()
  var onChange: (() -> Void)?
  private(set) var text = ""
  private(set) var truncated = false
  let displayLimit: Int
  private let directory: URL
  private let lock = NSLock()
  private var tail = Data()
  private var tailTruncated = false
  private var updateScheduled = false
  private var file: URL?
  private var handle: FileHandle?
  private var temporary = true
  private var storageError: String?

  init(directory: URL = FileManager.default.temporaryDirectory, displayLimit: Int = 64 * 1024) {
    self.directory = directory
    self.displayLimit = max(1024, displayLimit)
    beginAttempt()
  }
  deinit { try? handle?.close() }

  func beginAttempt() {
    lock.lock()
    defer { lock.unlock() }
    try? handle?.close()
    handle = nil
    tail.removeAll(keepingCapacity: true)
    tailTruncated = false
    storageError = nil
    temporary = true
    let path = directory.appendingPathComponent("aurora-installer-" + UUID().uuidString + ".log")
    file = path
    if FileManager.default.createFile(
      atPath: path.path, contents: nil, attributes: [.posixPermissions: 0o600])
    {
      do { handle = try FileHandle(forWritingTo: path) } catch {
        storageError = error.localizedDescription
      }
    } else {
      storageError = "Could not create the attempt log."
    }
    scheduleUpdateLocked()
  }

  func append(_ message: String) { appendOutput("\n" + message + "\n") }

  func appendOutput(_ output: String) {
    guard !output.isEmpty else { return }
    let bytes = Data(output.utf8)
    lock.lock()
    defer { lock.unlock() }
    do { try handle?.write(contentsOf: bytes) } catch { storageError = error.localizedDescription }
    tail.append(bytes)
    if tail.count > displayLimit {
      tail.removeFirst(tail.count - displayLimit)
      // Do not start the display in the middle of a UTF-8 character.
      while let first = tail.first, first & 0xc0 == 0x80 { tail.removeFirst() }
      tailTruncated = true
    }
    scheduleUpdateLocked()
  }

  func persist(to url: URL) {
    lock.lock()
    defer { lock.unlock() }
    guard let source = file, source != url else { return }
    do {
      try handle?.synchronize()
      let fm = FileManager.default
      let parentURL = url.deletingLastPathComponent()
      let filename = url.lastPathComponent
      guard !filename.isEmpty, filename != ".", filename != ".." else {
        throw CocoaError(.fileWriteInvalidFileName)
      }
      let dirFD = open(parentURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard dirFD >= 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
      defer { close(dirFD) }
      var dirInfo = stat()
      guard fstat(dirFD, &dirInfo) == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
      guard (dirInfo.st_mode & S_IFMT) == S_IFDIR, dirInfo.st_uid == geteuid(),
        (dirInfo.st_mode & 0o022) == 0
      else {
        throw CocoaError(.fileWriteNoPermission)
      }
      let openLockFlags = O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK
      var fd = openat(dirFD, filename, openLockFlags | O_CREAT | O_EXCL, 0o600)
      if fd < 0 && errno == EEXIST {
        fd = openat(dirFD, filename, openLockFlags)
      }
      guard fd >= 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
      let currentFlags = fcntl(fd, F_GETFL)
      guard currentFlags >= 0, fcntl(fd, F_SETFL, currentFlags & ~O_NONBLOCK) == 0 else {
        let code = Int(errno)
        close(fd)
        throw NSError(domain: NSPOSIXErrorDomain, code: code)
      }
      var info = stat()
      var pathInfo = stat()
      guard fstat(fd, &info) == 0,
        fstatat(dirFD, filename, &pathInfo, AT_SYMLINK_NOFOLLOW) == 0
      else {
        let code = Int(errno)
        close(fd)
        throw NSError(domain: NSPOSIXErrorDomain, code: code)
      }
      guard info.st_dev == pathInfo.st_dev, info.st_ino == pathInfo.st_ino,
        (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid()
      else {
        close(fd)
        throw CocoaError(.fileWriteInvalidFileName)
      }
      guard fchmod(fd, 0o600) == 0 else {
        let code = Int(errno)
        close(fd)
        throw NSError(domain: NSPOSIXErrorDomain, code: code)
      }
      let saved = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      var rollbackOffset: UInt64?
      do {
        let reader = try FileHandle(forReadingFrom: source)
        defer { try? reader.close() }
        let sourceSize = try reader.seekToEnd()
        try reader.seek(toOffset: 0)
        let offset = try saved.seekToEnd()
        rollbackOffset = offset
        let separator =
          (offset > 0 && sourceSize > 0)
          ? Data("\n--- Resumed attempt ---\n".utf8) : Data()
        if !separator.isEmpty { try saved.write(contentsOf: separator) }
        let chunkSize = 64 * 1024
        var copied: UInt64 = 0
        while copied < sourceSize {
          let remaining = Int(min(UInt64(chunkSize), sourceSize - copied))
          guard let chunk = try reader.read(upToCount: remaining), !chunk.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
          }
          try saved.write(contentsOf: chunk)
          copied += UInt64(chunk.count)
        }
        if !separator.isEmpty || sourceSize > 0 {
          try saved.synchronize()
          try saved.seek(toOffset: offset)
          if !separator.isEmpty {
            let actualSeparator = try readExact(from: saved, count: separator.count)
            guard actualSeparator == separator else { throw CocoaError(.fileReadCorruptFile) }
          }
          try reader.seek(toOffset: 0)
          var verified: UInt64 = 0
          while verified < sourceSize {
            let expected = try readExact(
              from: reader, count: Int(min(UInt64(chunkSize), sourceSize - verified)))
            let actual = try readExact(from: saved, count: expected.count)
            guard actual == expected else { throw CocoaError(.fileReadCorruptFile) }
            verified += UInt64(expected.count)
          }
          try saved.seekToEnd()
        }
      } catch {
        var failure: Error = error
        if let offset = rollbackOffset {
          if let length = off_t(exactly: offset) {
            if ftruncate(fd, length) != 0 {
              let code = Int(errno)
              failure = NSError(
                domain: NSPOSIXErrorDomain, code: code,
                userInfo: [
                  NSLocalizedDescriptionKey:
                    "\(error.localizedDescription) (rollback truncate failed: errno \(code))"
                ])
            }
          } else {
            failure = CocoaError(.fileWriteUnknown)
          }
        }
        try? saved.close()
        throw failure
      }
      try? handle?.close()
      handle = saved
      file = url
      // Only remove our temporary duplicate after verified persistence.
      if temporary { try? fm.removeItem(at: source) }
      temporary = false
    } catch { storageError = "Could not save the full log: " + error.localizedDescription }
    scheduleUpdateLocked()
  }

  private func readExact(from handle: FileHandle, count: Int) throws -> Data {
    var result = Data()
    result.reserveCapacity(count)
    while result.count < count {
      guard let chunk = try handle.read(upToCount: count - result.count), !chunk.isEmpty else {
        throw CocoaError(.fileReadCorruptFile)
      }
      result.append(chunk)
    }
    return result
  }

  func fullText() throws -> String {
    lock.lock()
    defer { lock.unlock() }
    if let storageError {
      throw NSError(
        domain: "AuroraInstallerLog", code: 1, userInfo: [NSLocalizedDescriptionKey: storageError])
    }
    guard let file else { return String(decoding: tail, as: UTF8.self) }
    return try String(contentsOf: file, encoding: .utf8)
  }

  private func scheduleUpdateLocked() {
    guard !updateScheduled else { return }
    updateScheduled = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
      guard let self else { return }
      self.lock.lock()
      // Read the latest state here, so queued callbacks cannot restore a
      // previous attempt or enqueue a copy of the whole log per chunk.
      let snapshot = String(decoding: self.tail, as: UTF8.self)
      let clipped = self.tailTruncated
      let error = self.storageError
      self.updateScheduled = false
      self.lock.unlock()
      let display = error.map { "Log storage error: " + $0 + "\n" + snapshot } ?? snapshot
      if self.text != display { self.text = display }
      if self.truncated != clipped { self.truncated = clipped }
      self.onChange?()
    }
  }
}

final class CommandLog {
  private let log: InstallerLog
  private var previous = ""
  init(_ heading: String, log: InstallerLog = .shared) {
    self.log = log
    log.append(heading)
  }
  func output(_ snapshot: String) {
    guard snapshot != previous else { return }
    if snapshot.hasPrefix(previous) {
      let delta = String(decoding: snapshot.utf8.dropFirst(previous.utf8.count), as: UTF8.self)
      log.appendOutput(delta)
    } else {
      // Preserve diagnostics if a producer revises its output instead
      // of returning the cumulative snapshots used by our PTY helper.
      log.append("[Command output revised]")
      log.appendOutput(snapshot)
    }
    previous = snapshot
  }
}
