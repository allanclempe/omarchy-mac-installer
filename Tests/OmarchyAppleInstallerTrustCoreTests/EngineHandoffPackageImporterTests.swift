#if os(macOS)
  import CryptoKit
  import Darwin
  import Foundation
  import XCTest

  @testable import OmarchyAppleInstallerTrustCore

  private enum RestoreImageCase {
    case valid
    case absent
    case renamed
    case changedInTransit
  }

  private final class ImportedByteObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0
    private var samples = 0
    func record(_ bytes: Int) {
      record(UInt64(max(0, bytes)))
    }
    func record(_ bytes: UInt64) {
      lock.lock()
      defer { lock.unlock() }
      value = max(value, bytes)
      samples += 1
    }
    var maximum: Int {
      lock.lock()
      defer { lock.unlock() }
      return Int(value)
    }
    var maximumBytes: UInt64 {
      lock.lock()
      defer { lock.unlock() }
      return value
    }
    var sampleCount: Int {
      lock.lock()
      defer { lock.unlock() }
      return samples
    }
  }

  final class EngineHandoffPackageImporterTests: XCTestCase {
    func testValidPackageIsRecopiedIntoPrivateHelperDirectory() throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let source = try openDirectory(fixture.source)
      defer { try? source.close() }

      let imported = try EngineHandoffPackageImporter().prepare(
        from: source,
        in: fixture.destination
      )
      defer { try? FileManager.default.removeItem(at: imported.packageURL) }

      XCTAssertEqual(try mode(imported.packageURL), 0o700)
      XCTAssertEqual(try mode(imported.engineURL), 0o400)
      XCTAssertEqual(try Data(contentsOf: imported.engineURL), fixture.engine)
      XCTAssertEqual(
        try Data(contentsOf: imported.metadataURL),
        fixture.metadata
      )
      XCTAssertEqual(
        try Data(contentsOf: imported.payloadURL),
        fixture.payload
      )

      try FileManager.default.removeItem(at: fixture.engineURL)
      try writePrivate(Data("changed!".utf8), to: fixture.engineURL)
      XCTAssertEqual(try Data(contentsOf: imported.engineURL), fixture.engine)

      // The app's decoder becomes a private, executable copy the user can't change.
      let decoder = try XCTUnwrap(imported.restoreImageURL)
      XCTAssertEqual(decoder.deletingLastPathComponent(), imported.packageURL)
      XCTAssertEqual(decoder.lastPathComponent, RestoreImageHelper.fileName)
      XCTAssertEqual(try mode(decoder), 0o500)
      XCTAssertEqual(try Data(contentsOf: decoder), Data("signed decoder".utf8))
    }

    func testRecoveryContainerIsImportedWithItsDigestAndRejectsUnsafeSource() throws {
      for mode in ["valid", "changed", "symlink", "fifo", "renamed", "oversize", "partial"] {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let bytes = Data("bounded recovery container".utf8)
        let archive = fixture.source.appendingPathComponent(NativeRecoveryTemplate.archiveFileName)
        try writePrivate(bytes, to: archive)
        let manifestURL = fixture.source.appendingPathComponent("manifest.json")
        var manifest = try XCTUnwrap(
          JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        manifest["recovery_template"] = [
          "file_name": mode == "renamed" ? "foreign.json" : NativeRecoveryTemplate.archiveFileName,
          "digest": digest(bytes),
          "size_bytes": mode == "oversize"
            ? Int(NativeRecoveryTemplate.maximumArchiveBytes + 1) : bytes.count,
        ]
        if mode == "partial" {
          var record = try XCTUnwrap(manifest["recovery_template"] as? [String: Any])
          record.removeValue(forKey: "digest")
          manifest["recovery_template"] = record
        }
        try JSONSerialization.data(withJSONObject: manifest).write(
          to: manifestURL, options: .atomic)
        switch mode {
        case "changed": try Data("changed container".utf8).write(to: archive, options: .atomic)
        case "symlink":
          try FileManager.default.removeItem(at: archive)
          try FileManager.default.createSymbolicLink(
            at: archive, withDestinationURL: fixture.engineURL)
        case "fifo":
          try FileManager.default.removeItem(at: archive)
          XCTAssertEqual(mkfifo(archive.path, 0o600), 0)
        default: break
        }
        let source = try openDirectory(fixture.source)
        defer { try? source.close() }
        if mode == "valid" {
          let imported = try EngineHandoffPackageImporter().prepare(
            from: source, in: fixture.destination)
          XCTAssertEqual(try Data(contentsOf: XCTUnwrap(imported.recoveryTemplateURL)), bytes)
          XCTAssertEqual(try modeOfRecovery(imported.recoveryTemplateURL!), 0o400)
        } else {
          XCTAssertThrowsError(
            try EngineHandoffPackageImporter().prepare(from: source, in: fixture.destination))
          XCTAssertTrue(try importedEntries(in: fixture.destination).isEmpty)
        }
      }
    }

    private func modeOfRecovery(_ url: URL) throws -> Int {
      let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
      return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
    }

    func testGrowingRecoveryInputIsRejectedBeforeWritingBeyondItsDeclaredSize() throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let bytes = Data("bounded recovery container".utf8)
      let archive = fixture.source.appendingPathComponent(NativeRecoveryTemplate.archiveFileName)
      try writePrivate(bytes, to: archive)
      let manifestURL = fixture.source.appendingPathComponent("manifest.json")
      var manifest = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
      manifest["recovery_template"] = [
        "file_name": NativeRecoveryTemplate.archiveFileName,
        "digest": digest(bytes), "size_bytes": bytes.count,
      ]
      try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL, options: .atomic)
      let destination = fixture.destination
      let observed = ImportedByteObservation()
      let importer = EngineHandoffPackageImporter(readArtifactChunk: { role, source, limit in
        if role == "recovery-template" {
          // Observe any bytes already written before this read. An oversized
          // first read models growth after fstat, without a scheduling race.
          for package in try FileManager.default.contentsOfDirectory(
            at: destination, includingPropertiesForKeys: nil)
          {
            let target = package.appendingPathComponent(NativeRecoveryTemplate.archiveFileName)
            if let attributes = try? FileManager.default.attributesOfItem(atPath: target.path),
              let size = attributes[.size] as? NSNumber
            {
              observed.record(size.intValue)
            }
          }
          if try source.offset() == 0 {
            return (try source.read(upToCount: limit) ?? Data()) + Data([1])
          }
        }
        return try source.read(upToCount: limit)
      })
      let source = try openDirectory(fixture.source)
      defer { try? source.close() }
      XCTAssertThrowsError(try importer.prepare(from: source, in: destination)) {
        XCTAssertEqual($0 as? EngineHandoffImportError, .sizeMismatch("recovery-template"))
      }
      XCTAssertEqual(observed.maximum, 0)
      XCTAssertTrue(try importedEntries(in: destination).isEmpty)
    }

    func testAPackageWithoutTheAppsDecoderOrWithAnotherIsRejected() throws {
      for (restoreImageCase, expected) in [
        (RestoreImageCase.absent, EngineHandoffImportError.invalidManifest),
        (.renamed, .invalidManifest),
        (.changedInTransit, .digestMismatch("restore-image")),
      ] {
        let fixture = try makeFixture(restoreImageCase: restoreImageCase)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let source = try openDirectory(fixture.source)
        defer { try? source.close() }

        XCTAssertThrowsError(
          try EngineHandoffPackageImporter().prepare(from: source, in: fixture.destination)
        ) {
          XCTAssertEqual($0 as? EngineHandoffImportError, expected, "\(restoreImageCase)")
        }
        XCTAssertTrue(try importedEntries(in: fixture.destination).isEmpty)
      }
    }

    func testUnknownManifestFieldIsRejectedBeforeImport() throws {
      let fixture = try makeFixture(extraManifestField: true)
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let source = try openDirectory(fixture.source)
      defer { try? source.close() }

      XCTAssertThrowsError(
        try EngineHandoffPackageImporter().prepare(
          from: source,
          in: fixture.destination
        )
      ) {
        XCTAssertEqual(
          $0 as? EngineHandoffImportError,
          .invalidManifest
        )
      }
      XCTAssertTrue(try importedEntries(in: fixture.destination).isEmpty)
    }

    func testRepairPackageImportsManifestBoundToPlanIdentity() throws {
      let fixture = try makeFixture(repair: true)
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let source = try openDirectory(fixture.source)
      defer { try? source.close() }

      let imported = try EngineHandoffPackageImporter().prepare(
        from: source,
        in: fixture.destination
      )
      defer { try? FileManager.default.removeItem(at: imported.packageURL) }

      XCTAssertEqual(
        try Data(contentsOf: try XCTUnwrap(imported.repairManifestURL)),
        try XCTUnwrap(fixture.repairManifest)
      )
    }

    func testReplacePackageImportsUnderInstallOperation() throws {
      let fixture = try makeFixture(replace: true)
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let source = try openDirectory(fixture.source)
      defer { try? source.close() }

      let imported = try EngineHandoffPackageImporter().prepare(
        from: source,
        in: fixture.destination
      )
      defer { try? FileManager.default.removeItem(at: imported.packageURL) }

      XCTAssertNil(imported.repairManifestURL)
      XCTAssertEqual(try Data(contentsOf: imported.engineURL), fixture.engine)
    }

    func testReplacePackageWithRepairManifestIsRejected() throws {
      let fixture = try makeFixture(replace: true, strayRepairManifest: true)
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let source = try openDirectory(fixture.source)
      defer { try? source.close() }

      XCTAssertThrowsError(
        try EngineHandoffPackageImporter().prepare(
          from: source,
          in: fixture.destination
        )
      ) {
        XCTAssertEqual(
          $0 as? EngineHandoffImportError,
          .bindingMismatch
        )
      }
      XCTAssertTrue(try importedEntries(in: fixture.destination).isEmpty)
    }

    func testReplacePackageUnderRepairOperationIsRejected() throws {
      let fixture = try makeFixture(replace: true)
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let original = try String(
        contentsOf: fixture.requestURL,
        encoding: .utf8
      )
      let changed = original.replacingOccurrences(
        of: #""operation":"install""#,
        with: #""operation":"repair-installed-system""#
      )
      try FileManager.default.removeItem(at: fixture.requestURL)
      try writePrivate(Data(changed.utf8), to: fixture.requestURL)
      let source = try openDirectory(fixture.source)
      defer { try? source.close() }

      XCTAssertThrowsError(
        try EngineHandoffPackageImporter().prepare(
          from: source,
          in: fixture.destination
        )
      ) {
        XCTAssertEqual(
          $0 as? EngineHandoffImportError,
          .invalidRequest
        )
      }
      XCTAssertTrue(try importedEntries(in: fixture.destination).isEmpty)
    }

    func testNulArtifactFileNameIsRejectedBeforeImport() throws {
      let fixture = try makeFixture(nulEngineFileName: true)
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let source = try openDirectory(fixture.source)
      defer { try? source.close() }

      XCTAssertThrowsError(
        try EngineHandoffPackageImporter().prepare(
          from: source,
          in: fixture.destination
        )
      ) {
        XCTAssertEqual(
          $0 as? EngineHandoffImportError,
          .invalidManifest
        )
      }
      XCTAssertTrue(try importedEntries(in: fixture.destination).isEmpty)
    }

    func testChangedPayloadIsRejectedAndPartialImportIsRemoved() throws {
      let fixture = try makeFixture(corruptPayload: true)
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let source = try openDirectory(fixture.source)
      defer { try? source.close() }

      XCTAssertThrowsError(
        try EngineHandoffPackageImporter().prepare(
          from: source,
          in: fixture.destination
        )
      ) {
        XCTAssertEqual(
          $0 as? EngineHandoffImportError,
          .digestMismatch("payload")
        )
      }
      XCTAssertTrue(try importedEntries(in: fixture.destination).isEmpty)
    }

    func testChangedRequestExtentIsRejectedBeforeImport() throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let original = try String(
        contentsOf: fixture.requestURL,
        encoding: .utf8
      )
      let changed = original.replacingOccurrences(
        of: #""offset_bytes":2000"#,
        with: #""offset_bytes":3000"#
      )
      try FileManager.default.removeItem(at: fixture.requestURL)
      try writePrivate(Data(changed.utf8), to: fixture.requestURL)
      let source = try openDirectory(fixture.source)
      defer { try? source.close() }

      XCTAssertThrowsError(
        try EngineHandoffPackageImporter().prepare(
          from: source,
          in: fixture.destination
        )
      ) {
        XCTAssertEqual(
          $0 as? EngineHandoffImportError,
          .bindingMismatch
        )
      }
      XCTAssertTrue(try importedEntries(in: fixture.destination).isEmpty)
    }

    func testSymlinkedEngineIsRejectedAndPartialImportIsRemoved() throws {
      let fixture = try makeFixture(symlinkEngine: true)
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let source = try openDirectory(fixture.source)
      defer { try? source.close() }

      XCTAssertThrowsError(
        try EngineHandoffPackageImporter().prepare(
          from: source,
          in: fixture.destination
        )
      ) {
        XCTAssertEqual(
          $0 as? EngineHandoffImportError,
          .unsafeFile("engine")
        )
      }
      XCTAssertTrue(try importedEntries(in: fixture.destination).isEmpty)
    }

    func testLargePayloadImportKeepsMemoryFootprintBounded() throws {
      let environment = ProcessInfo.processInfo.environment
      if let childSourcePath = environment["OMARCHY_LARGE_IMPORT_CHILD_SOURCE"],
        let childDestPath = environment["OMARCHY_LARGE_IMPORT_CHILD_DEST"],
        let expectedPayloadDigest = environment["OMARCHY_LARGE_IMPORT_CHILD_DIGEST"],
        let sizeString = environment["OMARCHY_LARGE_IMPORT_CHILD_SIZE"],
        let payloadBytes = UInt64(sizeString)
      {
        try runMeasuredLargePayloadImport(
          sourceURL: URL(fileURLWithPath: childSourcePath, isDirectory: true),
          destinationURL: URL(fileURLWithPath: childDestPath, isDirectory: true),
          payloadBytes: payloadBytes,
          expectedPayloadDigest: expectedPayloadDigest
        )
        return
      }

      let payloadBytes: UInt64 = 256 * 1_048_576
      let (fixture, expectedPayloadDigest) = try makeLargePayloadFixture(
        payloadSizeBytes: payloadBytes
      )
      defer { try? FileManager.default.removeItem(at: fixture.root) }

      // Execute the measured 256 MiB import in a fresh child xctest process so
      // Mach's monotonic `ledger_phys_footprint_peak` reflects exclusively this
      // import (never polluted by earlier tests in the parent runner, yet still
      // catching any transient spike during read, write, or SHA-256 hashing).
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
        "OmarchyAppleInstallerTrustCoreTests.EngineHandoffPackageImporterTests/testLargePayloadImportKeepsMemoryFootprintBounded",
        bundlePath,
      ]
      var childEnvironment = environment
      childEnvironment["OMARCHY_LARGE_IMPORT_CHILD_SOURCE"] = fixture.source.path
      childEnvironment["OMARCHY_LARGE_IMPORT_CHILD_DEST"] = fixture.destination.path
      childEnvironment["OMARCHY_LARGE_IMPORT_CHILD_DIGEST"] = expectedPayloadDigest
      childEnvironment["OMARCHY_LARGE_IMPORT_CHILD_SIZE"] = String(payloadBytes)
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
        "Isolated 256 MiB import child process failed (status \(child.terminationStatus)):\n\(outputText)"
      )
      XCTAssertTrue(
        outputText.contains("OMARCHY_LARGE_IMPORT_MEASURED_OK"),
        "Isolated child process did not complete measured import assertion:\n\(outputText)"
      )
    }

    private func runMeasuredLargePayloadImport(
      sourceURL: URL,
      destinationURL: URL,
      payloadBytes: UInt64,
      expectedPayloadDigest: String
    ) throws {
      let source = try openDirectory(sourceURL)
      defer { try? source.close() }

      let before = try Self.memorySnapshot()
      let observedPeak = ImportedByteObservation()

      let importer = EngineHandoffPackageImporter(readArtifactChunk: { _, handle, limit in
        let chunk = try handle.read(upToCount: limit)
        let current = try Self.memorySnapshot().physicalFootprint
        observedPeak.record(current)
        return chunk
      })
      let imported = try importer.prepare(from: source, in: destinationURL)
      defer { try? FileManager.default.removeItem(at: imported.packageURL) }
      let after = try Self.memorySnapshot()

      XCTAssertGreaterThan(observedPeak.sampleCount, 0)
      XCTAssertGreaterThanOrEqual(
        observedPeak.sampleCount,
        Int(payloadBytes / 1_048_576)
      )

      let attributes = try FileManager.default.attributesOfItem(atPath: imported.payloadURL.path)
      XCTAssertEqual((attributes[.size] as? NSNumber)?.uint64Value, payloadBytes)
      XCTAssertEqual(try streamingDigest(of: imported.payloadURL), expectedPayloadDigest)

      let budgetBytes: UInt64 = 64 * 1_048_576
      let sampledGrowthBytes =
        observedPeak.maximumBytes > before.physicalFootprint
        ? observedPeak.maximumBytes - before.physicalFootprint
        : 0
      XCTAssertLessThan(
        sampledGrowthBytes,
        budgetBytes,
        "Importing a 256 MiB payload grew sampled phys_footprint by \(sampledGrowthBytes / 1_048_576) MiB"
      )
      let retainedGrowthBytes =
        after.physicalFootprint > before.physicalFootprint
        ? after.physicalFootprint - before.physicalFootprint
        : 0
      XCTAssertLessThan(
        retainedGrowthBytes,
        budgetBytes,
        "Importing a 256 MiB payload retained \(retainedGrowthBytes / 1_048_576) MiB of phys_footprint"
      )
      let peakAboveBaselineBytes =
        after.peakPhysicalFootprint > before.physicalFootprint
        ? after.peakPhysicalFootprint - before.physicalFootprint
        : 0
      XCTAssertLessThan(
        peakAboveBaselineBytes,
        budgetBytes,
        "Importing a 256 MiB payload had kernel ledger_phys_footprint_peak \(peakAboveBaselineBytes / 1_048_576) MiB above pre-import phys_footprint"
      )
      print("OMARCHY_LARGE_IMPORT_MEASURED_OK")
    }

    func testStreamingCopyPathsUseAutoreleasepoolWithoutFNoCache() throws {
      let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
      let expectations: [(path: String, minimumPools: Int, readPattern: String)] = [
        (
          "Sources/OmarchyAppleInstaller/EngineHandoffPackageImporter.swift", 1,
          #"readArtifactChunk\s*\("#
        ),
        (
          "Sources/OmarchyAppleInstaller/ClosedEngineHandoffProcess.swift", 3,
          #"read\s*\(\s*upToCount:"#
        ),
        (
          "Sources/OmarchyAppleInstaller/VerifiedArtifactStager.swift", 2,
          #"read\s*\(\s*upToCount:"#
        ),
        (
          "Sources/OmarchyAppleInstaller/PinnedAsahiEngineExecutor.swift", 1,
          #"read\s*\(\s*upToCount:"#
        ),
      ]
      for expectation in expectations {
        let content = try String(
          contentsOf: packageRoot.appendingPathComponent(expectation.path),
          encoding: .utf8
        )
        let poolCount = Self.occurrenceCount(of: "autoreleasepool {", in: content)
        let analysis = try Self.analyzeStreamingReads(
          matching: expectation.readPattern,
          inside: "autoreleasepool {",
          in: content
        )
        XCTAssertGreaterThanOrEqual(
          poolCount,
          expectation.minimumPools,
          "\(expectation.path) should enclose each streaming loop in autoreleasepool (found \(poolCount), expected at least \(expectation.minimumPools))"
        )
        XCTAssertGreaterThanOrEqual(
          analysis.total,
          expectation.minimumPools,
          "\(expectation.path) should contain at least \(expectation.minimumPools) \(expectation.readPattern) sites (found \(analysis.total))"
        )
        XCTAssertEqual(
          analysis.perIterationPooled,
          analysis.total,
          "\(expectation.path) has \(analysis.total - analysis.perIterationPooled) \(expectation.readPattern) site(s) not enclosed inside a per-iteration loop autoreleasepool block"
        )
        XCTAssertFalse(
          content.contains("F_NOCACHE"),
          "\(expectation.path) must not disable page cache with F_NOCACHE"
        )
      }

      // Regression checks for the source guard itself: reject hoisted reads,
      // pools wrapped outside a loop, pools between an outer part loop and an
      // inner chunk-reading loop, and reads in single- or multi-line loop
      // conditions, while accepting split-line reads inside a valid per-chunk pool.
      let readPattern = #"read\s*\(\s*upToCount:"#
      let validNested = """
        for part in parts {
          while true {
            let more = try autoreleasepool {
              guard let chunk = try reader.read(upToCount: 1024) else { return false }
              return !chunk.isEmpty
            }
            if !more { break }
          }
        }
        """
      let validMultilineSplitCall = """
        for part in parts {
          while true {
            let more = try autoreleasepool {
              guard let chunk = try reader.read(
                upToCount: 1024
              ) else { return false }
              return !chunk.isEmpty
            }
            if !more { break }
          }
        }
        """
      let poolBetweenOuterForAndInnerWhile = """
        for part in parts {
          try autoreleasepool {
            while true {
              guard let chunk = try reader.read(upToCount: 1024) else { break }
              _ = chunk
            }
          }
        }
        """
      let poolOutsideWhile = """
        try autoreleasepool {
          while true {
            guard let chunk = try reader.read(upToCount: 1024) else { break }
            _ = chunk
          }
        }
        """
      let readHoistedAbovePool = """
        while true {
          guard let chunk = try reader.read(upToCount: 1024) else { break }
          autoreleasepool { _ = chunk }
        }
        """
      let whileLetConditionInsideOuterPool = """
        for part in parts {
          try autoreleasepool {
            while let chunk = try reader.read(upToCount: 1024), !chunk.isEmpty {
              _ = chunk
            }
          }
        }
        """
      let multilineWhileLetConditionInsideOuterPool = """
        for part in parts {
          try autoreleasepool {
            while let chunk = try reader.read(
              upToCount: 1024
            ),
              !chunk.isEmpty
            {
              _ = chunk
            }
          }
        }
        """
      let cases: [(name: String, source: String, expectedPooled: Int)] = [
        ("validNested", validNested, 1),
        ("validMultilineSplitCall", validMultilineSplitCall, 1),
        ("poolBetweenOuterForAndInnerWhile", poolBetweenOuterForAndInnerWhile, 0),
        ("poolOutsideWhile", poolOutsideWhile, 0),
        ("readHoistedAbovePool", readHoistedAbovePool, 0),
        ("whileLetConditionInsideOuterPool", whileLetConditionInsideOuterPool, 0),
        ("multilineWhileLetConditionInsideOuterPool", multilineWhileLetConditionInsideOuterPool, 0),
      ]
      for item in cases {
        let result = try Self.analyzeStreamingReads(
          matching: readPattern,
          inside: "autoreleasepool {",
          in: item.source
        )
        XCTAssertEqual(result.total, 1, "\(item.name) must contain 1 detected read")
        XCTAssertEqual(
          result.perIterationPooled,
          item.expectedPooled,
          "\(item.name) expected \(item.expectedPooled) credited read(s)"
        )
      }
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

    /// Counts total regex matches of `pattern` (including split-line calls such
    /// as `read(\n  upToCount:`) and how many start inside an `opener`
    /// (`autoreleasepool {`) block strictly nested inside the **innermost**
    /// enclosing `while`/`for` loop body (`!inLoopHeader && innermostPool > innermostLoop`).
    private static func analyzeStreamingReads(
      matching pattern: String,
      inside opener: String,
      in source: String
    ) throws -> (total: Int, perIterationPooled: Int) {
      let regex = try NSRegularExpression(pattern: pattern)
      let fullRange = NSRange(source.startIndex..<source.endIndex, in: source)
      let matchStarts = Set(
        regex.matches(in: source, range: fullRange).compactMap {
          Range($0.range, in: source)?.lowerBound
        }
      )

      var braceDepth = 0
      var inLoopHeader = false
      var activeLoopDepths = [Int]()
      var activePoolDepths = [Int]()
      var credited = 0

      var lineStart = source.startIndex
      while lineStart < source.endIndex {
        let lineEnd = source[lineStart...].firstIndex(of: "\n") ?? source.endIndex
        let lineSlice = source[lineStart..<lineEnd]
        let trimmed = lineSlice.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("while ") || trimmed.hasPrefix("for ") {
          inLoopHeader = true
        }
        let openerBraceIndex = lineSlice.range(of: opener).map {
          source.index(before: $0.upperBound)
        }
        var index = lineStart
        while index < lineEnd {
          if matchStarts.contains(index),
            !inLoopHeader,
            let innermostPool = activePoolDepths.last,
            let innermostLoop = activeLoopDepths.last,
            innermostPool > innermostLoop
          {
            credited += 1
          }
          let character = source[index]
          if character == "{" {
            braceDepth += 1
            if inLoopHeader {
              activeLoopDepths.append(braceDepth)
              inLoopHeader = false
            }
            if index == openerBraceIndex {
              activePoolDepths.append(braceDepth)
            }
          } else if character == "}" {
            if activePoolDepths.last == braceDepth {
              activePoolDepths.removeLast()
            }
            if activeLoopDepths.last == braceDepth {
              activeLoopDepths.removeLast()
            }
            braceDepth = max(0, braceDepth - 1)
          }
          index = source.index(after: index)
        }
        lineStart = lineEnd < source.endIndex ? source.index(after: lineEnd) : source.endIndex
      }
      return (total: matchStarts.count, perIterationPooled: credited)
    }

    private func streamingDigest(of fileURL: URL) throws -> String {
      let handle = try FileHandle(forReadingFrom: fileURL)
      defer { try? handle.close() }
      var hasher = SHA256()
      while true {
        let hasMore: Bool = try autoreleasepool {
          guard let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty else {
            return false
          }
          hasher.update(data: chunk)
          return true
        }
        if !hasMore { break }
      }
      return "sha256:" + hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func makeLargePayloadFixture(
      payloadSizeBytes: UInt64
    ) throws -> (fixture: ImportFixture, payloadDigest: String) {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "omarchy-helper-import-large-\(UUID().uuidString.lowercased())",
        isDirectory: true
      )
      do {
        let source = root.appendingPathComponent("source", isDirectory: true)
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        try FileManager.default.createDirectory(
          at: source,
          withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.createDirectory(
          at: destination,
          withIntermediateDirectories: false,
          attributes: [.posixPermissions: 0o700]
        )

        let engine = Data("engine-a".utf8)
        let metadata = Data("metadata".utf8)
        let restoreImage = Data("signed decoder".utf8)
        let engineURL = source.appendingPathComponent("engine.tar.gz")
        let metadataURL = source.appendingPathComponent("installer-data.json")
        let payloadURL = source.appendingPathComponent("omarchy.img.zst")
        try writePrivate(engine, to: engineURL)
        try writePrivate(metadata, to: metadataURL)
        try writePrivate(
          restoreImage,
          to: source.appendingPathComponent(RestoreImageHelper.fileName)
        )

        guard
          FileManager.default.createFile(
            atPath: payloadURL.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
          )
        else {
          throw CocoaError(.fileWriteUnknown)
        }
        var hasher = SHA256()
        do {
          let writer = try FileHandle(forWritingTo: payloadURL)
          defer { try? writer.close() }
          let block = Data(repeating: 0x5A, count: 1_048_576)
          var remaining = payloadSizeBytes
          while remaining > 0 {
            try autoreleasepool {
              let step = Int(min(remaining, UInt64(block.count)))
              let slice = step == block.count ? block : block.prefix(step)
              try writer.write(contentsOf: slice)
              hasher.update(data: slice)
              remaining -= UInt64(step)
            }
          }
          try writer.close()
        }
        try FileManager.default.setAttributes(
          [.posixPermissions: 0o400],
          ofItemAtPath: payloadURL.path
        )

        let bindingDigest = digest(Data("binding".utf8))
        let engineDigest = digest(engine)
        let metadataDigest = digest(metadata)
        let payloadDigest =
          "sha256:" + hasher.finalize().map { String(format: "%02x", $0) }.joined()
        let layoutDigest = digest(Data("layout".utf8))
        let engineVersion = "v0.9.0-omarchy.2"
        let planDigest = lengthPrefixedDigest([
          "apple,j314s", "disk0", layoutDigest, "free", "disk0s3",
          "2000", "1000", engineVersion, engineDigest, metadataDigest,
          payloadDigest, "enterOneTrueRecovery,authenticateMachineOwner",
        ])

        let manifest = Data(
          """
          {"format":1,"binding_digest":"\(bindingDigest)","request_file":"request.json","identity_file":"identity.json","engine":{"file_name":"engine.tar.gz","digest":"\(engineDigest)","size_bytes":\(engine.count)},"metadata":{"file_name":"installer-data.json","digest":"\(metadataDigest)","size_bytes":\(metadata.count)},"payload":{"file_name":"omarchy.img.zst","digest":"\(payloadDigest)","size_bytes":\(payloadSizeBytes)},"restore_image":{"file_name":"\(RestoreImageHelper.fileName)","digest":"\(digest(restoreImage))","size_bytes":\(restoreImage.count)}}
          """.utf8
        )
        let request = Data(
          """
          {"format":1,"operation":"install","plan_digest":"\(planDigest)","device_identifier":"apple,j314s","store_identifier":"disk0","layout_digest":"\(layoutDigest)","candidate_kind":"free","source_identifier":"disk0s3","offset_bytes":2000,"length_bytes":1000,"engine_version":"\(engineVersion)","required_human_steps":["enterOneTrueRecovery","authenticateMachineOwner"]}
          """.utf8
        )
        let identity = Data(
          """
          {"format":1,"binding_digest":"\(bindingDigest)","trust_root_fingerprint":"\(digest(Data("root".utf8)))","catalog_sequence":40,"catalog_payload_digest":"\(digest(Data("catalog".utf8)))","plan_digest":"\(planDigest)","engine_digest":"\(engineDigest)","metadata_digest":"\(metadataDigest)","payload_digest":"\(payloadDigest)"}
          """.utf8
        )
        try writePrivate(manifest, to: source.appendingPathComponent("manifest.json"))
        try writePrivate(request, to: source.appendingPathComponent("request.json"))
        try writePrivate(identity, to: source.appendingPathComponent("identity.json"))

        let fixture = ImportFixture(
          root: root,
          source: source,
          destination: destination,
          engineURL: engineURL,
          requestURL: source.appendingPathComponent("request.json"),
          engine: engine,
          metadata: metadata,
          payload: Data(),
          repairManifest: nil
        )
        return (fixture, payloadDigest)
      } catch {
        try? FileManager.default.removeItem(at: root)
        throw error
      }
    }

    private func makeFixture(
      extraManifestField: Bool = false,
      corruptPayload: Bool = false,
      symlinkEngine: Bool = false,
      nulEngineFileName: Bool = false,
      repair: Bool = false,
      replace: Bool = false,
      strayRepairManifest: Bool = false,
      restoreImageCase: RestoreImageCase = .valid
    ) throws -> ImportFixture {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "omarchy-helper-import-\(UUID().uuidString.lowercased())",
        isDirectory: true
      )
      let source = root.appendingPathComponent("source", isDirectory: true)
      let destination = root.appendingPathComponent(
        "destination",
        isDirectory: true
      )
      try FileManager.default.createDirectory(
        at: source,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      try FileManager.default.createDirectory(
        at: destination,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700]
      )

      let engine = Data("engine-a".utf8)
      let metadata = Data("metadata".utf8)
      let payload = Data("payload-a".utf8)
      let repairManifest = Data("{\"operation\":\"repair-installed-system\"}".utf8)
      let engineURL = source.appendingPathComponent("engine.tar.gz")
      let metadataURL = source.appendingPathComponent("installer-data.json")
      let payloadURL = source.appendingPathComponent("omarchy.img.zst")
      let repairURL = source.appendingPathComponent("repair.json")
      if symlinkEngine {
        let target = source.appendingPathComponent("engine-target")
        try writePrivate(engine, to: target)
        try FileManager.default.createSymbolicLink(
          at: engineURL,
          withDestinationURL: target
        )
      } else {
        try writePrivate(engine, to: engineURL)
      }
      try writePrivate(metadata, to: metadataURL)
      try writePrivate(
        corruptPayload ? Data("payload-b".utf8) : payload,
        to: payloadURL
      )
      let includeRepairManifest = repair || strayRepairManifest
      if includeRepairManifest {
        try writePrivate(repairManifest, to: repairURL)
      }

      let bindingDigest = digest(Data("binding".utf8))
      let engineDigest = digest(engine)
      let metadataDigest = digest(metadata)
      let payloadDigest = digest(payload)
      let repairDigest = digest(repairManifest)
      let layoutDigest = digest(Data("layout".utf8))
      let engineVersion = "v0.9.0-omarchy.2"
      let candidateKind = repair ? "repair" : replace ? "replace" : "free"
      var planFields = [
        "apple,j314s", "disk0", layoutDigest, "free", "disk0s3",
        "2000", "1000", engineVersion, engineDigest, metadataDigest,
        payloadDigest,
      ]
      planFields[3] = candidateKind
      if includeRepairManifest {
        planFields.append(repairDigest)
      }
      planFields.append("enterOneTrueRecovery,authenticateMachineOwner")
      let planDigest = lengthPrefixedDigest(planFields)
      let extraField = extraManifestField ? #","unexpected":true"# : ""
      let engineFileName =
        nulEngineFileName
        ? #"engine\u0000ignored.tar.gz"#
        : "engine.tar.gz"
      let repairManifestField =
        includeRepairManifest
        ? ",\"repair_manifest\":{\"file_name\":\"repair.json\",\"digest\":\"\(repairDigest)\",\"size_bytes\":\(repairManifest.count)}"
        : ""
      let restoreImage = Data("signed decoder".utf8)
      try writePrivate(
        restoreImageCase == .changedInTransit ? Data("signed decodeR".utf8) : restoreImage,
        to: source.appendingPathComponent(RestoreImageHelper.fileName))
      let restoreImageName =
        restoreImageCase == .renamed ? "engine.tar.gz" : RestoreImageHelper.fileName
      let restoreImageField =
        restoreImageCase == .absent
        ? ""
        : ",\"restore_image\":{\"file_name\":\"\(restoreImageName)\",\"digest\":\"\(digest(restoreImage))\",\"size_bytes\":\(restoreImage.count)}"
      let manifest = Data(
        """
        {"format":1,"binding_digest":"\(bindingDigest)","request_file":"request.json","identity_file":"identity.json","engine":{"file_name":"\(engineFileName)","digest":"\(engineDigest)","size_bytes":\(engine.count)},"metadata":{"file_name":"installer-data.json","digest":"\(metadataDigest)","size_bytes":\(metadata.count)},"payload":{"file_name":"omarchy.img.zst","digest":"\(payloadDigest)","size_bytes":\(payload.count)}\(restoreImageField)\(repairManifestField)\(extraField)}
        """.utf8
      )
      let request = Data(
        """
        {"format":1,"operation":"\(repair ? "repair-installed-system" : "install")","plan_digest":"\(planDigest)","device_identifier":"apple,j314s","store_identifier":"disk0","layout_digest":"\(layoutDigest)","candidate_kind":"\(candidateKind)","source_identifier":"disk0s3","offset_bytes":2000,"length_bytes":1000,"engine_version":"\(engineVersion)","required_human_steps":["enterOneTrueRecovery","authenticateMachineOwner"]}
        """.utf8
      )
      let identity = Data(
        """
        {"format":1,"binding_digest":"\(bindingDigest)","trust_root_fingerprint":"\(digest(Data("root".utf8)))","catalog_sequence":40,"catalog_payload_digest":"\(digest(Data("catalog".utf8)))","plan_digest":"\(planDigest)","engine_digest":"\(engineDigest)","metadata_digest":"\(metadataDigest)","payload_digest":"\(payloadDigest)"\(includeRepairManifest ? ",\"repair_manifest_digest\":\"\(repairDigest)\"" : "")}
        """.utf8
      )
      try writePrivate(
        manifest,
        to: source.appendingPathComponent("manifest.json")
      )
      try writePrivate(
        request,
        to: source.appendingPathComponent("request.json")
      )
      try writePrivate(
        identity,
        to: source.appendingPathComponent("identity.json")
      )

      return ImportFixture(
        root: root,
        source: source,
        destination: destination,
        engineURL: engineURL,
        requestURL: source.appendingPathComponent("request.json"),
        engine: engine,
        metadata: metadata,
        payload: payload,
        repairManifest: includeRepairManifest ? repairManifest : nil
      )
    }

    private func openDirectory(_ url: URL) throws -> FileHandle {
      let descriptor = Darwin.open(
        url.path,
        O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
      )
      guard descriptor >= 0 else {
        throw CocoaError(.fileReadUnknown)
      }
      return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    private func writePrivate(_ data: Data, to url: URL) throws {
      try data.write(to: url, options: .withoutOverwriting)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o400],
        ofItemAtPath: url.path
      )
    }

    private func importedEntries(in directory: URL) throws -> [URL] {
      try FileManager.default.contentsOfDirectory(
        at: directory,
        includingPropertiesForKeys: nil
      )
    }

    private func mode(_ url: URL) throws -> mode_t {
      var status = stat()
      guard lstat(url.path, &status) == 0 else {
        throw CocoaError(.fileReadUnknown)
      }
      return status.st_mode & 0o777
    }

    private func digest(_ data: Data) -> String {
      "sha256:"
        + SHA256.hash(data: data)
        .map { String(format: "%02x", $0) }
        .joined()
    }

    private func lengthPrefixedDigest(_ fields: [String]) -> String {
      let canonical =
        fields
        .map { "\($0.utf8.count):\($0)" }
        .joined(separator: "|")
      return SHA256.hash(data: Data(canonical.utf8))
        .map { String(format: "%02x", $0) }
        .joined()
    }
  }

  private struct ImportFixture {
    let root: URL
    let source: URL
    let destination: URL
    let engineURL: URL
    let requestURL: URL
    let engine: Data
    let metadata: Data
    let payload: Data
    let repairManifest: Data?
  }
#endif
