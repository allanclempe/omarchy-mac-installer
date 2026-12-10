#if os(macOS)
  import Darwin
  import Foundation

  public enum BoundedProcessError: Error, Equatable, Sendable {
    case setupFailed
    case timedOut(TimeInterval)
    case nonZeroExit(status: Int32, stderrLastLine: String?)
    case outputTruncated
  }

  /// Runs a fixed executable with concurrent bounded stdout/stderr draining and
  /// an optional wall-clock timeout. Timed-out processes receive SIGTERM, then
  /// SIGKILL after 500 ms if they do not exit; if a child stays uninterruptible
  /// after 2 s, reaping is detached asynchronously so callers never wedge.
  public enum BoundedProcessRunner {
    public static let defaultEnvironment = [
      "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
      "LC_ALL": "C",
    ]

    public static func run(
      executable: String,
      arguments: [String],
      timeout: TimeInterval? = nil,
      outputLimit: Int = 8 * 1_024 * 1_024,
      errorLimit: Int = 16_384,
      environment: [String: String] = defaultEnvironment
    ) throws -> Data {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: executable)
      process.arguments = arguments
      process.environment = environment
      let outputPipe = Pipe()
      let errorPipe = Pipe()
      process.standardOutput = outputPipe
      process.standardError = errorPipe
      process.standardInput = FileHandle.nullDevice

      let output = BoundedStandardErrorCollector(limit: outputLimit)
      let errors = BoundedStandardErrorCollector(limit: errorLimit)
      do {
        try output.start(reading: outputPipe.fileHandleForReading)
        try errors.start(reading: errorPipe.fileHandleForReading)
      } catch {
        output.cancel()
        errors.cancel()
        throw BoundedProcessError.setupFailed
      }
      defer {
        output.cancel()
        errors.cancel()
      }

      let exited = DispatchSemaphore(value: 0)
      process.terminationHandler = { _ in exited.signal() }
      do {
        try process.run()
      } catch {
        throw BoundedProcessError.setupFailed
      }
      // Close parent's copies of the write ends so pipe EOF fires as soon as the
      // child exits (and cannot hang if any grandchild died cleanly).
      try? outputPipe.fileHandleForWriting.close()
      try? errorPipe.fileHandleForWriting.close()

      if let timeout {
        let nanoseconds = Int(max(0.01, timeout) * 1_000_000_000)
        if exited.wait(timeout: .now() + .nanoseconds(nanoseconds)) == .timedOut {
          let pid = process.processIdentifier
          process.terminate()
          var reaped = exited.wait(timeout: .now() + .milliseconds(500)) == .success
          if !reaped, pid > 0 {
            _ = Darwin.kill(pid, SIGKILL)
            reaped = exited.wait(timeout: .now() + .seconds(2)) == .success
          }
          if reaped {
            process.waitUntilExit()
          } else {
            // Uninterruptible child: never block the caller indefinitely after
            // SIGKILL; detach an asynchronous reaper and fail promptly.
            DispatchQueue.global(qos: .utility).async {
              process.waitUntilExit()
            }
          }
          throw BoundedProcessError.timedOut(timeout)
        }
      } else {
        exited.wait()
      }
      process.waitUntilExit()

      let result = output.finish()
      guard process.terminationReason == .exit, process.terminationStatus == 0 else {
        let lastLine = String(decoding: errors.finish().data, as: UTF8.self)
          .split(whereSeparator: \.isNewline)
          .map { $0.trimmingCharacters(in: .whitespaces) }
          .last { !$0.isEmpty }
        throw BoundedProcessError.nonZeroExit(
          status: process.terminationStatus,
          stderrLastLine: lastLine.map { String($0.prefix(300)) }
        )
      }
      guard !result.truncated else {
        throw BoundedProcessError.outputTruncated
      }
      return result.data
    }
  }
#endif
