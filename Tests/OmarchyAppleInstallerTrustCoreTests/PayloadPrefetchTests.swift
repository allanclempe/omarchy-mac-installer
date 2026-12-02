#if os(macOS)
  import CryptoKit
  import XCTest

  @testable import OmarchyAppleInstallerTrustCore

  final class PayloadPrefetchTests: XCTestCase {
    func testBundledPayloadVerifiesWithoutDownloading() async throws {
      let states = RecordingBox<PayloadPrefetchState>()
      let downloader = MockPrefetchDownloader(delayNanoseconds: 100_000_000)
      let controller = PayloadPrefetchController(
        freeSpace: MockFreeSpace(bytes: 8_000_000_000),
        keepAwake: MockKeepAwake(),
        requiresNetwork: false,
        onState: { states.append($0) }
      )
      await controller.start(requiredBytes: 100, downloader: downloader)
      try await controller.waitUntilVerified()
      let state = await controller.currentState()
      XCTAssertEqual(state, .verified)
      XCTAssertEqual(downloader.starts, 1)
      XCTAssertTrue(states.values.contains(.verifying))
      XCTAssertFalse(
        states.values.contains {
          if case .downloading = $0 { return true }
          return false
        })
    }

    func testDownloaderConfigurationAllowsAnyNetworkType() {
      let configuration = URLSessionConfiguration.installerEphemeral()
      XCTAssertTrue(configuration.allowsCellularAccess)
      XCTAssertTrue(configuration.allowsExpensiveNetworkAccess)
      XCTAssertTrue(configuration.allowsConstrainedNetworkAccess)

      let request = URLSessionReleaseDocumentDownloader.makeRequest(
        for: URL(string: "https://example.com/catalog.json")!)
      XCTAssertTrue(request.allowsCellularAccess)
      XCTAssertTrue(request.allowsExpensiveNetworkAccess)
      XCTAssertTrue(request.allowsConstrainedNetworkAccess)
    }

    func testSamePayloadInANewReleaseGetsItsOwnCanonicalFile() async throws {
      let data = Data("same-payload-two-releases".utf8)
      let artifact = try pinnedPayload(data)
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      let orchestrator = PayloadPrefetchOrchestrator(
        makeKeepAwake: { MockKeepAwake() },
        makeFreeSpace: { _ in MockFreeSpace(bytes: 8_000_000_000) },
        matchesPinned: { VerifiedArtifactStager().matches($0, at: $1) },
        requiredFreeBytes: { $0 },
        stage: { artifact, directory, _ in
          let file = directory.appendingPathComponent(artifact.fileName)
          try data.write(to: file)
          return StagedInstallerArtifact(
            artifact: artifact, fileURL: file, reusedExistingFile: false)
        }
      )
      for release in ["first", "second"] {
        let destination = root.appendingPathComponent(release).appendingPathComponent(
          artifact.fileName)
        orchestrator.begin(
          payload: StagedInstallerArtifact(
            artifact: artifact, fileURL: destination, reusedExistingFile: false))
        try await orchestrator.waitUntilVerified { _ in }
        XCTAssertEqual(try Data(contentsOf: destination), data)
      }
    }

    func testDownloadsThenVerifies() async throws {
      let keepAwake = MockKeepAwake()
      let downloader = MockPrefetchDownloader()
      let controller = PayloadPrefetchController(
        freeSpace: MockFreeSpace(bytes: 8_000_000_000),
        keepAwake: keepAwake
      )
      await controller.start(requiredBytes: 100, downloader: downloader)
      try await controller.waitUntilVerified()
      let state = await controller.currentState()
      XCTAssertEqual(state, .verified)
      XCTAssertEqual(downloader.starts, 1)
      XCTAssertEqual(keepAwake.acquired, 1)
      XCTAssertEqual(keepAwake.released, 1)
    }

    func testOfflineFailureRetriesThenFailsWithReason() async throws {
      let attempts = RecordingBox<Int>()
      let controller = flakyController(delays: [.zero, .zero])
      await controller.start(requiredBytes: 100) {
        attempts.append(1)
        throw URLError(.notConnectedToInternet)
      }
      do {
        try await controller.waitUntilVerified()
        XCTFail("Expected offline error after retries exhaust")
      } catch let error as URLError {
        XCTAssertEqual(error.code, .notConnectedToInternet)
      } catch let error as PayloadPrefetchError {
        guard case .failed(let reason) = error else {
          return XCTFail("Expected failed or URLError, got \(error)")
        }
        XCTAssertTrue(reason.hasPrefix("The download was interrupted:"), reason)
      }
      XCTAssertEqual(attempts.values.count, 3)
      let state = await controller.currentState()
      guard case .failed(let reason) = state else {
        return XCTFail("Expected failed, got \(state)")
      }
      XCTAssertTrue(reason.hasPrefix("The download was interrupted:"), reason)
    }

    func testExhaustedInnerRetriesFailImmediatelyWithoutOuterBackoff() async throws {
      let attempts = RecordingBox<Int>()
      let controller = flakyController(delays: [.seconds(30), .seconds(30)])
      let startedAt = ContinuousClock.now
      await controller.start(requiredBytes: 100) {
        attempts.append(1)
        throw RetryExhaustedError(underlying: URLError(.notConnectedToInternet))
      }
      do {
        try await controller.waitUntilVerified()
        XCTFail("Expected immediate failure when inner downloader already exhausted retries")
      } catch let error as URLError {
        XCTAssertEqual(error.code, .notConnectedToInternet)
      } catch let error as PayloadPrefetchError {
        guard case .failed(let reason) = error else {
          return XCTFail("Expected failed or URLError, got \(error)")
        }
        XCTAssertTrue(reason.hasPrefix("The download was interrupted:"), reason)
      } catch {
        XCTFail("Expected unwrapped URLError or PayloadPrefetchError.failed, got \(error)")
      }
      XCTAssertLessThan(ContinuousClock.now - startedAt, .seconds(5))
      XCTAssertEqual(attempts.values.count, 1)
      let state = await controller.currentState()
      guard case .failed(let reason) = state else {
        return XCTFail("Expected failed, got \(state)")
      }
      XCTAssertTrue(reason.hasPrefix("The download was interrupted:"), reason)

      // A waiter arriving after `.failed` gets PayloadPrefetchError.failed with
      // the unwrapped reason rather than RetryExhaustedError.
      do {
        try await controller.waitUntilVerified()
        XCTFail("Expected failed state error")
      } catch PayloadPrefetchError.failed(let waiterReason) {
        XCTAssertEqual(waiterReason, reason)
      } catch {
        XCTFail("Expected PayloadPrefetchError.failed, got \(error)")
      }
    }

    func testOrchestratorDrainsProgressBeforeRetryingOnTightVolume() async throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let data = Data(repeating: 0x42, count: 100)
      let artifact = try pinnedPayload(data)
      let canonical = root.appendingPathComponent(artifact.fileName)
      let required = VerifiedArtifactStager.requiredFreeBytes(forPayloadSize: 100)
      let remainingAfterHalf = VerifiedArtifactStager.requiredFreeBytes(
        forPayloadSize: 100, alreadyOnDisk: 50)
      let freeSpace = MutableFreeSpace(bytes: required)
      let attempts = RecordingBox<Int>()
      let orchestrator = PayloadPrefetchOrchestrator(
        makeKeepAwake: { MockKeepAwake() },
        makeFreeSpace: { _ in freeSpace },
        matchesPinned: { VerifiedArtifactStager().matches($0, at: $1) },
        requiredFreeBytes: { VerifiedArtifactStager.requiredFreeBytes(forPayloadSize: $0) },
        stage: { candidate, directory, progress in
          attempts.append(1)
          if attempts.values.count == 1 {
            // Simulate a 50-byte verified part retained on disk, emitted right
            // before a transient drop on a volume with just enough room once
            // those 50 bytes are credited.
            let retained = directory.appendingPathComponent("part00.verified")
            try Data(repeating: 0x42, count: 50).write(to: retained)
            progress?(
              ArtifactStagingProgress(
                role: candidate.role,
                fileName: candidate.fileName,
                phase: .downloading,
                bytesCompleted: 50,
                totalBytes: 100
              ))
            freeSpace.bytes = remainingAfterHalf
            throw URLError(.networkConnectionLost)
          }
          let file = directory.appendingPathComponent(candidate.fileName)
          try data.write(to: file)
          return StagedInstallerArtifact(
            artifact: candidate, fileURL: file, reusedExistingFile: false)
        }
      )
      orchestrator.begin(
        payload: StagedInstallerArtifact(
          artifact: artifact, fileURL: canonical, reusedExistingFile: false))
      try await orchestrator.waitUntilVerified { _ in }
      XCTAssertEqual(attempts.values.count, 2)
      XCTAssertEqual(orchestrator.currentState(), .verified)
    }

    func testCancelBeforeStartPreventsDownload() async throws {
      let workStarted = RecordingBox<Int>()
      let workController = PayloadPrefetchController(
        freeSpace: MockFreeSpace(bytes: 8_000_000_000),
        keepAwake: MockKeepAwake()
      )
      await workController.cancel()
      await workController.start(requiredBytes: 100) {
        workStarted.append(1)
      }
      do {
        try await workController.waitUntilVerified()
        XCTFail("Expected cancellation")
      } catch let error as PayloadPrefetchError {
        XCTAssertEqual(error, .cancelled)
      }
      XCTAssertEqual(workStarted.values.count, 0)
      let workState = await workController.currentState()
      XCTAssertEqual(workState, .cancelled)

      let downloader = MockPrefetchDownloader()
      let downloaderController = PayloadPrefetchController(
        freeSpace: MockFreeSpace(bytes: 8_000_000_000),
        keepAwake: MockKeepAwake()
      )
      await downloaderController.cancel()
      await downloaderController.start(requiredBytes: 100, downloader: downloader)
      do {
        try await downloaderController.waitUntilVerified()
        XCTFail("Expected cancellation")
      } catch let error as PayloadPrefetchError {
        XCTAssertEqual(error, .cancelled)
      }
      XCTAssertEqual(downloader.starts, 0)
      let downloaderState = await downloaderController.currentState()
      XCTAssertEqual(downloaderState, .cancelled)
    }

    func testRestartingControllerDoesNotClobberNewRun() async throws {
      let firstEntered = DispatchSemaphore(value: 0)
      let secondEntered = DispatchSemaphore(value: 0)
      let firstReleased = DispatchSemaphore(value: 0)
      let releaseSecond = DispatchSemaphore(value: 0)
      defer { releaseSecond.signal() }
      let states = RecordingBox<PayloadPrefetchState>()
      let timeouts = RecordingBox<String>()
      let keepAwake = MockKeepAwake(onRelease: { firstReleased.signal() })
      let controller = PayloadPrefetchController(
        freeSpace: MockFreeSpace(bytes: 8_000_000_000),
        keepAwake: keepAwake,
        onState: { states.append($0) }
      )
      await controller.start(
        requiredBytes: 100,
        downloader: GatedPrefetchDownloader(
          onStart: { firstEntered.signal() },
          onTimeout: { timeouts.append($0) },
          waitBeforeLateProgress: secondEntered,
          emitProgressAfterCancel: true,
          returnNormallyAfterCancel: true
        )
      )
      let enteredFirst = await waitForSemaphore(firstEntered, timeoutSeconds: 5)
      guard enteredFirst else {
        await controller.cancel()
        return XCTFail("First run did not enter download before timeout")
      }

      await controller.start(
        requiredBytes: 100,
        downloader: GatedPrefetchDownloader(
          onStart: { secondEntered.signal() },
          onTimeout: { timeouts.append($0) },
          waitForRelease: releaseSecond
        )
      )
      // First run only releases keepAwake after its stale progress and
      // reportVerifying callbacks have both executed on the actor.
      let releasedFirst = await waitForSemaphore(firstReleased, timeoutSeconds: 5)
      guard releasedFirst else {
        await controller.cancel()
        return XCTFail("Superseded run did not unwind before timeout")
      }
      guard timeouts.values.isEmpty else {
        await controller.cancel()
        return XCTFail("Unexpected fixture timeouts: \(timeouts.values)")
      }

      let duringSecond = await controller.currentState()
      XCTAssertEqual(duringSecond, .downloading(completed: 0, total: 100))
      releaseSecond.signal()
      do {
        try await waitUntilVerified(controller, timeout: .seconds(5))
      } catch {
        await controller.cancel()
        throw error
      }
      XCTAssertEqual(timeouts.values, [])
      let state = await controller.currentState()
      XCTAssertEqual(state, .verified)
      XCTAssertFalse(states.values.contains(.cancelled))
      XCTAssertFalse(states.values.contains(.downloading(completed: 99, total: 100)))
    }

    func testWaitUntilVerifiedTimeoutCancelsStuckController() async throws {
      let controller = PayloadPrefetchController(
        freeSpace: MockFreeSpace(bytes: 8_000_000_000),
        keepAwake: MockKeepAwake()
      )
      do {
        try await waitUntilVerified(controller, timeout: .milliseconds(20))
        XCTFail("Expected timeout error")
      } catch let error as PayloadPrefetchError {
        XCTAssertEqual(error, .failed("Timed out waiting for verification"))
      }
      let state = await controller.currentState()
      XCTAssertEqual(state, .cancelled)
    }

    private func waitUntilVerified(
      _ controller: PayloadPrefetchController,
      timeout: Duration
    ) async throws {
      try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask {
          try await controller.waitUntilVerified()
        }
        group.addTask {
          try await Task.sleep(for: timeout)
          throw PayloadPrefetchError.failed("Timed out waiting for verification")
        }
        do {
          try await group.next()
          group.cancelAll()
        } catch {
          await controller.cancel()
          group.cancelAll()
          throw error
        }
      }
    }

    private func flakyController(
      delays: [Duration] = [.zero, .zero]
    ) -> PayloadPrefetchController {
      PayloadPrefetchController(
        freeSpace: MockFreeSpace(bytes: 8_000_000_000),
        keepAwake: MockKeepAwake(),
        retryDelays: delays,
        sleep: { _ in }
      )
    }

    // Issue #257: one dropped connection during the 3.9 GB download ended the
    // prefetch for good, leaving Install disabled.
    func testRetriesADroppedConnectionThenVerifies() async throws {
      let attempts = RecordingBox<Int>()
      let controller = flakyController()
      await controller.start(requiredBytes: 100) {
        attempts.append(1)
        if attempts.values.count == 1 {
          throw URLError(.networkConnectionLost)
        }
      }
      try await controller.waitUntilVerified()
      let state = await controller.currentState()
      XCTAssertEqual(state, .verified)
      XCTAssertEqual(attempts.values.count, 2)
    }

    func testRetriesServerErrorsButNotForever() async throws {
      let attempts = RecordingBox<Int>()
      let controller = flakyController(delays: [.zero, .zero])
      await controller.start(requiredBytes: 100) {
        attempts.append(1)
        throw ArtifactStageError.unexpectedHTTPStatus(503)
      }
      do {
        try await controller.waitUntilVerified()
        XCTFail("Expected the retries to run out")
      } catch {}
      XCTAssertEqual(attempts.values.count, 3)
      let state = await controller.currentState()
      XCTAssertEqual(state, .failed("The download server answered HTTP 503."))
    }

    func testADigestMismatchFailsAtOnceAndSaysSo() async throws {
      let attempts = RecordingBox<Int>()
      let controller = flakyController()
      await controller.start(requiredBytes: 100) {
        attempts.append(1)
        throw ArtifactStageError.digestMismatch(expected: "sha256:aa", actual: "sha256:bb")
      }
      do {
        try await controller.waitUntilVerified()
        XCTFail("Expected a digest failure")
      } catch {}
      XCTAssertEqual(attempts.values.count, 1)
      let state = await controller.currentState()
      guard case .failed(let reason) = state else {
        return XCTFail("Expected failed, got \(state)")
      }
      XCTAssertTrue(reason.contains("does not match the signed release"), reason)
      XCTAssertTrue(reason.contains("sha256:bb"), reason)
    }

    func testARetryThatGetsFurtherEarnsAFreshBudget() async throws {
      let attempts = RecordingBox<Int>()
      let box = ControllerBox()
      let controller = flakyController(delays: [.zero])
      box.controller = controller
      await controller.start(requiredBytes: 100) {
        attempts.append(1)
        let attempt = attempts.values.count
        if attempt <= 2 {
          await box.controller?.reportDownload(completed: UInt64(attempt * 10), total: 100)
          throw URLError(.networkConnectionLost)
        }
      }
      try await controller.waitUntilVerified()
      XCTAssertEqual(attempts.values.count, 3)
    }

    func testCancellingDuringTheBackoffStopsTheDownload() async throws {
      let attempts = RecordingBox<Int>()
      let controller = PayloadPrefetchController(
        freeSpace: MockFreeSpace(bytes: 8_000_000_000),
        keepAwake: MockKeepAwake(),
        retryDelays: [.seconds(30)]
      )
      await controller.start(requiredBytes: 100) {
        attempts.append(1)
        throw URLError(.timedOut)
      }
      try await Task.sleep(for: .milliseconds(80))
      var state = await controller.currentState()
      guard case .paused = state else {
        return XCTFail("Expected paused during the backoff, got \(state)")
      }
      await controller.cancel()
      do {
        try await controller.waitUntilVerified()
        XCTFail("Expected cancellation")
      } catch let error as PayloadPrefetchError {
        XCTAssertEqual(error, .cancelled)
      }
      try await Task.sleep(for: .milliseconds(40))
      state = await controller.currentState()
      XCTAssertEqual(state, .cancelled)
      XCTAssertEqual(attempts.values.count, 1)
    }

    func testARetryCreditsOnlyBytesTheStagerKept() async throws {
      let freeSpace = MutableFreeSpace(bytes: 100)
      let box = ControllerBox()
      let controller = PayloadPrefetchController(
        freeSpace: freeSpace,
        keepAwake: MockKeepAwake(),
        retryDelays: [.zero],
        sleep: { _ in },
        retainedBytes: { 0 }
      )
      box.controller = controller
      await controller.start(requiredBytes: 100) {
        await box.controller?.reportDownload(completed: 60, total: 100)
        freeSpace.bytes = 50
        throw URLError(.networkConnectionLost)
      }
      do {
        try await controller.waitUntilVerified()
        XCTFail("Expected the retry to need the full space again")
      } catch let error as PayloadPrefetchError {
        guard case .insufficientSpace(let required, _) = error else {
          return XCTFail("Expected insufficientSpace, got \(error)")
        }
        XCTAssertEqual(required, 100)
      }
    }

    func testTryAgainRestartsAFailedDownloadAndReclaimsItsDirectory() async throws {
      let data = Data("retry-payload".utf8)
      let artifact = try pinnedPayload(data)
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "prefetch-retry-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let canonical = root.appendingPathComponent(artifact.fileName)
      let attempts = RecordingBox<URL>()
      let orchestrator = PayloadPrefetchOrchestrator(
        makeKeepAwake: { MockKeepAwake() },
        makeFreeSpace: { _ in MockFreeSpace(bytes: 8_000_000_000) },
        matchesPinned: { VerifiedArtifactStager().matches($0, at: $1) },
        requiredFreeBytes: { VerifiedArtifactStager.requiredFreeBytes(forPayloadSize: $0) },
        stage: { artifact, directory, _ in
          attempts.append(directory)
          if attempts.values.count == 1 {
            try Data("left-behind part".utf8).write(
              to: directory.appendingPathComponent("part-1"))
            throw ArtifactStageError.digestMismatch(expected: "sha256:aa", actual: "sha256:bb")
          }
          let file = directory.appendingPathComponent(artifact.fileName)
          try data.write(to: file)
          return StagedInstallerArtifact(
            artifact: artifact, fileURL: file, reusedExistingFile: false)
        }
      )
      let payload = StagedInstallerArtifact(
        artifact: artifact, fileURL: canonical, reusedExistingFile: false)
      orchestrator.begin(payload: payload)
      do {
        try await orchestrator.waitUntilVerified { _ in }
        XCTFail("Expected the first attempt to fail")
      } catch {}
      guard case .failed(let reason) = orchestrator.currentState() else {
        return XCTFail("Expected failed, got \(orchestrator.currentState())")
      }
      XCTAssertTrue(reason.contains("does not match the signed release"), reason)
      let abandoned = try XCTUnwrap(attempts.values.first)
      XCTAssertTrue(FileManager.default.fileExists(atPath: abandoned.path))

      orchestrator.begin(payload: payload)
      // Gone before begin returns, so planning never counts the failed parts.
      XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
      try await orchestrator.waitUntilVerified { _ in }
      XCTAssertEqual(orchestrator.currentState(), .verified)
      XCTAssertEqual(attempts.values.count, 2)
      XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
      XCTAssertEqual(try Data(contentsOf: canonical), data)
    }

    func testANewWindowLeavesAnotherWindowsDownloadAlone() async throws {
      let data = Data("shared-payload".utf8)
      let artifact = try pinnedPayload(data)
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "prefetch-windows-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let canonical = root.appendingPathComponent(artifact.fileName)
      let firstDirectory = RecordingBox<URL>()
      func orchestrator(
        _ stage: @escaping PayloadPrefetchOrchestrator.StageHandler
      ) -> PayloadPrefetchOrchestrator {
        PayloadPrefetchOrchestrator(
          makeKeepAwake: { MockKeepAwake() },
          makeFreeSpace: { _ in MockFreeSpace(bytes: 8_000_000_000) },
          matchesPinned: { _, _ in false },
          requiredFreeBytes: { VerifiedArtifactStager.requiredFreeBytes(forPayloadSize: $0) },
          stage: stage
        )
      }
      let windowA = orchestrator { _, directory, _ in
        try Data("part".utf8).write(to: directory.appendingPathComponent("part-1"))
        firstDirectory.append(directory)
        try await Task.sleep(for: .seconds(30))
        throw CancellationError()
      }
      let windowB = orchestrator { artifact, directory, _ in
        let file = directory.appendingPathComponent(artifact.fileName)
        try data.write(to: file)
        return StagedInstallerArtifact(
          artifact: artifact, fileURL: file, reusedExistingFile: false)
      }
      let payload = StagedInstallerArtifact(
        artifact: artifact, fileURL: canonical, reusedExistingFile: false)
      windowA.begin(payload: payload)
      for _ in 0..<200 where firstDirectory.values.isEmpty {
        try await Task.sleep(for: .milliseconds(10))
      }
      let busy = try XCTUnwrap(firstDirectory.values.first)
      windowB.begin(payload: payload)
      try await windowB.waitUntilVerified { _ in }
      XCTAssertTrue(
        FileManager.default.fileExists(atPath: busy.appendingPathComponent("part-1").path))
      windowA.cancel()
    }

    func testCancellingRemovesThePartialDownload() async throws {
      let artifact = try pinnedPayload(Data("backed-out-payload".utf8))
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "prefetch-cancel-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let directories = RecordingBox<URL>()
      let orchestrator = PayloadPrefetchOrchestrator(
        makeKeepAwake: { MockKeepAwake() },
        makeFreeSpace: { _ in MockFreeSpace(bytes: 8_000_000_000) },
        matchesPinned: { _, _ in false },
        requiredFreeBytes: { VerifiedArtifactStager.requiredFreeBytes(forPayloadSize: $0) },
        stage: { _, directory, _ in
          try Data("part".utf8).write(to: directory.appendingPathComponent("part-1"))
          directories.append(directory)
          try await Task.sleep(for: .seconds(30))
          throw CancellationError()
        }
      )
      orchestrator.begin(
        payload: StagedInstallerArtifact(
          artifact: artifact, fileURL: root.appendingPathComponent(artifact.fileName),
          reusedExistingFile: false))
      for _ in 0..<200 where directories.values.isEmpty {
        try await Task.sleep(for: .milliseconds(10))
      }
      let partial = try XCTUnwrap(directories.values.first)
      let payload = StagedInstallerArtifact(
        artifact: artifact, fileURL: root.appendingPathComponent(artifact.fileName),
        reusedExistingFile: false)
      XCTAssertEqual(orchestrator.bytesOnDisk(for: payload), 4)

      orchestrator.cancel()

      // Synchronous, because quitting cancels and then exits.
      XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
      XCTAssertEqual(orchestrator.bytesOnDisk(for: payload), 0)
      XCTAssertEqual(orchestrator.currentState(), .idle)
    }

    func testAPromotedPayloadCountsAsFullyOnDisk() throws {
      let data = Data("promoted-payload".utf8)
      let artifact = try pinnedPayload(data)
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "prefetch-ondisk-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let canonical = root.appendingPathComponent(artifact.fileName)
      let payload = StagedInstallerArtifact(
        artifact: artifact, fileURL: canonical, reusedExistingFile: false)
      let orchestrator = PayloadPrefetchOrchestrator()
      XCTAssertEqual(orchestrator.bytesOnDisk(for: payload), 0)

      try Data("short".utf8).write(to: canonical)
      XCTAssertEqual(orchestrator.bytesOnDisk(for: payload), 0)

      try data.write(to: canonical)
      XCTAssertEqual(orchestrator.bytesOnDisk(for: payload), UInt64(data.count))
    }

    func testFailureReasonsNameTheCheck() {
      XCTAssertTrue(
        PayloadPrefetchFailure.reason(
          for: PayloadPrefetchError.insufficientSpace(
            requiredBytes: 7_750_765_576, availableBytes: 1_000_000_000)
        ).hasPrefix("Not enough free space"))
      XCTAssertTrue(
        PayloadPrefetchFailure.reason(for: URLError(.timedOut))
          .hasPrefix("The download was interrupted"))
      XCTAssertTrue(PayloadPrefetchFailure.isTransient(URLError(.timedOut)))
      XCTAssertTrue(
        PayloadPrefetchFailure.isTransient(ArtifactStageError.unexpectedHTTPStatus(0)))
      XCTAssertFalse(
        PayloadPrefetchFailure.isTransient(ArtifactStageError.unexpectedHTTPStatus(404)))
      XCTAssertFalse(
        PayloadPrefetchFailure.isTransient(
          ArtifactStageError.sizeMismatch(expected: 1, actual: 2)))
      XCTAssertFalse(PayloadPrefetchFailure.isTransient(URLError(.cancelled)))
    }

    func testFailsWhenTheVolumeIsTooSmall() async throws {
      let controller = PayloadPrefetchController(
        freeSpace: MockFreeSpace(bytes: 10),
        keepAwake: MockKeepAwake()
      )
      await controller.start(requiredBytes: 100, downloader: MockPrefetchDownloader())
      do {
        try await controller.waitUntilVerified()
        XCTFail("Expected insufficient space")
      } catch let error as PayloadPrefetchError {
        guard case .insufficientSpace = error else {
          return XCTFail("Expected insufficientSpace, got \(error)")
        }
      }
      let state = await controller.currentState()
      guard case .failed = state else {
        return XCTFail("Expected failed, got \(state)")
      }
    }

    func testResumeRequiresRemainingBytesPlusAssemblyHeadroom() async throws {
      let freeSpace = MutableFreeSpace(bytes: 8_000_000_000)
      let attempts = RecordingBox<Int>()
      let box = ControllerBox()
      let release = DispatchSemaphore(value: 0)
      defer { release.signal() }
      let controller = PayloadPrefetchController(
        freeSpace: freeSpace,
        keepAwake: MockKeepAwake(),
        retryDelays: [.zero],
        sleep: { _ in
          _ = await waitForSemaphore(release, timeoutSeconds: 5)
        }
      )
      box.controller = controller
      let payloadSize: UInt64 = 100
      let required = VerifiedArtifactStager.requiredFreeBytes(forPayloadSize: payloadSize)
      await controller.start(requiredBytes: required) {
        attempts.append(1)
        if attempts.values.count == 1 {
          await box.controller?.reportDownload(completed: 50, total: payloadSize)
          throw URLError(.networkConnectionLost)
        }
      }
      var paused: PayloadPrefetchState = .idle
      for _ in 0..<200 {
        paused = await controller.currentState()
        if case .paused = paused { break }
        try await Task.sleep(for: .milliseconds(10))
      }
      guard case .paused(let completed, _) = paused else {
        release.signal()
        return XCTFail("Expected paused, got \(paused)")
      }
      XCTAssertEqual(completed, 50)
      let remaining = VerifiedArtifactStager.requiredFreeBytes(
        forPayloadSize: payloadSize,
        alreadyOnDisk: completed
      )
      XCTAssertLessThan(remaining, required)
      freeSpace.bytes = remaining
      release.signal()
      try await controller.waitUntilVerified()
      let state = await controller.currentState()
      XCTAssertEqual(state, .verified)
      XCTAssertEqual(attempts.values.count, 2)
    }

    func testCancelStopsWaiters() async throws {
      let controller = PayloadPrefetchController(
        freeSpace: MockFreeSpace(bytes: 8_000_000_000),
        keepAwake: MockKeepAwake()
      )
      await controller.start(
        requiredBytes: 100,
        downloader: MockPrefetchDownloader(delayNanoseconds: 2_000_000_000)
      )
      await controller.cancel()
      do {
        try await controller.waitUntilVerified()
        XCTFail("Expected cancellation")
      } catch let error as PayloadPrefetchError {
        XCTAssertEqual(error, .cancelled)
      }
      let state = await controller.currentState()
      XCTAssertEqual(state, .cancelled)
    }

    func testOrchestratorReusesThePredecessorAndUsesUniqueWorkDirectories() async throws {
      let data = Data("payload-bytes".utf8)
      let artifact = try pinnedPayload(data)
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "prefetch-orch-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let canonical = root.appendingPathComponent(artifact.fileName)
      let payload = StagedInstallerArtifact(
        artifact: artifact, fileURL: canonical, reusedExistingFile: false)
      let stagedDirectories = RecordingBox<URL>()
      let required = RecordingBox<UInt64>()
      let states = RecordingBox<PayloadPrefetchState>()
      let orchestrator = PayloadPrefetchOrchestrator(
        makeKeepAwake: { MockKeepAwake() },
        makeFreeSpace: { _ in MockFreeSpace(bytes: 8_000_000_000) },
        matchesPinned: { _, _ in false },
        requiredFreeBytes: { size in
          let value = VerifiedArtifactStager.requiredFreeBytes(forPayloadSize: size)
          required.append(value)
          return value
        },
        stage: { artifact, directory, progress in
          stagedDirectories.append(directory)
          try await Task.sleep(for: .milliseconds(80))
          progress?(
            ArtifactStagingProgress(
              role: artifact.role, fileName: artifact.fileName, phase: .downloading,
              bytesCompleted: UInt64(data.count), totalBytes: UInt64(data.count)))
          let file = directory.appendingPathComponent(artifact.fileName)
          try data.write(to: file)
          progress?(
            ArtifactStagingProgress(
              role: artifact.role, fileName: artifact.fileName, phase: .verified,
              bytesCompleted: UInt64(data.count), totalBytes: UInt64(data.count)))
          return StagedInstallerArtifact(
            artifact: artifact, fileURL: file, reusedExistingFile: false)
        }
      )
      orchestrator.begin(payload: payload)
      orchestrator.begin(payload: payload)
      try await orchestrator.waitUntilVerified { states.append($0) }
      XCTAssertEqual(stagedDirectories.values.count, 1)
      XCTAssertTrue(stagedDirectories.values[0].lastPathComponent.hasPrefix("prefetch-"))
      XCTAssertNotEqual(stagedDirectories.values[0], root)
      XCTAssertEqual(
        required.values,
        [VerifiedArtifactStager.requiredFreeBytes(forPayloadSize: UInt64(data.count))]
      )
      XCTAssertTrue(states.values.contains { if case .downloading = $0 { true } else { false } })
      XCTAssertEqual(try Data(contentsOf: canonical), data)
    }

    func testOrchestratorHashesBeforePublishingVerified() async throws {
      let data = Data("cached-payload".utf8)
      let artifact = try pinnedPayload(data)
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "prefetch-hash-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let canonical = root.appendingPathComponent(artifact.fileName)
      try data.write(to: canonical)
      let staged = RecordingBox<Int>()
      let hashed = RecordingBox<Int>()
      let states = RecordingBox<PayloadPrefetchState>()
      let orchestrator = PayloadPrefetchOrchestrator(
        makeKeepAwake: { MockKeepAwake() },
        makeFreeSpace: { _ in MockFreeSpace(bytes: 8_000_000_000) },
        matchesPinned: { candidate, url in
          hashed.append(1)
          return VerifiedArtifactStager().matches(candidate, at: url)
        },
        requiredFreeBytes: { VerifiedArtifactStager.requiredFreeBytes(forPayloadSize: $0) },
        stage: { _, _, _ in
          staged.append(1)
          throw PayloadPrefetchError.failed("must not download a hashed cache")
        }
      )
      orchestrator.begin(
        payload: StagedInstallerArtifact(
          artifact: artifact, fileURL: canonical, reusedExistingFile: false))
      try await orchestrator.waitUntilVerified { states.append($0) }
      XCTAssertEqual(hashed.values.count, 1)
      XCTAssertEqual(staged.values.count, 0)
      XCTAssertTrue(states.values.contains(.verifying))
      XCTAssertEqual(orchestrator.currentState(), .verified)
    }

    func testOrchestratorCancelsThePredecessorOnANewArtifact() async throws {
      let first = try pinnedPayload(Data("first-payload".utf8), fileName: "first.bin")
      let second = try pinnedPayload(Data("second-payload".utf8), fileName: "second.bin")
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "prefetch-cancel-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let stagedNames = RecordingBox<String>()
      let orchestrator = PayloadPrefetchOrchestrator(
        makeKeepAwake: { MockKeepAwake() },
        makeFreeSpace: { _ in MockFreeSpace(bytes: 8_000_000_000) },
        matchesPinned: { _, _ in false },
        requiredFreeBytes: { VerifiedArtifactStager.requiredFreeBytes(forPayloadSize: $0) },
        stage: { artifact, directory, _ in
          stagedNames.append(artifact.fileName)
          if artifact.fileName == "first.bin" {
            try await Task.sleep(for: .seconds(2))
            try Task.checkCancellation()
          }
          let file = directory.appendingPathComponent(artifact.fileName)
          try Data(artifact.fileName.utf8).write(to: file)
          return StagedInstallerArtifact(
            artifact: artifact, fileURL: file, reusedExistingFile: false)
        }
      )
      orchestrator.begin(
        payload: StagedInstallerArtifact(
          artifact: first, fileURL: root.appendingPathComponent(first.fileName),
          reusedExistingFile: false))
      try await Task.sleep(for: .milliseconds(40))
      orchestrator.begin(
        payload: StagedInstallerArtifact(
          artifact: second, fileURL: root.appendingPathComponent(second.fileName),
          reusedExistingFile: false))
      try await orchestrator.waitUntilVerified { _ in }
      XCTAssertEqual(orchestrator.currentState(), .verified)
      XCTAssertEqual(
        try Data(contentsOf: root.appendingPathComponent("second.bin")), Data("second.bin".utf8))
    }

    func testLateProgressCannotReopenAFinishedDownload() async throws {
      let controller = PayloadPrefetchController(
        freeSpace: MockFreeSpace(bytes: 8_000_000_000),
        keepAwake: MockKeepAwake()
      )
      await controller.start(requiredBytes: 100, downloader: MockPrefetchDownloader())
      try await controller.waitUntilVerified()

      await controller.reportVerifying()
      await controller.reportDownload(completed: 1, total: 2)

      let state = await controller.currentState()
      XCTAssertEqual(state, .verified)
    }

    func testAWatcherThatStopsLeavesTheDownloadRunning() async throws {
      let payload = try pinnedPayload(Data("payload".utf8))
      let release = DispatchSemaphore(value: 0)
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "prefetch-watch-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let orchestrator = PayloadPrefetchOrchestrator(
        makeKeepAwake: { MockKeepAwake() },
        makeFreeSpace: { _ in MockFreeSpace(bytes: 8_000_000_000) },
        matchesPinned: { _, _ in false },
        requiredFreeBytes: { VerifiedArtifactStager.requiredFreeBytes(forPayloadSize: $0) },
        stage: { artifact, directory, _ in
          await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
              release.wait()
              continuation.resume()
            }
          }
          let file = directory.appendingPathComponent(artifact.fileName)
          try Data("payload".utf8).write(to: file)
          return StagedInstallerArtifact(
            artifact: artifact, fileURL: file, reusedExistingFile: false)
        }
      )
      orchestrator.begin(
        payload: StagedInstallerArtifact(
          artifact: payload, fileURL: root.appendingPathComponent(payload.fileName),
          reusedExistingFile: false))

      let watcher = Task { try await orchestrator.waitUntilVerified { _ in } }
      try await Task.sleep(for: .milliseconds(50))
      watcher.cancel()
      do {
        try await watcher.value
        XCTFail("A cancelled watcher must stop waiting")
      } catch is CancellationError {}

      release.signal()
      try await orchestrator.waitUntilVerified { _ in }
      XCTAssertEqual(orchestrator.currentState(), .verified)
    }

    func testACancelledHashCannotPublishVerified() async throws {
      let payload = try pinnedPayload(Data("payload".utf8))
      let entered = DispatchSemaphore(value: 0)
      let release = DispatchSemaphore(value: 0)
      let orchestrator = PayloadPrefetchOrchestrator(
        makeKeepAwake: { MockKeepAwake() },
        makeFreeSpace: { _ in MockFreeSpace(bytes: 8_000_000_000) },
        matchesPinned: { _, _ in
          entered.signal()
          release.wait()
          return true
        },
        requiredFreeBytes: { VerifiedArtifactStager.requiredFreeBytes(forPayloadSize: $0) },
        stage: { _, _, _ in throw CancellationError() }
      )
      orchestrator.begin(
        payload: StagedInstallerArtifact(
          artifact: payload,
          fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(
            "hash-race-\(UUID().uuidString).bin"),
          reusedExistingFile: false))
      await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
          entered.wait()
          continuation.resume()
        }
      }

      orchestrator.cancel()
      release.signal()
      try await Task.sleep(for: .milliseconds(100))

      XCTAssertEqual(orchestrator.currentState(), .idle)
    }

    private func pinnedPayload(_ data: Data, fileName: String = "os.bin") throws
      -> PinnedInstallerArtifact
    {
      try PinnedInstallerArtifact(
        role: "payload",
        sourceURL: URL(string: "https://example.com/\(fileName)")!,
        fileName: fileName,
        expectedDigest: "sha256:"
          + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
        expectedSizeBytes: UInt64(data.count)
      )
    }
  }

  private final class RecordingBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Value] = []
    func append(_ value: Value) {
      lock.withLock { storage.append(value) }
    }
    var values: [Value] {
      lock.withLock { storage }
    }
  }

  private struct MockFreeSpace: InstallerFreeSpaceChecking, Sendable {
    let bytes: UInt64
    func availableBytes() throws -> UInt64 { bytes }
  }

  private final class MutableFreeSpace: InstallerFreeSpaceChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: UInt64

    init(bytes: UInt64) {
      storage = bytes
    }

    var bytes: UInt64 {
      get { lock.withLock { storage } }
      set { lock.withLock { storage = newValue } }
    }

    func availableBytes() throws -> UInt64 { bytes }
  }

  private final class ControllerBox: @unchecked Sendable {
    var controller: PayloadPrefetchController?
  }

  private func waitForSemaphore(
    _ semaphore: DispatchSemaphore,
    timeoutSeconds: Int
  ) async -> Bool {
    await withCheckedContinuation { continuation in
      DispatchQueue.global().async {
        let result = semaphore.wait(timeout: .now() + .seconds(timeoutSeconds))
        continuation.resume(returning: result == .success)
      }
    }
  }

  private final class MockKeepAwake: InstallerKeepAwakeHolding, @unchecked Sendable {
    private let lock = NSLock()
    private let onRelease: (@Sendable () -> Void)?
    private var acquiredCount = 0
    private var releasedCount = 0

    init(onRelease: (@Sendable () -> Void)? = nil) {
      self.onRelease = onRelease
    }

    var acquired: Int { lock.withLock { acquiredCount } }
    var released: Int { lock.withLock { releasedCount } }

    func acquire() {
      lock.withLock { acquiredCount += 1 }
    }

    func release() {
      lock.withLock { releasedCount += 1 }
      onRelease?()
    }
  }

  private final class GatedPrefetchDownloader: PayloadPrefetchDownloading, @unchecked Sendable {
    private let onStart: (@Sendable () -> Void)?
    private let onTimeout: (@Sendable (String) -> Void)?
    private let waitForRelease: DispatchSemaphore?
    private let waitBeforeLateProgress: DispatchSemaphore?
    private let emitProgressAfterCancel: Bool
    private let returnNormallyAfterCancel: Bool

    init(
      onStart: (@Sendable () -> Void)? = nil,
      onTimeout: (@Sendable (String) -> Void)? = nil,
      waitForRelease: DispatchSemaphore? = nil,
      waitBeforeLateProgress: DispatchSemaphore? = nil,
      emitProgressAfterCancel: Bool = false,
      returnNormallyAfterCancel: Bool = false
    ) {
      self.onStart = onStart
      self.onTimeout = onTimeout
      self.waitForRelease = waitForRelease
      self.waitBeforeLateProgress = waitBeforeLateProgress
      self.emitProgressAfterCancel = emitProgressAfterCancel
      self.returnNormallyAfterCancel = returnNormallyAfterCancel
    }

    func download(
      report: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws {
      onStart?()
      if let waitForRelease {
        guard await waitForSemaphore(waitForRelease, timeoutSeconds: 5) else {
          onTimeout?("waitForRelease")
          throw PayloadPrefetchError.failed("Timed out waiting to release successor download")
        }
        try Task.checkCancellation()
        report(100, 100)
        return
      }
      do {
        try await Task.sleep(for: .seconds(30))
      } catch {
        if let waitBeforeLateProgress {
          guard await waitForSemaphore(waitBeforeLateProgress, timeoutSeconds: 5) else {
            onTimeout?("waitBeforeLateProgress")
            throw error
          }
        }
        if emitProgressAfterCancel {
          report(99, 100)
        }
        if returnNormallyAfterCancel {
          return
        }
        throw error
      }
    }
  }

  private final class MockPrefetchDownloader: PayloadPrefetchDownloading, @unchecked Sendable {
    let delayNanoseconds: UInt64
    private(set) var starts = 0

    init(delayNanoseconds: UInt64 = 0) {
      self.delayNanoseconds = delayNanoseconds
    }

    func download(
      report: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws {
      starts += 1
      report(50, 100)
      if starts == 1, delayNanoseconds > 0 {
        try await Task.sleep(nanoseconds: delayNanoseconds)
      }
      try Task.checkCancellation()
      report(100, 100)
    }
  }
#endif
