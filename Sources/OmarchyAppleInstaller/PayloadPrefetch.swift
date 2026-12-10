#if os(macOS)
  import Foundation
  import IOKit.pwr_mgt

  public protocol InstallerFreeSpaceChecking: Sendable {
    func availableBytes() throws -> UInt64
  }

  public protocol InstallerKeepAwakeHolding: Sendable {
    func acquire()
    func release()
  }

  public protocol PayloadPrefetchDownloading: Sendable {
    func download(
      report: @escaping @Sendable (_ completed: UInt64, _ total: UInt64) -> Void
    ) async throws
  }

  public enum PayloadPrefetchError: Error, Equatable, Sendable {
    case insufficientSpace(requiredBytes: UInt64, availableBytes: UInt64)
    case cancelled
    case failed(String)
  }

  /// Marks a transient download failure whose inner downloader already spent
  /// its retry budget, so outer prefetch retries do not multiply the wait.
  struct RetryExhaustedError: Error, Sendable {
    let underlying: any Error
  }

  /// Sorts prefetch errors into ones a later attempt can get past and says,
  /// in one sentence, what went wrong. The sentence is what the failed strip
  /// shows, so a report names the real check instead of a generic message.
  public enum PayloadPrefetchFailure {
    private static let transientURLErrors: Set<URLError.Code> = [
      .timedOut,
      .networkConnectionLost,
      .notConnectedToInternet,
      .cannotConnectToHost,
      .cannotFindHost,
      .dnsLookupFailed,
      .resourceUnavailable,
      .dataNotAllowed,
      .internationalRoamingOff,
      .callIsActive,
      .backgroundSessionWasDisconnected,
      .badServerResponse,
    ]

    private static let offlineURLErrors: Set<URLError.Code> = [
      .notConnectedToInternet,
      .dataNotAllowed,
      .internationalRoamingOff,
    ]

    /// Immediate no-connectivity errors where retrying an empty partial file
    /// inside a ranged downloader adds latency without preserving bytes.
    static func isOffline(_ error: any Error) -> Bool {
      guard let urlError = error as? URLError else {
        return false
      }
      return offlineURLErrors.contains(urlError.code)
    }

    /// Network faults and server-side hiccups. Size and digest mismatches,
    /// space, and staging conflicts are not retried.
    public static func isTransient(_ error: any Error) -> Bool {
      if error is RetryExhaustedError {
        return false
      }
      if let urlError = error as? URLError {
        return transientURLErrors.contains(urlError.code)
      }
      if case ArtifactStageError.unexpectedHTTPStatus(let status) = error {
        return status == 0 || status == 408 || status == 429 || (500...599).contains(status)
      }
      return false
    }

    public static func reason(for error: any Error) -> String {
      switch error {
      case let exhausted as RetryExhaustedError:
        return reason(for: exhausted.underlying)
      case PayloadPrefetchError.failed(let message):
        return message
      case PayloadPrefetchError.insufficientSpace(let required, let available):
        return "Not enough free space: the download needs \(bytes(required)) and "
          + "\(bytes(available)) is free."
      case PayloadPrefetchError.cancelled:
        return "The download was stopped."
      case ArtifactStageError.digestMismatch(let expected, let actual):
        return "The downloaded file does not match the signed release "
          + "(expected \(expected), got \(actual))."
      case ArtifactStageError.sizeMismatch(let expected, let actual):
        return "The downloaded file does not match the signed release "
          + "(expected \(expected) bytes, got \(actual))."
      case ArtifactStageError.unexpectedHTTPStatus(let status):
        return "The download server answered HTTP \(status)."
      case ArtifactStageError.destinationConflict(let name):
        return "A different copy of \(name) is already in the installer's staging folder."
      case ArtifactStageError.bundledArtifactMissing(let name):
        return "The offline installer is missing \(name). Download a complete copy."
      case let urlError as URLError:
        return "The download was interrupted: \(urlError.localizedDescription)"
      default:
        return "The download failed: \(String(describing: error))"
      }
    }

    private static func bytes(_ value: UInt64) -> String {
      ByteCountFormatter.string(
        fromByteCount: Int64(clamping: value), countStyle: .file)
    }
  }

  public enum PayloadPrefetchState: Equatable, Sendable {
    case idle
    case downloading(completed: UInt64, total: UInt64)
    case paused(completed: UInt64, total: UInt64)
    case verifying
    case verified
    case failed(String)
    case cancelled
  }

  /// Downloads and verifies the selected channel while the disk-size screen is
  /// up using whatever internet connection is available; quitting cancels.
  public actor PayloadPrefetchController {
    private let requiresNetwork: Bool
    private let freeSpace: any InstallerFreeSpaceChecking
    private let keepAwake: any InstallerKeepAwakeHolding
    private let onState: @Sendable (PayloadPrefetchState) -> Void
    private var state: PayloadPrefetchState = .idle
    private var runID = UUID()
    private var runTask: Task<Void, Error>?
    private var waiters: [CheckedContinuation<Void, Error>] = []
    private let retryDelays: [Duration]
    private let sleep: @Sendable (Duration) async throws -> Void
    private let retainedBytes: (@Sendable () -> UInt64)?

    /// A multi-gigabyte download meets dropped connections and stalls.
    /// Each is retried after these delays; the count starts again once a retry
    /// gets further than the one before.
    public static let defaultRetryDelays: [Duration] = [
      .seconds(2), .seconds(5), .seconds(15), .seconds(30), .seconds(60),
    ]

    public init(
      freeSpace: any InstallerFreeSpaceChecking,
      keepAwake: any InstallerKeepAwakeHolding,
      retryDelays: [Duration] = PayloadPrefetchController.defaultRetryDelays,
      sleep: @escaping @Sendable (Duration) async throws -> Void = {
        try await Task.sleep(for: $0)
      },
      retainedBytes: (@Sendable () -> UInt64)? = nil,
      requiresNetwork: Bool = true,
      onState: @escaping @Sendable (PayloadPrefetchState) -> Void = { _ in }
    ) {
      self.requiresNetwork = requiresNetwork
      self.freeSpace = freeSpace
      self.keepAwake = keepAwake
      self.retryDelays = retryDelays
      self.sleep = sleep
      self.retainedBytes = retainedBytes
      self.onState = onState
    }

    public func currentState() -> PayloadPrefetchState {
      state
    }

    public func start(
      requiredBytes: UInt64,
      downloader: any PayloadPrefetchDownloading
    ) {
      guard state != .cancelled else {
        return
      }
      let nextRunID = UUID()
      runID = nextRunID
      state = .idle
      runTask?.cancel()
      runTask = Task {
        try await self.drive(runID: nextRunID, requiredBytes: requiredBytes) {
          let (progressStream, progressContinuation) = AsyncStream<(UInt64, UInt64)>.makeStream()
          let forwarder = Task { [weak self] in
            for await (completed, total) in progressStream {
              await self?.reportDownload(completed: completed, total: total, for: nextRunID)
            }
          }
          do {
            try await downloader.download { completed, total in
              progressContinuation.yield((completed, total))
            }
          } catch {
            progressContinuation.finish()
            await forwarder.value
            throw error
          }
          progressContinuation.finish()
          await forwarder.value
          await self.reportVerifying(for: nextRunID)
        }
      }
    }

    public func start(
      requiredBytes: UInt64,
      work: @escaping @Sendable () async throws -> Void
    ) {
      guard state != .cancelled else {
        return
      }
      let nextRunID = UUID()
      runID = nextRunID
      state = .idle
      runTask?.cancel()
      runTask = Task {
        try await self.drive(runID: nextRunID, requiredBytes: requiredBytes, work: work)
      }
    }

    public func reportDownload(completed: UInt64, total: UInt64) {
      guard case .downloading = state else {
        return
      }
      setState(.downloading(completed: completed, total: total))
    }

    /// Only a running download moves to verifying; a late hop after the
    /// download finished, failed or was cancelled is ignored.
    public func reportVerifying() {
      guard case .downloading = state else {
        return
      }
      setState(.verifying)
    }

    private func reportDownload(completed: UInt64, total: UInt64, for runID: UUID) {
      guard self.runID == runID else {
        return
      }
      reportDownload(completed: completed, total: total)
    }

    private func reportVerifying(for runID: UUID) {
      guard self.runID == runID else {
        return
      }
      reportVerifying()
    }

    public func cancel() {
      runID = UUID()
      setState(.cancelled)
      runTask?.cancel()
      failWaiters(PayloadPrefetchError.cancelled)
    }

    public func waitUntilVerified() async throws {
      switch state {
      case .verified:
        return
      case .failed(let message):
        throw PayloadPrefetchError.failed(message)
      case .cancelled:
        throw PayloadPrefetchError.cancelled
      default:
        break
      }
      try await withCheckedThrowingContinuation { continuation in
        waiters.append(continuation)
      }
    }

    private func drive(
      runID: UUID,
      requiredBytes: UInt64,
      work: @escaping @Sendable () async throws -> Void
    ) async throws {
      var completed: UInt64 = 0
      var total: UInt64 = requiredBytes
      var transientFailures = 0
      var furthestFailure: UInt64 = 0
      while !Task.isCancelled {
        guard self.runID == runID else {
          return
        }
        if case .cancelled = state {
          return
        }
        if case .paused(let current, let knownTotal) = state {
          completed = current
          total = knownTotal
        } else if case .downloading(let current, let knownTotal) = state {
          completed = current
          total = knownTotal
        }
        do {
          let available = try freeSpace.availableBytes()
          // An interrupted transfer starts again from zero; only files the
          // stager kept (verified parts) already occupy their share.
          let credited = retainedBytes.map { min(completed, $0()) } ?? completed
          let requiredNow = requiredBytes > credited ? requiredBytes - credited : 0
          if available < requiredNow {
            let error = PayloadPrefetchError.insufficientSpace(
              requiredBytes: requiredNow,
              availableBytes: available
            )
            setState(.failed(PayloadPrefetchFailure.reason(for: error)))
            failWaiters(error)
            return
          }
        } catch {
          setState(.failed(PayloadPrefetchFailure.reason(for: error)))
          failWaiters(error)
          return
        }

        setState(requiresNetwork ? .downloading(completed: completed, total: total) : .verifying)
        do {
          keepAwake.acquire()
          defer { keepAwake.release() }
          try await work()
          try Task.checkCancellation()
          guard self.runID == runID, state != .cancelled else {
            return
          }
          setState(.verified)
          resumeWaiters()
          return
        } catch is CancellationError {
          guard self.runID == runID else {
            return
          }
          if case .cancelled = state {
            return
          }
          setState(.cancelled)
          failWaiters(PayloadPrefetchError.cancelled)
          return
        } catch PayloadPrefetchError.cancelled {
          guard self.runID == runID else {
            return
          }
          if case .cancelled = state {
            return
          }
          setState(.cancelled)
          failWaiters(PayloadPrefetchError.cancelled)
          return
        } catch {
          guard self.runID == runID else {
            return
          }
          if case .cancelled = state {
            return
          }
          if case .downloading(let current, let knownTotal) = state {
            completed = current
            total = knownTotal
          }
          if let exhausted = error as? RetryExhaustedError {
            setState(.failed(PayloadPrefetchFailure.reason(for: exhausted.underlying)))
            failWaiters(exhausted.underlying)
            return
          }
          if PayloadPrefetchFailure.isTransient(error) {
            if completed > furthestFailure {
              transientFailures = 0
              furthestFailure = completed
            }
            if transientFailures < retryDelays.count {
              let delay = retryDelays[transientFailures]
              transientFailures += 1
              setState(.paused(completed: completed, total: total))
              do {
                try await sleep(delay)
              } catch {
                break
              }
              continue
            }
          }
          setState(.failed(PayloadPrefetchFailure.reason(for: error)))
          failWaiters(error)
          return
        }
      }
      guard self.runID == runID else {
        return
      }
      if case .cancelled = state {
        return
      }
      setState(.cancelled)
      failWaiters(PayloadPrefetchError.cancelled)
    }

    private func setState(_ next: PayloadPrefetchState) {
      state = next
      onState(next)
    }

    private func resumeWaiters() {
      let pending = waiters
      waiters.removeAll()
      for waiter in pending {
        waiter.resume()
      }
    }

    private func failWaiters(_ error: any Error) {
      let pending = waiters
      waiters.removeAll()
      for waiter in pending {
        waiter.resume(throwing: error)
      }
    }
  }

  public struct StagingVolumeFreeSpace: InstallerFreeSpaceChecking, Sendable {
    private let directory: URL

    public init(directory: URL) {
      self.directory = directory
    }

    public func availableBytes() throws -> UInt64 {
      let values = try directory.resourceValues(forKeys: [
        .volumeAvailableCapacityForImportantUsageKey
      ])
      let available = values.volumeAvailableCapacityForImportantUsage ?? 0
      return available > 0 ? UInt64(available) : 0
    }
  }

  /// Best-effort IOKit `NoIdleSleepAssertion` holder used during downloads and
  /// privileged disk operations. Acquisition logs failures without aborting
  /// headless/virtualized environments; release retries once on error and
  /// attempts final cleanup in `deinit` if an assertion ID is still held.
  public final class IOPMInstallerKeepAwake: InstallerKeepAwakeHolding, @unchecked Sendable {
    private let lock = NSLock()
    private let reason: String
    private var assertionID = IOPMAssertionID(0)
    private var holdCount = 0
    private var hasAssertion = false

    public var isAssertionHeld: Bool {
      lock.withLock { hasAssertion }
    }

    public init(reason: String = "Omarchy installer downloading") {
      self.reason = reason
    }

    deinit {
      lock.lock()
      let stillHeld = hasAssertion
      let id = assertionID
      hasAssertion = false
      assertionID = IOPMAssertionID(0)
      lock.unlock()
      if stillHeld {
        _ = IOPMAssertionRelease(id)
      }
    }

    public func acquire() {
      lock.lock()
      defer { lock.unlock() }
      holdCount += 1
      guard !hasAssertion else { return }
      var identifier = IOPMAssertionID(0)
      let created = IOPMAssertionCreateWithName(
        kIOPMAssertionTypeNoIdleSleep as CFString,
        IOPMAssertionLevel(kIOPMAssertionLevelOn),
        reason as CFString,
        &identifier
      )
      guard created == kIOReturnSuccess else {
        fputs("IOPMAssertionCreateWithName failed (\(created)) for reason: \(reason)\n", stderr)
        return
      }
      assertionID = identifier
      hasAssertion = true
    }

    public func release() {
      lock.lock()
      defer { lock.unlock() }
      guard holdCount > 0 else { return }
      holdCount -= 1
      guard holdCount == 0, hasAssertion else { return }
      var released = IOPMAssertionRelease(assertionID)
      if released != kIOReturnSuccess {
        released = IOPMAssertionRelease(assertionID)
      }
      if released == kIOReturnSuccess {
        hasAssertion = false
        assertionID = IOPMAssertionID(0)
      } else {
        fputs("IOPMAssertionRelease failed (\(released)) for assertion \(assertionID)\n", stderr)
      }
    }
  }

  /// One live prefetch at a time: reuse the in-flight controller when the
  /// artifact is unchanged, otherwise cancel it before starting a unique work
  /// directory so staging filenames cannot collide.
  public final class PayloadPrefetchOrchestrator: @unchecked Sendable {
    public typealias StageHandler =
      @Sendable (
        PinnedInstallerArtifact, URL, ArtifactStagingProgressHandler?
      ) async throws -> StagedInstallerArtifact

    private let lock = NSLock()
    private let makeKeepAwake: @Sendable () -> any InstallerKeepAwakeHolding
    private let makeFreeSpace: @Sendable (URL) -> any InstallerFreeSpaceChecking
    private let matchesPinned: @Sendable (PinnedInstallerArtifact, URL) -> Bool
    private let requiredFreeBytes: @Sendable (UInt64) -> UInt64
    private let requiresNetwork: @Sendable (PinnedInstallerArtifact) -> Bool
    private let stage: StageHandler

    private var generation = UUID()
    private var controller: PayloadPrefetchController?
    private var runningArtifact: PinnedInstallerArtifact?
    private var runningDestination: URL?
    private var latest: PayloadPrefetchState = .idle
    private var observers: [UUID: @Sendable (PayloadPrefetchState) -> Void] = [:]
    private var waiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private var cancelEpoch: UInt64 = 0
    /// Work directories this orchestrator created for earlier generations.
    /// Another window's orchestrator shares the staging folder, so only
    /// these are ever reclaimed.
    private var ownedWorkDirectories: [URL] = []

    public convenience init() {
      self.init(
        makeKeepAwake: { IOPMInstallerKeepAwake() },
        makeFreeSpace: { StagingVolumeFreeSpace(directory: $0) },
        matchesPinned: { VerifiedArtifactStager().matches($0, at: $1) },
        requiredFreeBytes: { VerifiedArtifactStager.requiredFreeBytes(forPayloadSize: $0) },
        requiresNetwork: { VerifiedArtifactStager().requiresNetwork(for: $0) },
        stage: { artifact, directory, progress in
          try await InstallerAssetPreparer(
            stager: VerifiedArtifactStager(hasOuterRetryController: true)
          ).stagePayload(
            artifact, in: directory, progress: progress)
        }
      )
    }

    public init(
      makeKeepAwake: @escaping @Sendable () -> any InstallerKeepAwakeHolding,
      makeFreeSpace: @escaping @Sendable (URL) -> any InstallerFreeSpaceChecking,
      matchesPinned: @escaping @Sendable (PinnedInstallerArtifact, URL) -> Bool,
      requiredFreeBytes: @escaping @Sendable (UInt64) -> UInt64,
      requiresNetwork: @escaping @Sendable (PinnedInstallerArtifact) -> Bool = { _ in true },
      stage: @escaping StageHandler
    ) {
      self.makeKeepAwake = makeKeepAwake
      self.makeFreeSpace = makeFreeSpace
      self.matchesPinned = matchesPinned
      self.requiredFreeBytes = requiredFreeBytes
      self.requiresNetwork = requiresNetwork
      self.stage = stage
    }

    public func currentState() -> PayloadPrefetchState {
      lock.withLock { latest }
    }

    public func begin(payload: StagedInstallerArtifact) {
      let artifact = payload.artifact
      let canonical = payload.fileURL
      let parent = canonical.deletingLastPathComponent()

      let reuse = lock.withLock { () -> Bool in
        if runningArtifact == artifact,
          runningDestination == canonical.standardizedFileURL
        {
          switch latest {
          case .failed, .cancelled:
            return false
          default:
            return true
          }
        }
        return false
      }
      if reuse {
        return
      }

      let predecessor: PayloadPrefetchController?
      let generation: UUID
      lock.lock()
      predecessor = controller
      controller = nil
      runningArtifact = artifact
      runningDestination = canonical.standardizedFileURL
      generation = UUID()
      self.generation = generation
      latest = .idle
      // Earlier generations are superseded under this lock hold and nothing
      // they produce is published any more, so their directories are
      // reclaimed now: before the space check, so Try again does not count a
      // failed run's parts as used, and before planning samples bytesOnDisk.
      // A successor appends its directory only while still current, so this
      // snapshot never holds it.
      let abandoned = ownedWorkDirectories
      ownedWorkDirectories.removeAll()
      lock.unlock()
      for directory in abandoned {
        try? FileManager.default.removeItem(at: directory)
      }

      Task {
        if let predecessor {
          await predecessor.cancel()
        }
        let stillCurrent = self.lock.withLock { self.generation == generation }
        guard stillCurrent else { return }
        self.publish(.verifying, generation: generation)
        if self.matchesPinned(artifact, canonical) {
          self.publish(.verified, generation: generation)
          return
        }

        let work = parent.appendingPathComponent(
          "prefetch-\(generation.uuidString.lowercased())",
          isDirectory: true
        )
        do {
          try FileManager.default.createDirectory(
            at: work,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
          )
        } catch {
          self.publish(
            .failed(PayloadPrefetchFailure.reason(for: error)), generation: generation)
          return
        }
        let owned = self.lock.withLock { () -> Bool in
          guard self.generation == generation else { return false }
          self.ownedWorkDirectories.append(work)
          return true
        }
        guard owned else {
          try? FileManager.default.removeItem(at: work)
          return
        }

        let controller = PayloadPrefetchController(
          freeSpace: self.makeFreeSpace(work),
          keepAwake: self.makeKeepAwake(),
          retainedBytes: { Self.regularFileBytes(in: work) },
          requiresNetwork: self.requiresNetwork(artifact),
          onState: { [weak self] state in
            self?.publish(state, generation: generation)
          }
        )
        let current = self.lock.withLock { () -> Bool in
          guard self.generation == generation else { return false }
          self.controller = controller
          return true
        }
        guard current else { return }

        let required = self.requiredFreeBytes(artifact.expectedSizeBytes)
        await controller.start(requiredBytes: required) {
          let (eventStream, eventContinuation) = AsyncStream<ArtifactStagingProgress>.makeStream()
          let forwarder = Task {
            for await event in eventStream {
              await controller.reportDownload(
                completed: event.bytesCompleted,
                total: event.totalBytes
              )
              if event.phase == .verified || event.phase == .assembling {
                await controller.reportVerifying()
              }
            }
          }
          let staged: StagedInstallerArtifact
          do {
            staged = try await self.stage(artifact, work) { event in
              eventContinuation.yield(event)
            }
          } catch {
            eventContinuation.finish()
            await forwarder.value
            throw error
          }
          eventContinuation.finish()
          await forwarder.value
          try Task.checkCancellation()
          try self.lock.withLock {
            guard self.generation == generation else { throw CancellationError() }
            try self.promote(staged.fileURL, to: canonical)
          }
          try? FileManager.default.removeItem(at: work)
        }
      }
    }

    /// Payload bytes already on the staging volume: the promoted file, or
    /// what this orchestrator's downloads hold so far.
    public func bytesOnDisk(for payload: StagedInstallerArtifact) -> UInt64 {
      let size = payload.artifact.expectedSizeBytes
      if let attributes = try? FileManager.default.attributesOfItem(
        atPath: payload.fileURL.path),
        attributes[.type] as? FileAttributeType == .typeRegular,
        (attributes[.size] as? NSNumber)?.uint64Value == size
      {
        return size
      }
      let owned = lock.withLock { ownedWorkDirectories }
      var total: UInt64 = 0
      for directory in owned {
        total &+= Self.regularFileBytes(in: directory)
      }
      return min(size, total)
    }

    public func waitUntilVerified(
      progress: @escaping @Sendable (PayloadPrefetchState) -> Void
    ) async throws {
      let token = UUID()
      let (current, epoch) = lock.withLock { () -> (PayloadPrefetchState, UInt64) in
        observers[token] = progress
        return (latest, cancelEpoch)
      }
      defer { lock.withLock { observers[token] = nil } }
      progress(current)
      switch current {
      case .verified:
        return
      case .failed(let message):
        throw PayloadPrefetchError.failed(message)
      case .cancelled:
        throw PayloadPrefetchError.cancelled
      default:
        break
      }
      // A watcher that stops watching leaves the shared download running.
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation {
          (continuation: CheckedContinuation<Void, any Error>) in
          lock.lock()
          if Task.isCancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
          }
          if cancelEpoch != epoch {
            lock.unlock()
            continuation.resume(throwing: PayloadPrefetchError.cancelled)
            return
          }
          switch latest {
          case .verified:
            lock.unlock()
            continuation.resume()
          case .failed(let message):
            lock.unlock()
            continuation.resume(throwing: PayloadPrefetchError.failed(message))
          case .cancelled:
            lock.unlock()
            continuation.resume(throwing: PayloadPrefetchError.cancelled)
          default:
            waiters[token] = continuation
            lock.unlock()
          }
        }
      } onCancel: {
        let waiter = lock.withLock { waiters.removeValue(forKey: token) }
        waiter?.resume(throwing: CancellationError())
      }
    }

    public func cancel() {
      lock.lock()
      latest = .idle
      runningArtifact = nil
      runningDestination = nil
      cancelEpoch &+= 1
      let existing = controller
      controller = nil
      generation = UUID()
      let pending = Array(waiters.values)
      waiters.removeAll()
      let observers = Array(self.observers.values)
      // Backing out leaves no partial download behind. Only directories taken
      // here are removed, so a download begun after this cancel keeps its own.
      // Removal is immediate because quitting also cancels, and the process
      // may exit before a deferred task runs.
      let abandoned = ownedWorkDirectories
      ownedWorkDirectories.removeAll()
      lock.unlock()
      for waiter in pending {
        waiter.resume(throwing: PayloadPrefetchError.cancelled)
      }
      if let existing {
        Task { await existing.cancel() }
      }
      for directory in abandoned {
        try? FileManager.default.removeItem(at: directory)
      }
      for observer in observers {
        observer(.idle)
      }
    }

    /// Checks and publishes under one lock hold, so a replaced or cancelled
    /// download can never write its result into the current one.
    private func publish(_ state: PayloadPrefetchState, generation: UUID) {
      let observers: [@Sendable (PayloadPrefetchState) -> Void]
      let pending: [CheckedContinuation<Void, any Error>]
      lock.lock()
      guard self.generation == generation else {
        lock.unlock()
        return
      }
      latest = state
      observers = Array(self.observers.values)
      switch state {
      case .verified:
        pending = Array(waiters.values)
        waiters.removeAll()
        lock.unlock()
        for waiter in pending {
          waiter.resume()
        }
      case .failed(let message):
        pending = Array(waiters.values)
        waiters.removeAll()
        lock.unlock()
        for waiter in pending {
          waiter.resume(throwing: PayloadPrefetchError.failed(message))
        }
      case .cancelled:
        pending = Array(waiters.values)
        waiters.removeAll()
        lock.unlock()
        for waiter in pending {
          waiter.resume(throwing: PayloadPrefetchError.cancelled)
        }
      default:
        pending = []
        lock.unlock()
      }
      _ = pending
      for observer in observers {
        observer(state)
      }
    }

    static func regularFileBytes(in directory: URL) -> UInt64 {
      guard
        let entries = try? FileManager.default.contentsOfDirectory(
          at: directory, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey])
      else { return 0 }
      var total: UInt64 = 0
      for entry in entries {
        guard let values = try? entry.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
          values.isRegularFile == true, let size = values.fileSize, size > 0
        else { continue }
        total &+= UInt64(size)
      }
      return total
    }

    private func promote(_ staged: URL, to canonical: URL) throws {
      let fileManager = FileManager.default
      guard staged != canonical else { return }
      if fileManager.fileExists(atPath: canonical.path) {
        _ = try fileManager.replaceItemAt(canonical, withItemAt: staged)
      } else {
        try fileManager.moveItem(at: staged, to: canonical)
      }
    }
  }
#endif
