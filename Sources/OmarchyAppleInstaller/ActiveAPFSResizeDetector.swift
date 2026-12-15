#if os(macOS)
  import Darwin
  import Foundation

  /// A mutating `diskutil apfs resizeContainer` process currently running on the host.
  public struct ActiveAPFSResizeProcess: Equatable, Sendable {
    public let pid: pid_t
    public let startTime: Date?
    public let storeIdentifier: String
    /// Parsed decimal target byte size when present and non-zero (for example
    /// `diskutil apfs resizeContainer disk0s2 842663104512`); nil for `"0"` or
    /// unit-suffixed sizes like `"500g"`.
    public let targetBytes: UInt64?
    public let commandLine: String

    public init(
      pid: pid_t,
      startTime: Date?,
      storeIdentifier: String,
      targetBytes: UInt64?,
      commandLine: String
    ) {
      self.pid = pid
      self.startTime = startTime
      self.storeIdentifier = storeIdentifier
      self.targetBytes = targetBytes
      self.commandLine = commandLine
    }
  }

  public enum ActiveAPFSResizeDetectionResult: Equatable, Sendable {
    case none
    case active([ActiveAPFSResizeProcess], unreadablePIDs: Set<pid_t> = [])
    case probeFailed

    public var hasActiveOrUnknownResize: Bool {
      switch self {
      case .none: false
      case .active, .probeFailed: true
      }
    }

    public var firstActiveProcess: ActiveAPFSResizeProcess? {
      if case .active(let processes, _) = self {
        return processes.first
      }
      return nil
    }
  }

  /// Unprivileged, read-only detector for mutating `diskutil apfs resizeContainer`
  /// processes. Never calls `diskutil` and fails closed when `/bin/ps` cannot be
  /// read or when a running `diskutil` process has unreadable argv (`(diskutil)`).
  public struct ActiveAPFSResizeDetector: Sendable {
    private struct ProcessEntry {
      let pid: pid_t
      let startTime: Date?
      let arguments: String
    }

    private let runPS: @Sendable () throws -> String

    public init() {
      self.runPS = {
        let data = try BoundedProcessRunner.run(
          executable: "/bin/ps",
          arguments: ["-axo", "pid=,lstart=,args="],
          timeout: 15
        )
        return String(decoding: data, as: UTF8.self)
      }
    }

    init(runPS: @escaping @Sendable () throws -> String) {
      self.runPS = runPS
    }

    public func detect() -> ActiveAPFSResizeDetectionResult {
      guard let output = try? runPS() else {
        return .probeFailed
      }
      let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else {
        return .probeFailed
      }
      let entries = Self.parseProcessEntries(output)
      guard !entries.isEmpty else {
        return .probeFailed
      }
      var matches = [ActiveAPFSResizeProcess]()
      var unreadablePIDs = Set<pid_t>()
      for entry in entries {
        if let parsed = Self.parseMutatingResizeArguments(entry.arguments) {
          matches.append(
            ActiveAPFSResizeProcess(
              pid: entry.pid,
              startTime: entry.startTime,
              storeIdentifier: parsed.storeIdentifier,
              targetBytes: parsed.targetBytes,
              commandLine: entry.arguments
            )
          )
        } else if Self.isUnreadableDiskutilCommand(entry.arguments) {
          // Apple's `ps` prints `(diskutil)` when argv cannot be read (for
          // example transiently during exec/exit or restricted KERN_PROCARGS2).
          // Record the PID so active-process watchers treat it as unverifiable
          // rather than finished, and fail closed as `.probeFailed` when no
          // readable mutating resize is present.
          unreadablePIDs.insert(entry.pid)
        }
      }
      if !matches.isEmpty {
        return .active(matches, unreadablePIDs: unreadablePIDs)
      }
      return !unreadablePIDs.isEmpty ? .probeFailed : .none
    }

    public func hasActiveResizeProcess() -> Bool {
      detect().hasActiveOrUnknownResize
    }

    /// Returns true when process inspection fails, any `diskutil` process has
    /// unreadable argv (`(diskutil)`), or any mutating `diskutil` command used
    /// by `prepare_target` (`apfs resizeContainer`, `addPartition`, or
    /// `apfs updatePreboot`) is currently running.
    public func hasActiveAPFSPreparationProcess() -> Bool {
      guard let output = try? runPS() else {
        return true
      }
      let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else {
        return true
      }
      let entries = Self.parseProcessEntries(output)
      guard !entries.isEmpty else {
        return true
      }
      for entry in entries {
        if Self.parseMutatingResizeArguments(entry.arguments) != nil
          || Self.isMutatingAddPartitionArguments(entry.arguments)
          || Self.isMutatingUpdatePrebootArguments(entry.arguments)
          || Self.isUnreadableDiskutilCommand(entry.arguments)
        {
          return true
        }
      }
      return false
    }

    private static func isUnreadableDiskutilCommand(_ commandLine: String) -> Bool {
      commandLine.trimmingCharacters(in: .whitespaces) == "(diskutil)"
    }

    private static func parseProcessEntries(
      _ output: String,
      timeZone: TimeZone = .current
    ) -> [ProcessEntry] {
      let formatter = DateFormatter()
      formatter.locale = Locale(identifier: "en_US_POSIX")
      formatter.timeZone = timeZone
      formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"

      var entries = [ProcessEntry]()
      for rawLine in output.split(whereSeparator: \.isNewline) {
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { continue }
        // Format: <pid> <Weekday> <Mon> <DD> <HH:MM:SS> <YYYY> <args...>
        var tokens = [Substring]()
        var index = trimmed.startIndex
        while tokens.count < 6 && index < trimmed.endIndex {
          while index < trimmed.endIndex && trimmed[index].isWhitespace {
            index = trimmed.index(after: index)
          }
          guard index < trimmed.endIndex else { break }
          let start = index
          while index < trimmed.endIndex && !trimmed[index].isWhitespace {
            index = trimmed.index(after: index)
          }
          tokens.append(trimmed[start..<index])
        }
        guard tokens.count == 6, let pid = pid_t(tokens[0]), pid > 0 else { continue }
        while index < trimmed.endIndex && trimmed[index].isWhitespace {
          index = trimmed.index(after: index)
        }
        let arguments = String(trimmed[index...])
        guard !arguments.isEmpty else { continue }
        let startString = tokens[1...5].joined(separator: " ")
        let startTime = formatter.date(from: startString)
        entries.append(ProcessEntry(pid: pid, startTime: startTime, arguments: arguments))
      }
      return entries
    }

    /// Matches tokenized argv of a mutating `diskutil [quiet] apfs resizeContainer`
    /// invocation, excluding only read-only `... resizeContainer <dev> limits`
    /// queries (where `limits` is the size operand, not a trailing partition name)
    /// and unrelated binaries whose arguments happen to mention `resizeContainer`.
    public static func parseMutatingResizeArguments(
      _ commandLine: String
    ) -> (storeIdentifier: String, targetBytes: UInt64?)? {
      let tokens = commandLine.split(whereSeparator: \.isWhitespace).map(String.init)
      guard tokens.count >= 5 else { return nil }
      let executableName = tokens[0].split(separator: "/").last.map(String.init) ?? tokens[0]
      guard executableName == "diskutil" else { return nil }
      var index = 1
      if index < tokens.count && tokens[index].lowercased() == "quiet" {
        index += 1
      }
      guard tokens.count >= index + 4 else { return nil }
      let verb = tokens[index].lowercased()
      guard verb == "apfs" || verb == "ap" else { return nil }
      guard tokens[index + 1].lowercased() == "resizecontainer" else { return nil }
      let rawStore = tokens[index + 2]
      let storeIdentifier =
        rawStore.hasPrefix("/dev/") ? String(rawStore.dropFirst(5)) : rawStore
      guard !storeIdentifier.isEmpty else { return nil }
      let sizeToken = tokens[index + 3]
      guard sizeToken.lowercased() != "limits" else { return nil }
      let targetBytes: UInt64?
      if !sizeToken.isEmpty,
        sizeToken.allSatisfy({ $0.isASCII && $0.isNumber }),
        let parsed = UInt64(sizeToken),
        parsed > 0
      {
        targetBytes = parsed
      } else {
        targetBytes = nil
      }
      return (storeIdentifier, targetBytes)
    }

    /// Matches tokenized argv of a mutating `diskutil [quiet] addPartition`
    /// invocation.
    public static func isMutatingAddPartitionArguments(_ commandLine: String) -> Bool {
      let tokens = commandLine.split(whereSeparator: \.isWhitespace).map(String.init)
      guard tokens.count >= 2 else { return false }
      let executableName = tokens[0].split(separator: "/").last.map(String.init) ?? tokens[0]
      guard executableName == "diskutil" else { return false }
      var index = 1
      if index < tokens.count && tokens[index].lowercased() == "quiet" {
        index += 1
      }
      guard index < tokens.count else { return false }
      return tokens[index].lowercased() == "addpartition"
    }

    /// Matches tokenized argv of a mutating `diskutil [quiet] apfs|ap updatePreboot`
    /// invocation.
    public static func isMutatingUpdatePrebootArguments(_ commandLine: String) -> Bool {
      let tokens = commandLine.split(whereSeparator: \.isWhitespace).map(String.init)
      guard tokens.count >= 3 else { return false }
      let executableName = tokens[0].split(separator: "/").last.map(String.init) ?? tokens[0]
      guard executableName == "diskutil" else { return false }
      var index = 1
      if index < tokens.count && tokens[index].lowercased() == "quiet" {
        index += 1
      }
      guard tokens.count >= index + 2 else { return false }
      let verb = tokens[index].lowercased()
      guard verb == "apfs" || verb == "ap" else { return false }
      return tokens[index + 1].lowercased() == "updatepreboot"
    }
  }
#endif
