import Foundation

@main struct Check {
  static func spin(_ seconds: Double) {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end { RunLoop.current.run(until: min(end, Date().addingTimeInterval(0.02))) }
  }
  static func main() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "aurora-log-check-" + UUID().uuidString)
    try FileManager.default.createDirectory(
      at: root, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let log = InstallerLog(directory: root)
    var publications = 0
    log.onChange = { publications += 1 }
    defer { log.onChange = nil }
    let saved = root.appendingPathComponent("saved-attempt.log")
    let command = CommandLog("$ fixture", log: log)
    command.output("first")
    command.output("first output\n")
    command.output("first output\n")  // A repeated PTY snapshot must not duplicate output.
    try require(
      log.fullText() == "\n$ fixture\nfirst output\n",
      "cumulative output must be appended exactly once")
    log.persist(to: saved)
    let inode =
      try FileManager.default.attributesOfItem(atPath: saved.path)[.systemFileNumber] as! NSNumber
    let started = Date()
    let chunk = String(repeating: "readable log output 0123456789\n", count: 32)
    let count = 20000
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
      for _ in 0..<count { log.appendOutput(chunk) }
      log.appendOutput("END OF FIRST ATTEMPT\n")
      group.leave()
    }
    while group.wait(timeout: .now()) != .success { spin(0.02) }
    spin(0.3)
    let elapsed = Date().timeIntervalSince(started)
    let expected =
      "\n$ fixture\nfirst output\n" + String(repeating: chunk, count: count)
      + "END OF FIRST ATTEMPT\n"
    try require(log.fullText() == expected, "full file must retain every chunk")
    try require(
      log.text.utf8.count <= log.displayLimit && log.truncated, "live view must remain bounded")
    try require(log.text.hasSuffix("END OF FIRST ATTEMPT\n"), "live view must contain final output")
    try require(publications <= Int(ceil(elapsed / 0.2)) + 3, "updates must be coalesced")
    let afterInode =
      try FileManager.default.attributesOfItem(atPath: saved.path)[.systemFileNumber] as! NSNumber
    try require(inode == afterInode, "appending must not rewrite the log file")
    let permissions =
      try FileManager.default.attributesOfItem(atPath: saved.path)[.posixPermissions] as! NSNumber
    try require(permissions.intValue & 0o777 == 0o600, "saved log must stay private")
    log.appendOutput("QUEUED OLD OUTPUT\n")
    log.beginAttempt()
    log.appendOutput("SECOND ATTEMPT\n")
    spin(0.3)
    try require(
      log.text == "SECOND ATTEMPT\n" && !log.truncated,
      "queued updates must not restore an old attempt")
    try require(log.fullText() == "SECOND ATTEMPT\n", "new attempt must start a separate full log")
    let previous = try String(contentsOf: saved, encoding: .utf8)
    try require(
      previous == expected + "QUEUED OLD OUTPUT\n", "retry must leave the previous saved log intact"
    )
    // Resuming into an existing operation log must append in place without error
    // and tighten looser permissions back to 0600.
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: saved.path)
    let tempFilesBefore = try FileManager.default.contentsOfDirectory(atPath: root.path)
      .filter { $0.hasPrefix("aurora-installer-") }
    try require(tempFilesBefore.count == 1, "expected one temporary log for the second attempt")
    log.persist(to: saved)
    log.appendOutput("AFTER RESUME\n")
    spin(0.3)
    try require(
      !log.text.contains("Log storage error:"),
      "resuming into an existing log must not report a storage error")
    let resumedExpected = previous + "\n--- Resumed attempt ---\nSECOND ATTEMPT\nAFTER RESUME\n"
    try require(
      log.fullText() == resumedExpected,
      "resumed log must preserve prior output and append the new attempt")
    let resumedInode =
      try FileManager.default.attributesOfItem(atPath: saved.path)[.systemFileNumber] as! NSNumber
    try require(inode == resumedInode, "resumed log must append to the existing file in place")
    let resumedPermissions =
      try FileManager.default.attributesOfItem(atPath: saved.path)[.posixPermissions] as! NSNumber
    try require(
      resumedPermissions.intValue & 0o777 == 0o600, "resumed log must tighten permissions to 0600")
    let tempFilesAfter = try FileManager.default.contentsOfDirectory(atPath: root.path)
      .filter { $0.hasPrefix("aurora-installer-") }
    try require(tempFilesAfter.isEmpty, "temporary log must be removed after verified append")
    // A second writer trying to persist to the same locked log must fail closed.
    let contender = InstallerLog(directory: root)
    contender.appendOutput("CONTENDER\n")
    contender.persist(to: saved)
    var contenderFailed = false
    do { _ = try contender.fullText() } catch { contenderFailed = true }
    try require(contenderFailed, "concurrent persist to a locked log must fail closed")
    try require(
      try String(contentsOf: saved, encoding: .utf8) == resumedExpected,
      "locked log must remain untouched by a second writer")
    // Persisting to a symlink must fail closed without modifying the symlink target.
    let target = root.appendingPathComponent("target.log")
    try Data("UNTOUCHED\n".utf8).write(to: target)
    let symlink = root.appendingPathComponent("symlink.log")
    try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: target)
    let symlinkLog = InstallerLog(directory: root)
    symlinkLog.appendOutput("SHOULD NOT FOLLOW\n")
    symlinkLog.persist(to: symlink)
    var symlinkFailed = false
    do { _ = try symlinkLog.fullText() } catch { symlinkFailed = true }
    try require(symlinkFailed, "persisting through a symlink must record a storage error")
    try require(
      try String(contentsOf: target, encoding: .utf8) == "UNTOUCHED\n",
      "symlink target must remain untouched")
    // Persisting to a hard link must fail closed without mutating mode or contents.
    let linkedTarget = root.appendingPathComponent("linked-target.log")
    try Data("HARDLINK TARGET\n".utf8).write(to: linkedTarget)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o644], ofItemAtPath: linkedTarget.path)
    let hardlink = root.appendingPathComponent("hardlink.log")
    try FileManager.default.linkItem(at: linkedTarget, to: hardlink)
    let hardlinkLog = InstallerLog(directory: root)
    hardlinkLog.appendOutput("SHOULD NOT MUTATE HARDLINK\n")
    hardlinkLog.persist(to: hardlink)
    var hardlinkFailed = false
    do { _ = try hardlinkLog.fullText() } catch { hardlinkFailed = true }
    try require(hardlinkFailed, "persisting to a hard link must record a storage error")
    try require(
      try String(contentsOf: linkedTarget, encoding: .utf8) == "HARDLINK TARGET\n",
      "hardlink target contents must remain untouched")
    let linkedAttrs = try FileManager.default.attributesOfItem(atPath: linkedTarget.path)
    let linkedPerms = linkedAttrs[.posixPermissions] as! NSNumber
    try require(
      linkedPerms.intValue & 0o777 == 0o644,
      "hardlink target permissions must remain untouched")
    // Verify multi-chunk (>64 KiB) pre-persist copy and chunked verification.
    let multiChunkLog = InstallerLog(directory: root)
    let multiChunkPayload = String(repeating: "multichunk-persist-0123456789abcdef\n", count: 4000)
    multiChunkLog.appendOutput(multiChunkPayload)
    let multiChunkSaved = root.appendingPathComponent("multichunk.log")
    multiChunkLog.persist(to: multiChunkSaved)
    try require(
      try multiChunkLog.fullText() == multiChunkPayload,
      "multi-chunk pre-persist copy and verification must preserve exact payload")
    log.beginAttempt()
    log.appendOutput(String(repeating: "🦊éλ\n", count: 20000))
    spin(0.3)
    try require(
      log.text.utf8.count <= log.displayLimit && !log.text.contains("\u{FFFD}"),
      "tail clipping must preserve UTF-8")
    print(
      "PASS \(expected.utf8.count) bytes / \(count) chunks in \(String(format: "%.3f", elapsed))s; \(publications) UI publications; 64KiB display cap; complete append-only file; retry isolation; resumed persist append + symlink refusal; UTF-8; permissions"
    )
  }
  static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { fatalError(message) }
  }
}
