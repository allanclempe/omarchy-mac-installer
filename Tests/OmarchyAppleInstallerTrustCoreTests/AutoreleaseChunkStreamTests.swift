#if os(macOS)
  import CryptoKit
  import Darwin
  import Foundation
  import XCTest

  @testable import OmarchyAppleInstallerTrustCore

  struct OpenRegularFileID: Hashable {
    let device: dev_t
    let inode: UInt64
  }

  /// Captures `(st_dev, st_ino)` for every currently open regular-file
  /// descriptor via `fstat`. Unlike `F_GETPATH`, `fstat` still identifies
  /// leaked descriptors whose files were already unlinked.
  func openRegularFileDescriptors() throws -> Set<OpenRegularFileID> {
    let entries = try FileManager.default.contentsOfDirectory(atPath: "/dev/fd")
    var result = Set<OpenRegularFileID>()
    for entry in entries {
      guard let descriptor = Int32(entry) else { continue }
      var status = stat()
      guard fstat(descriptor, &status) == 0,
        (status.st_mode & S_IFMT) == S_IFREG
      else { continue }
      result.insert(OpenRegularFileID(device: status.st_dev, inode: status.st_ino))
    }
    return result
  }

  final class AutoreleaseChunkStreamTests: XCTestCase {
    private enum StubError: Error, Equatable {
      case readFailed
      case bodyFailed
    }

    func testClosureReadOverloadStopsOnNilOrEmptyAndPropagatesErrors() throws {
      var chunks: [Data?] = [Data("abc".utf8), Data("defg".utf8), Data(), Data("ignored".utf8)]
      var received: [Data] = []
      try streamChunksAutoreleased(
        readNext: { chunks.removeFirst() },
        body: { chunk in received.append(chunk) }
      )
      XCTAssertEqual(received, [Data("abc".utf8), Data("defg".utf8)])

      var nilTerminated: [Data?] = [Data("one".utf8), nil, Data("ignored".utf8)]
      received.removeAll()
      try streamChunksAutoreleased(
        readNext: { nilTerminated.removeFirst() },
        body: { chunk in received.append(chunk) }
      )
      XCTAssertEqual(received, [Data("one".utf8)])

      XCTAssertThrowsError(
        try streamChunksAutoreleased(
          readNext: { throw StubError.readFailed },
          body: { _ in }
        )
      ) { error in
        XCTAssertEqual(error as? StubError, .readFailed)
      }

      var oneChunk: [Data?] = [Data("x".utf8), nil]
      XCTAssertThrowsError(
        try streamChunksAutoreleased(
          readNext: { oneChunk.removeFirst() },
          body: { _ in throw StubError.bodyFailed }
        )
      ) { error in
        XCTAssertEqual(error as? StubError, .bodyFailed)
      }
    }

    func test256MiBStreamingCopyAndHashKeepsPeakMemoryFootprintBounded() throws {
      let environment = ProcessInfo.processInfo.environment
      if let sourcePath = environment["OMARCHY_STREAM_TEST_SOURCE"],
        let destinationPath = environment["OMARCHY_STREAM_TEST_DEST"],
        let expectedDigest = environment["OMARCHY_STREAM_TEST_DIGEST"],
        let sizeString = environment["OMARCHY_STREAM_TEST_SIZE"],
        let payloadBytes = UInt64(sizeString)
      {
        try runMeasuredStreamCopy(
          sourceURL: URL(fileURLWithPath: sourcePath),
          destinationURL: URL(fileURLWithPath: destinationPath),
          payloadBytes: payloadBytes,
          expectedDigest: expectedDigest
        )
        return
      }

      let payloadBytes: UInt64 = 256 * 1_048_576
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "omarchy-stream-memory-\(UUID().uuidString.lowercased())",
        isDirectory: true
      )
      try FileManager.default.createDirectory(
        at: root,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      defer { try? FileManager.default.removeItem(at: root) }

      let beforeFDs = try openRegularFileDescriptors()
      let sourceURL = root.appendingPathComponent("source.bin")
      let destinationURL = root.appendingPathComponent("destination.bin")
      let expectedDigest = try writeLargeFile(at: sourceURL, byteCount: payloadBytes)
      XCTAssertEqual(
        try openRegularFileDescriptors().subtracting(beforeFDs),
        [],
        "Parent fixture writer leaked an open regular-file descriptor"
      )

      // Execute the 256 MiB stream in a fresh child xctest process so Mach's
      // monotonic `ledger_phys_footprint_peak` measures exclusively this run.
      let bundlePath = Bundle(for: Self.self).bundlePath
      guard let runnerPath = CommandLine.arguments.first,
        FileManager.default.isExecutableFile(atPath: runnerPath),
        FileManager.default.fileExists(atPath: bundlePath)
      else {
        XCTFail("Unable to locate xctest runner or test bundle for isolated footprint measurement")
        return
      }

      let child = Process()
      child.executableURL = URL(fileURLWithPath: runnerPath)
      child.arguments = [
        "-XCTest",
        "OmarchyAppleInstallerTrustCoreTests.AutoreleaseChunkStreamTests/test256MiBStreamingCopyAndHashKeepsPeakMemoryFootprintBounded",
        bundlePath,
      ]
      var childEnvironment = environment
      childEnvironment["OMARCHY_STREAM_TEST_SOURCE"] = sourceURL.path
      childEnvironment["OMARCHY_STREAM_TEST_DEST"] = destinationURL.path
      childEnvironment["OMARCHY_STREAM_TEST_DIGEST"] = expectedDigest
      childEnvironment["OMARCHY_STREAM_TEST_SIZE"] = String(payloadBytes)
      child.environment = childEnvironment

      let outputPipe = Pipe()
      child.standardOutput = outputPipe
      child.standardError = outputPipe
      try child.run()
      let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
      child.waitUntilExit()

      let outputText = String(decoding: outputData, as: UTF8.self)
      XCTAssertEqual(
        child.terminationStatus,
        0,
        "Isolated 256 MiB streaming child process failed (status \(child.terminationStatus)):\n\(outputText)"
      )
      XCTAssertTrue(
        outputText.contains("OMARCHY_STREAM_MEASURED_OK"),
        "Isolated child process did not complete measured streaming assertion:\n\(outputText)"
      )
    }

    func testStreamingArtifactFilesUseAutoreleaseChunkStreamWithoutFNoCache() throws {
      let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

      let helperPath = "Sources/OmarchyAppleInstaller/AutoreleaseChunkStream.swift"
      let helperSource = try String(
        contentsOf: packageRoot.appendingPathComponent(helperPath),
        encoding: .utf8
      )
      XCTAssertTrue(helperSource.contains("autoreleasepool {"))
      XCTAssertFalse(helperSource.contains("F_NOCACHE"))

      let expectations: [(path: String, expectedCalls: Int, allowedDirectReads: Int)] = [
        ("Sources/OmarchyAppleInstaller/EngineHandoffPackageImporter.swift", 1, 1),
        ("Sources/OmarchyAppleInstaller/ClosedEngineHandoffProcess.swift", 3, 0),
        ("Sources/OmarchyAppleInstaller/VerifiedArtifactStager.swift", 2, 0),
        ("Sources/OmarchyAppleInstaller/PinnedAsahiEngineExecutor.swift", 1, 0),
      ]
      for expectation in expectations {
        let content = try String(
          contentsOf: packageRoot.appendingPathComponent(expectation.path),
          encoding: .utf8
        )
        XCTAssertEqual(
          Self.occurrenceCount(of: "streamChunksAutoreleased(", in: content),
          expectation.expectedCalls,
          "\(expectation.path) should route all streaming loops through streamChunksAutoreleased"
        )
        XCTAssertEqual(
          Self.occurrenceCount(of: ".read(upToCount:", in: content),
          expectation.allowedDirectReads,
          "\(expectation.path) should not introduce unpooled FileHandle.read(upToCount:) loops"
        )
        XCTAssertFalse(
          content.contains("F_NOCACHE"),
          "\(expectation.path) must not disable page cache with F_NOCACHE"
        )
      }
    }

    private func runMeasuredStreamCopy(
      sourceURL: URL,
      destinationURL: URL,
      payloadBytes: UInt64,
      expectedDigest: String
    ) throws {
      guard
        FileManager.default.createFile(
          atPath: destinationURL.path,
          contents: nil,
          attributes: [.posixPermissions: 0o600]
        )
      else {
        throw CocoaError(.fileWriteUnknown)
      }
      defer { try? FileManager.default.removeItem(at: destinationURL) }

      let beforeFDs = try openRegularFileDescriptors()
      let before = try Self.memorySnapshot()
      var hasher = SHA256()
      var copiedBytes: UInt64 = 0
      do {
        let reader = try FileHandle(forReadingFrom: sourceURL)
        defer { try? reader.close() }
        let writer = try FileHandle(forWritingTo: destinationURL)
        defer { try? writer.close() }
        try streamChunksAutoreleased(from: reader) { chunk in
          try writer.write(contentsOf: chunk)
          hasher.update(data: chunk)
          copiedBytes += UInt64(chunk.count)
        }
        try writer.synchronize()
      }
      let after = try Self.memorySnapshot()
      XCTAssertEqual(
        try openRegularFileDescriptors().subtracting(beforeFDs),
        [],
        "Child 256 MiB stream leaked an open regular-file descriptor"
      )

      XCTAssertEqual(copiedBytes, payloadBytes)
      let digest = "sha256:" + hasher.finalize().map { String(format: "%02x", $0) }.joined()
      XCTAssertEqual(digest, expectedDigest)

      let budgetBytes: UInt64 = 64 * 1_048_576
      let retainedGrowth =
        after.physicalFootprint > before.physicalFootprint
        ? after.physicalFootprint - before.physicalFootprint
        : 0
      XCTAssertLessThan(
        retainedGrowth,
        budgetBytes,
        "Streaming 256 MiB retained \(retainedGrowth / 1_048_576) MiB of phys_footprint"
      )
      let peakAboveBaseline =
        after.peakPhysicalFootprint > before.physicalFootprint
        ? after.peakPhysicalFootprint - before.physicalFootprint
        : 0
      XCTAssertLessThan(
        peakAboveBaseline,
        budgetBytes,
        "Streaming 256 MiB had ledger_phys_footprint_peak \(peakAboveBaseline / 1_048_576) MiB above pre-stream phys_footprint"
      )
      print("OMARCHY_STREAM_MEASURED_OK")
    }

    private func writeLargeFile(at url: URL, byteCount: UInt64) throws -> String {
      guard
        FileManager.default.createFile(
          atPath: url.path,
          contents: nil,
          attributes: [.posixPermissions: 0o600]
        )
      else {
        throw CocoaError(.fileWriteUnknown)
      }
      let writer = try FileHandle(forWritingTo: url)
      defer { try? writer.close() }
      let block = Data(repeating: 0x5A, count: 1_048_576)
      var hasher = SHA256()
      var remaining = byteCount
      while remaining > 0 {
        try autoreleasepool {
          let step = Int(min(remaining, UInt64(block.count)))
          let slice = step == block.count ? block : block.prefix(step)
          try writer.write(contentsOf: slice)
          hasher.update(data: slice)
          remaining -= UInt64(step)
        }
      }
      try writer.synchronize()
      return "sha256:" + hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private struct TaskMemorySnapshot {
      let physicalFootprint: UInt64
      let peakPhysicalFootprint: UInt64
    }

    private static func memorySnapshot() throws -> TaskMemorySnapshot {
      var info = task_vm_info_data_t()
      var count = mach_msg_type_number_t(
        MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
      )
      let status = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
          task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
        }
      }
      guard status == KERN_SUCCESS else {
        throw CocoaError(.fileReadUnknown)
      }
      return TaskMemorySnapshot(
        physicalFootprint: info.phys_footprint,
        peakPhysicalFootprint: UInt64(max(0, info.ledger_phys_footprint_peak))
      )
    }

    private static func occurrenceCount(of needle: String, in haystack: String) -> Int {
      var count = 0
      var searchRange = haystack.startIndex..<haystack.endIndex
      while let range = haystack.range(of: needle, range: searchRange) {
        count += 1
        searchRange = range.upperBound..<haystack.endIndex
      }
      return count
    }
  }
#endif
