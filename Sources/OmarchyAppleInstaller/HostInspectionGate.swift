#if os(macOS)
  import Foundation

  /// Strict startup-only helper work probe used by `HostInspectionGate` before
  /// invoking `diskutil`. Checks for another open installer, `launchctl` job
  /// state, helper child processes, and — when the helper is alive with no
  /// child — queries `removalFinalization` over XPC so an in-process busy
  /// helper (credential validation or handoff import) never slips through.
  /// Any missing or failed RPC reply fails closed as `.unknown`.
  public struct StartupHelperWorkProbe: Sendable {
    struct ProcessSnapshot: Sendable, Equatable {
      let observation: InstallerHelperWorkObservation
      let helperAliveWithoutChild: Bool
    }

    private let processObserver: @Sendable () async -> ProcessSnapshot
    private let finalizationQuery: @Sendable () async -> RemovalFinalization?
    private let isOutdatedHelper: @Sendable () async -> Bool

    public init(
      submitter: @escaping @Sendable () throws -> AuthenticatedEngineXPCSubmitter
    ) {
      self.processObserver = Self.liveProcessSnapshot
      self.finalizationQuery = {
        guard let client = try? submitter() else { return nil }
        return await client.removalFinalization(ticket: UUID())
      }
      self.isOutdatedHelper = {
        await Self.liveHelperIsOutdated(submitter: submitter)
      }
    }

    init(
      processObserver: @escaping @Sendable () async -> ProcessSnapshot,
      finalizationQuery: @escaping @Sendable () async -> RemovalFinalization?,
      isOutdatedHelper: @escaping @Sendable () async -> Bool = { false }
    ) {
      self.processObserver = processObserver
      self.finalizationQuery = finalizationQuery
      self.isOutdatedHelper = isOutdatedHelper
    }

    public func observeWork() async -> InstallerHelperWorkObservation {
      let snapshot = await processObserver()
      guard snapshot.helperAliveWithoutChild else {
        return snapshot.observation
      }
      if let reply = await finalizationQuery() {
        return reply == .busy ? .working : .idle
      }
      // An older helper that rejects this app or predates `removalFinalization`
      // has already been verified to have no running child process and no other
      // open installer window. Treat it as idle so startup can reach the
      // authorized helper-replacement flow instead of stranding the user.
      if await isOutdatedHelper() {
        return .idle
      }
      return .unknown
    }

    private static func liveHelperIsOutdated(
      submitter: @escaping @Sendable () throws -> AuthenticatedEngineXPCSubmitter
    ) async -> Bool {
      let probe = SystemInstallerHelperProbe(submitter: submitter)
      return await evaluateOutdatedHelper(
        ping: await probe.ping(),
        isLoaded: { await probe.isLoaded() },
        reportedVersion: { await probe.reportedVersion() },
        installedVersion: { Self.installedHelperVersion() },
        bundledVersion: InstallerHelperProvisioner.bundledHelperVersion()
      )
    }

    static func evaluateOutdatedHelper(
      ping: AuthenticatedEngineXPCSubmitter.PingResult,
      isLoaded: @Sendable () async -> Bool,
      reportedVersion: @Sendable () async -> String?,
      installedVersion: @Sendable () -> String?,
      bundledVersion: String?
    ) async -> Bool {
      guard let bundled = bundledVersion, !bundled.isEmpty else {
        return false
      }
      switch ping {
      case .answered:
        // Only a confirmed non-empty version different from the bundled build
        // proves an older helper; a failed/nil version lookup fails closed.
        guard let reported = await reportedVersion(), !reported.isEmpty else {
          return false
        }
        return reported != bundled
      case .refused:
        // Only treat a refused ping as an idle outdated helper when launchd
        // shows the job loaded AND the installed helper binary on disk carries
        // a confirmed non-empty version strictly different from this app's build.
        guard await isLoaded(),
          let installed = installedVersion(), !installed.isEmpty
        else {
          return false
        }
        return installed != bundled
      case .noAnswer:
        return false
      }
    }

    static func installedHelperVersion(
      label: String = InstallerProductIdentity.helperIdentifier,
      launchDaemonPath: String = InstallerProductIdentity.systemLaunchDaemonPath
    ) -> String? {
      let binaryPath =
        HelperRemovalFate.jobProgram(atPath: launchDaemonPath)
        ?? "/Library/PrivilegedHelperTools/\(label)"
      let helper = URL(fileURLWithPath: binaryPath, isDirectory: false)
      guard FileManager.default.isExecutableFile(atPath: helper.path),
        let info = CFBundleCopyInfoDictionaryForURL(helper as CFURL) as? [String: Any],
        let version = info["CFBundleVersion"] as? String, !version.isEmpty
      else {
        return nil
      }
      return version
    }

    private static func liveProcessSnapshot() async -> ProcessSnapshot {
      let label = InstallerProductIdentity.helperIdentifier
      return await Task.detached {
        switch SystemInstallerHelperProbe.anotherInstallerIsOpen() {
        case true?:
          return ProcessSnapshot(observation: .working, helperAliveWithoutChild: false)
        case nil:
          return ProcessSnapshot(observation: .unknown, helperAliveWithoutChild: false)
        case false?:
          break
        }
        let launchd = Self.runWithStatus("/bin/launchctl", ["print", "system/\(label)"])
        switch launchd.status {
        case 0:
          break
        case 113:
          return ProcessSnapshot(observation: .idle, helperAliveWithoutChild: false)
        default:
          return ProcessSnapshot(observation: .unknown, helperAliveWithoutChild: false)
        }
        let pidLines = launchd.output.split(separator: "\n").filter {
          $0.trimmingCharacters(in: .whitespaces).hasPrefix("pid = ")
        }
        guard let line = pidLines.first else {
          let state: InstallerHelperWorkObservation =
            launchd.output.contains("state = not running") ? .idle : .unknown
          return ProcessSnapshot(observation: state, helperAliveWithoutChild: false)
        }
        let pidText = line.split(separator: "=").last?.trimmingCharacters(in: .whitespaces)
        guard let pid = Int(pidText ?? ""), pid > 0 else {
          return ProcessSnapshot(observation: .unknown, helperAliveWithoutChild: false)
        }
        let table = Self.runWithStatus("/bin/ps", ["-axo", "ppid="])
        guard table.status == 0 else {
          return ProcessSnapshot(observation: .unknown, helperAliveWithoutChild: false)
        }
        let hasChild = table.output.split(separator: "\n").contains {
          Int($0.trimmingCharacters(in: .whitespaces)) == pid
        }
        return ProcessSnapshot(
          observation: hasChild ? .working : .idle,
          helperAliveWithoutChild: !hasChild
        )
      }.value
    }

    private static func runWithStatus(
      _ path: String, _ arguments: [String]
    ) -> (status: Int32, output: String) {
      do {
        let data = try BoundedProcessRunner.run(
          executable: path,
          arguments: arguments,
          timeout: 15
        )
        return (0, String(decoding: data, as: UTF8.self))
      } catch BoundedProcessError.nonZeroExit(let status, _) {
        return (status, "")
      } catch {
        return (-1, "")
      }
    }
  }

  /// Outcome of running the startup inspection gate before touching `diskutil`
  /// or invoking the bundled validation engine.
  public enum HostInspectionGateOutcome: Equatable, Sendable {
    /// Another installer window or privileged job (or a reparented `diskutil
    /// apfs resizeContainer`) is active. Zero `diskutil` calls were made.
    case activeWork(helperWorking: Bool, activeResize: ActiveAPFSResizeProcess?)
    /// Could not verify whether background work is running; retryable.
    case helperWorkUnknown
    /// Host inspection found `CapacityCeiling < PhysicalStore.Size` (trapped APFS
    /// space). The engine inspection runner was skipped to avoid crashing into a
    /// generic compatibility error.
    case trappedContainer(
      host: AppleSiliconHostInspection,
      topology: MacOSTrappedTopology,
      notchBytes: UInt64?,
      canRecoverViaRemoval: Bool
    )
    /// Normal host + engine inspection path completed.
    case inspected(
      host: AppleSiliconHostInspection,
      engine: ValidatedEngineTranscript?,
      engineTranscript: Data?,
      engineFailure: String?
    )
  }

  /// Coordinates pre-inspection work checks, host inspection, trapped-space
  /// short-circuiting, and bundled engine inspection with injectable seams so
  /// the entire decision flow is unit-testable without XPC or live `diskutil`.
  public struct HostInspectionGate: Sendable {
    public struct EngineInspectionOutput: Sendable {
      public let validated: ValidatedEngineTranscript
      public let transcript: Data

      public init(validated: ValidatedEngineTranscript, transcript: Data) {
        self.validated = validated
        self.transcript = transcript
      }
    }

    private let observeHelperWork: @Sendable () async -> InstallerHelperWorkObservation
    private let detectActiveResize: @Sendable () async -> ActiveAPFSResizeDetectionResult
    private let inspectHost: @Sendable () async throws -> AppleSiliconHostInspection
    private let inspectTrappedTopology:
      @Sendable (AppleSiliconHostInspection) async -> MacOSTrappedTopology
    private let inspectEngine:
      @Sendable (AppleSiliconHostInspection) async throws -> EngineInspectionOutput

    public init(
      observeHelperWork: @escaping @Sendable () async -> InstallerHelperWorkObservation,
      detectActiveResize: @escaping @Sendable () async -> ActiveAPFSResizeDetectionResult,
      inspectHost: @escaping @Sendable () async throws -> AppleSiliconHostInspection,
      inspectTrappedTopology:
        @escaping @Sendable (AppleSiliconHostInspection) async -> MacOSTrappedTopology,
      inspectEngine:
        @escaping @Sendable (AppleSiliconHostInspection) async throws -> EngineInspectionOutput
    ) {
      self.observeHelperWork = observeHelperWork
      self.detectActiveResize = detectActiveResize
      self.inspectHost = inspectHost
      self.inspectTrappedTopology = inspectTrappedTopology
      self.inspectEngine = inspectEngine
    }

    public func run(
      engineUnavailableMessage: String,
      engineIdentityMismatchMessage: String
    ) async throws -> HostInspectionGateOutcome {
      let workState = await observeHelperWork()
      let resizeState = await detectActiveResize()

      switch workState {
      case .working:
        return .activeWork(
          helperWorking: true,
          activeResize: resizeState.firstActiveProcess
        )
      case .unknown:
        if let active = resizeState.firstActiveProcess {
          return .activeWork(helperWorking: false, activeResize: active)
        }
        return .helperWorkUnknown
      case .idle:
        switch resizeState {
        case .active(let processes, _):
          return .activeWork(helperWorking: false, activeResize: processes.first)
        case .probeFailed:
          return .helperWorkUnknown
        case .none:
          break
        }
      }

      let host = try await inspectHost()
      if host.storage.trappedContainerBytes > 0 {
        let topology = await inspectTrappedTopology(host)
        let notchBytes = RemovalLayout.trappedSpaceNotchBytes(
          partitionSize: host.storage.physicalStoreSizeBytes,
          containerCeiling: host.storage.containerCeilingBytes
        )
        let canRecoverViaRemoval: Bool
        switch topology {
        case .directToRecovery(let trailingFreeBytes):
          canRecoverViaRemoval =
            trailingFreeBytes >= RemovalLayout.minimumFreeSpace || notchBytes != nil
        case .middlePartitionsPresent, .unexpectedLayout, .unreadable:
          canRecoverViaRemoval = false
        }
        return .trappedContainer(
          host: host,
          topology: topology,
          notchBytes: notchBytes,
          canRecoverViaRemoval: canRecoverViaRemoval
        )
      }

      var engine: ValidatedEngineTranscript?
      var transcript: Data?
      var engineFailure: String?
      do {
        let inspection = try await inspectEngine(host)
        guard inspection.validated.deviceIdentifier == host.identity.deviceIdentifier else {
          return .inspected(
            host: host,
            engine: nil,
            engineTranscript: nil,
            engineFailure: engineIdentityMismatchMessage
          )
        }
        engine = inspection.validated
        transcript = inspection.transcript
      } catch ValidationEngineArtifactError.unavailable {
        engineFailure = engineUnavailableMessage
      } catch {
        engineFailure =
          "The disk compatibility check failed. Installation is unavailable. Details: \(String(describing: error))"
      }

      return .inspected(
        host: host,
        engine: engine,
        engineTranscript: transcript,
        engineFailure: engineFailure
      )
    }
  }
#endif
