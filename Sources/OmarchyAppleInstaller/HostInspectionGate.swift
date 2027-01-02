#if os(macOS)
  import CryptoKit
  import Foundation
  import Security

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
      /// True only when `launchctl print` confirmed the helper job is loaded
      /// and currently stopped (`state = not running`, zero PID).
      let helperLoadedButStopped: Bool
      /// The live helper's PID when `launchctl print` reported one.
      let helperPID: pid_t?

      init(
        observation: InstallerHelperWorkObservation,
        helperAliveWithoutChild: Bool,
        helperLoadedButStopped: Bool = false,
        helperPID: pid_t? = nil
      ) {
        self.observation = observation
        self.helperAliveWithoutChild = helperAliveWithoutChild
        self.helperLoadedButStopped = helperLoadedButStopped
        self.helperPID = helperPID
      }
    }

    public struct DetailedObservation: Sendable, Equatable {
      public let work: InstallerHelperWorkObservation
      public let helperLoadedButStopped: Bool
      /// True when `work == .unknown` because a live childless helper is
      /// running under a `/Library/LaunchDaemons` plist whose client
      /// code-signing requirement rejects this app bundle.
      public let incompatibleClientRequirement: Bool

      public init(
        work: InstallerHelperWorkObservation,
        helperLoadedButStopped: Bool,
        incompatibleClientRequirement: Bool = false
      ) {
        self.work = work
        self.helperLoadedButStopped = helperLoadedButStopped
        self.incompatibleClientRequirement = incompatibleClientRequirement
      }
    }

    private let processObserver: @Sendable () async -> ProcessSnapshot
    private let finalizationQuery: @Sendable () async -> RemovalFinalization?
    private let clientRequirementMatchesApp: @Sendable () -> Bool
    private let helperRefusedConnection: @Sendable () async -> Bool
    private let activeJobMarkerObserver: @Sendable (pid_t?) -> InstallerHelperWorkObservation

    public init(
      submitter: @escaping @Sendable () throws -> AuthenticatedEngineXPCSubmitter
    ) {
      self.processObserver = Self.liveProcessSnapshot
      self.finalizationQuery = {
        guard let client = try? submitter() else { return nil }
        return await client.removalFinalization(ticket: UUID())
      }
      self.clientRequirementMatchesApp = {
        Self.installedClientRequirementMatch() ?? true
      }
      self.helperRefusedConnection = {
        guard let client = try? submitter() else { return false }
        return await client.pingResult() == .refused
      }
      self.activeJobMarkerObserver = { pid in
        HelperActiveJobMarker.observeWork(
          in: URL(
            fileURLWithPath: InstallerProductIdentity.helperWorkingDirectory,
            isDirectory: true
          ),
          helperPID: pid
        )
      }
    }

    init(
      processObserver: @escaping @Sendable () async -> ProcessSnapshot,
      finalizationQuery: @escaping @Sendable () async -> RemovalFinalization?,
      clientRequirementMatchesApp: @escaping @Sendable () -> Bool = { true },
      helperRefusedConnection: @escaping @Sendable () async -> Bool = { false },
      activeJobMarkerObserver: @escaping @Sendable (pid_t?) -> InstallerHelperWorkObservation = {
        _ in .idle
      }
    ) {
      self.processObserver = processObserver
      self.finalizationQuery = finalizationQuery
      self.clientRequirementMatchesApp = clientRequirementMatchesApp
      self.helperRefusedConnection = helperRefusedConnection
      self.activeJobMarkerObserver = activeJobMarkerObserver
    }

    public func observeWork() async -> InstallerHelperWorkObservation {
      await observeDetailed().work
    }

    public func observeDetailed() async -> DetailedObservation {
      let snapshot = await processObserver()
      guard snapshot.helperAliveWithoutChild else {
        return DetailedObservation(
          work: snapshot.observation,
          helperLoadedButStopped: snapshot.helperLoadedButStopped
        )
      }
      // Check the root-owned durable active-job marker before classifying a
      // client-requirement mismatch or querying XPC: an active or unreadable
      // marker fails closed immediately without trusting XPC or claiming a
      // signing mismatch.
      switch activeJobMarkerObserver(snapshot.helperPID) {
      case .working:
        return DetailedObservation(work: .working, helperLoadedButStopped: false)
      case .unknown:
        return DetailedObservation(work: .unknown, helperLoadedButStopped: false)
      case .idle:
        break
      }
      // Strictly fail closed unless the running helper confirms via XPC that no
      // in-process job (credential validation, package import, install, or
      // removal) is active. Because the helper is already alive here, query it
      // over XPC before trusting the plist on disk: PackageKit can write a
      // replacement plist before postinstall unloads the running job.
      if let reply = await finalizationQuery() {
        return DetailedObservation(
          work: reply == .busy ? .working : .idle,
          helperLoadedButStopped: false
        )
      }
      // Only classify a live helper as incompatible when XPC got no reply, the
      // installed LaunchDaemon plist rejects this app, and the helper actively
      // refused the connection (not a timeout while possibly busy).
      if !clientRequirementMatchesApp(), await helperRefusedConnection() {
        return DetailedObservation(
          work: .unknown,
          helperLoadedButStopped: false,
          incompatibleClientRequirement: true
        )
      }
      return DetailedObservation(work: .unknown, helperLoadedButStopped: false)
    }

    /// Checks locally (zero XPC, never waking a stopped launchd helper) whether
    /// the installed LaunchDaemon plist's `OMARCHY_CLIENT_CODE_SIGNING_REQUIREMENT`
    /// accepts `bundleURL`.
    ///
    /// Returns `nil` when no LaunchDaemon plist exists on disk, cannot be read
    /// or parsed, or code-signing evaluation fails for a reason other than a
    /// requirement mismatch (avoiding false mismatch claims); `true` when the
    /// plist carries a non-empty client requirement satisfied by the app; and
    /// `false` when the parsed plist lacks a client requirement, carries an
    /// uncompilable requirement, or rejects the app (`errSecCSReqFailed`).
    public static func installedClientRequirementMatch(
      bundleURL: URL = Bundle.main.bundleURL,
      launchDaemonPath: String = InstallerProductIdentity.systemLaunchDaemonPath,
      fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
      satisfiesClientRequirement: ((URL, String) -> Bool?)? = nil
    ) -> Bool? {
      guard fileExists(launchDaemonPath) else {
        return nil
      }
      let plistData: Data
      do {
        plistData = try Data(contentsOf: URL(fileURLWithPath: launchDaemonPath))
      } catch {
        return nil
      }
      guard
        let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil)
          as? [String: Any]
      else {
        return nil
      }
      guard
        let env = plist["EnvironmentVariables"] as? [String: String],
        let requirement = env[InstallerProductIdentity.clientRequirementEnvironmentVariable],
        !requirement.isEmpty
      else {
        return false
      }
      if let check = satisfiesClientRequirement {
        return check(bundleURL, requirement)
      }
      if bundleURL.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL {
        return Self.runningCodeSatisfiesRequirement(requirement)
      }
      return Self.codeSatisfiesRequirement(bundleURL: bundleURL, requirementText: requirement)
    }

    /// Checks locally (zero XPC, never waking a stopped launchd helper) whether
    /// the installed helper binary and its LaunchDaemon client requirement match
    /// the helper bundled inside `bundleURL` and the app bundle itself.
    public static func installedHelperMatchesCurrentApp(
      bundleURL: URL = Bundle.main.bundleURL,
      label: String = InstallerProductIdentity.helperIdentifier,
      launchDaemonPath: String = InstallerProductIdentity.systemLaunchDaemonPath,
      satisfiesClientRequirement: ((URL, String) -> Bool)? = nil
    ) -> Bool {
      let bundled =
        bundleURL
        .appendingPathComponent("Contents/Library/LaunchServices", isDirectory: true)
        .appendingPathComponent(label, isDirectory: false)
      guard let bundledData = try? Data(contentsOf: bundled), !bundledData.isEmpty else {
        return false
      }
      guard let plistData = try? Data(contentsOf: URL(fileURLWithPath: launchDaemonPath)),
        let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil)
          as? [String: Any]
      else {
        return false
      }
      let installedPath =
        (plist["Program"] as? String)
        ?? (plist["ProgramArguments"] as? [String])?.first
        ?? "/Library/PrivilegedHelperTools/\(label)"
      guard let installedData = try? Data(contentsOf: URL(fileURLWithPath: installedPath)),
        !installedData.isEmpty
      else {
        return false
      }
      guard SHA256.hash(data: installedData) == SHA256.hash(data: bundledData) else {
        return false
      }
      // The helper exits before opening its XPC listener without a nonempty
      // client signing requirement (main.swift), so a missing or empty value
      // is never a valid match.
      guard let env = plist["EnvironmentVariables"] as? [String: String],
        let requirement = env[InstallerProductIdentity.clientRequirementEnvironmentVariable],
        !requirement.isEmpty
      else {
        return false
      }
      let check =
        satisfiesClientRequirement ?? {
          Self.codeSatisfiesRequirement(bundleURL: $0, requirementText: $1) ?? false
        }
      return check(bundleURL, requirement)
    }

    /// Returns true when the optional startup Recovery-account lookup must not
    /// wake or query the helper (either work is active/unverifiable, or a
    /// stopped helper does not match the current app — including `canInstall == false`
    /// package-managed builds whose older helper may predate `removalFinalization`).
    public static func shouldSkipOptionalRecoveryLookup(
      observation: DetailedObservation,
      installedMatchesCurrentApp: () -> Bool = { installedHelperMatchesCurrentApp() }
    ) -> Bool {
      guard observation.work == .idle else {
        return true
      }
      if observation.helperLoadedButStopped && !installedMatchesCurrentApp() {
        return true
      }
      return false
    }

    /// Passive status override before calling XPC `probeDisplay()` from startup
    /// (`inspectRecoveryAccount`) or credential-sheet checks (`checkWhetherHelperIsSwitchedOff`),
    /// avoiding waking a stopped helper from a previous build or signing identity.
    public static func passiveHelperStatus(
      observation: DetailedObservation,
      canInstall: Bool,
      installedMatchesCurrentApp: () -> Bool = { installedHelperMatchesCurrentApp() }
    ) -> InstallerHelperStatus? {
      switch observation.work {
      case .working, .unknown:
        return .busy
      case .idle:
        if observation.helperLoadedButStopped, canInstall, !installedMatchesCurrentApp() {
          return .outdated
        }
        return nil
      }
    }

    /// Builds a strict XPC peer code-signing requirement by pinning
    /// `baseRequirement` to the exact `cdhash` of the helper binary bundled
    /// inside `bundleURL`. Passing this requirement to
    /// `AuthenticatedEngineXPCSubmitter` causes macOS XPC to verify the live
    /// peer process in kernel memory on every connection (closing the in-place
    /// app-upgrade window where an older same-version daemon is still running).
    /// Returns `nil` (fail closed) if the bundled helper is missing, unsigned,
    /// invalid, or the combined requirement fails to parse.
    public static func bundledHelperPinnedCodeSigningRequirement(
      baseRequirement: String,
      bundleURL: URL = Bundle.main.bundleURL,
      label: String = InstallerProductIdentity.helperIdentifier,
      codeHashResolver: ((URL) -> String?)? = nil
    ) -> String? {
      let trimmedBase = baseRequirement.trimmingCharacters(in: .whitespacesAndNewlines)
      guard EngineCodeSigningRequirement.isValid(trimmedBase) else { return nil }
      let bundled =
        bundleURL
        .appendingPathComponent("Contents/Library/LaunchServices", isDirectory: true)
        .appendingPathComponent(label, isDirectory: false)
      let resolveHash = codeHashResolver ?? Self.staticCodeHash(at:)
      guard let hash = resolveHash(bundled),
        hash.count == 40 || hash.count == 64,
        hash.allSatisfy(\.isHexDigit)
      else {
        return nil
      }
      let pinned = "(\(trimmedBase)) and cdhash H\"\(hash)\""
      guard EngineCodeSigningRequirement.isValid(pinned) else {
        return nil
      }
      return pinned
    }

    private static func staticCodeHash(at url: URL) -> String? {
      var code: SecStaticCode?
      guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
        let code,
        SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), nil)
          == errSecSuccess
      else {
        return nil
      }
      var information: CFDictionary?
      guard
        SecCodeCopySigningInformation(
          code, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
          == errSecSuccess,
        let information = information as? [String: Any],
        let digest = information[kSecCodeInfoUnique as String] as? Data,
        !digest.isEmpty
      else {
        return nil
      }
      return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func requirementMatch(for status: OSStatus) -> Bool? {
      switch status {
      case errSecSuccess:
        return true
      case errSecCSReqFailed:
        return false
      default:
        return nil
      }
    }

    private static func runningCodeSatisfiesRequirement(_ requirementText: String) -> Bool? {
      var requirement: SecRequirement?
      guard
        SecRequirementCreateWithString(requirementText as CFString, [], &requirement)
          == errSecSuccess,
        let requirement
      else {
        return false
      }
      var code: SecCode?
      guard SecCodeCopySelf([], &code) == errSecSuccess, let code else {
        return nil
      }
      return requirementMatch(for: SecCodeCheckValidity(code, [], requirement))
    }

    private static func codeSatisfiesRequirement(bundleURL: URL, requirementText: String) -> Bool? {
      var requirement: SecRequirement?
      guard
        SecRequirementCreateWithString(requirementText as CFString, [], &requirement)
          == errSecSuccess,
        let requirement
      else {
        return false
      }
      var code: SecStaticCode?
      guard SecStaticCodeCreateWithPath(bundleURL as CFURL, [], &code) == errSecSuccess,
        let code
      else {
        return nil
      }
      return requirementMatch(for: SecStaticCodeCheckValidity(code, [], requirement))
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
          let stopped = launchd.output.contains("state = not running")
          return ProcessSnapshot(
            observation: stopped ? .idle : .unknown,
            helperAliveWithoutChild: false,
            helperLoadedButStopped: stopped
          )
        }
        let pidText = line.split(separator: "=").last?.trimmingCharacters(in: .whitespaces)
        guard let pid = Int32(pidText ?? ""), pid > 0 else {
          return ProcessSnapshot(observation: .unknown, helperAliveWithoutChild: false)
        }
        let table = Self.runWithStatus("/bin/ps", ["-axo", "ppid="])
        guard table.status == 0 else {
          return ProcessSnapshot(observation: .unknown, helperAliveWithoutChild: false)
        }
        let hasChild = table.output.split(separator: "\n").contains {
          Int32($0.trimmingCharacters(in: .whitespaces)) == pid
        }
        return ProcessSnapshot(
          observation: hasChild ? .working : .idle,
          helperAliveWithoutChild: !hasChild,
          helperPID: pid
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

  /// Why startup could not verify whether background disk work is running.
  public enum HostWorkUnknownReason: Equatable, Sendable {
    /// Helper state could not be verified (while the resize process probe was clear).
    case helperUnverifiable
    /// The registered `/Library/LaunchDaemons` helper plist has a client
    /// code-signing requirement that rejects this app bundle (for example a
    /// leftover developer `.pkg` or ad-hoc `cdhash`-pinned daemon), so XPC
    /// verification cannot succeed and restarting alone will not clear it.
    case incompatibleHelperService
    /// The `diskutil apfs resizeContainer` process probe failed or saw an
    /// unreadable `(diskutil)` process. Never displays post-update restart advice.
    case resizeProbeFailed
  }

  /// Outcome of gating `Remove Omarchy` before probing XPC or calling
  /// `InstallerHelperProvisioner.ensureCurrent`.
  public enum RemovalSheetPrecheckOutcome: Equatable, Sendable {
    /// Helper is verifiably idle and safe to probe via XPC (or install if missing/disabled).
    case proceedToProbe
    /// Helper is loaded and confirmed stopped (`state = not running`, zero PID)
    /// with a different or unversioned binary on disk: ask credentials without
    /// waking the old helper via XPC ping.
    case stoppedOutdatedHelperNeedsCredentials
    /// Active helper work or an active APFS resize process is running.
    case busy
    /// A live helper could not confirm inactivity via XPC (never unload it).
    case helperWorkUnknown
    /// A live helper is running under a LaunchDaemon plist whose client
    /// code-signing requirement rejects this app bundle.
    case incompatibleHelperService
    /// Active APFS resize status could not be verified.
    case resizeStatusUnknown
  }

  public enum RemovalSheetStartGate {
    public static func evaluate(
      helperObservation: StartupHelperWorkProbe.DetailedObservation,
      resizeState: ActiveAPFSResizeDetectionResult,
      canInstall: Bool,
      installedMatchesCurrentApp: () -> Bool = {
        StartupHelperWorkProbe.installedHelperMatchesCurrentApp()
      }
    ) -> RemovalSheetPrecheckOutcome {
      if case .active = resizeState {
        return .busy
      }
      if helperObservation.work == .working {
        return .busy
      }
      if resizeState == .probeFailed {
        return .resizeStatusUnknown
      }
      if helperObservation.work == .unknown {
        return helperObservation.incompatibleClientRequirement
          ? .incompatibleHelperService : .helperWorkUnknown
      }
      // Helper is verifiably idle and resizeState == .none.
      // For self-installing builds (`canInstall == true`), when the helper is
      // loaded and stopped (zero PID) and its installed binary or pinned client
      // requirement does not match this app, avoid waking it via XPC ping
      // before credentialed replacement. Package-managed builds (`canInstall == false`)
      // proceed to probe so an existing registered helper can still scan.
      if canInstall, helperObservation.helperLoadedButStopped, !installedMatchesCurrentApp() {
        return .stoppedOutdatedHelperNeedsCredentials
      }
      return .proceedToProbe
    }

    /// Verifies that a self-installing build (`canInstall == true`) never sends
    /// `removal()` to a helper whose installed binary/requirement still does not
    /// match the bundled helper (for example two same-team builds that share a
    /// `CFBundleVersion` where `ensureCurrent` returned `.alreadyCurrent`).
    public static func canSendRemovalRPC(
      canInstall: Bool,
      installedMatchesCurrentApp: () -> Bool = {
        StartupHelperWorkProbe.installedHelperMatchesCurrentApp()
      }
    ) -> Bool {
      !canInstall || installedMatchesCurrentApp()
    }
  }

  /// Outcome of running the startup inspection gate before touching `diskutil`
  /// or invoking the bundled validation engine.
  public enum HostInspectionGateOutcome: Equatable, Sendable {
    /// Another installer window or privileged job (or a reparented `diskutil
    /// apfs resizeContainer`) is active. Zero `diskutil` calls were made.
    case activeWork(helperWorking: Bool, activeResize: ActiveAPFSResizeProcess?)
    /// Could not verify whether background work is running; retryable.
    case helperWorkUnknown(reason: HostWorkUnknownReason)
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
      public let recognition: StorageInstallRecognition?

      public init(
        validated: ValidatedEngineTranscript,
        transcript: Data,
        recognition: StorageInstallRecognition? = nil
      ) {
        self.validated = validated
        self.transcript = transcript
        self.recognition = recognition
      }
    }

    private let observeHelperWorkDetailed:
      @Sendable () async -> StartupHelperWorkProbe.DetailedObservation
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
      self.observeHelperWorkDetailed = {
        StartupHelperWorkProbe.DetailedObservation(
          work: await observeHelperWork(),
          helperLoadedButStopped: false
        )
      }
      self.detectActiveResize = detectActiveResize
      self.inspectHost = inspectHost
      self.inspectTrappedTopology = inspectTrappedTopology
      self.inspectEngine = inspectEngine
    }

    public init(
      observeHelperWorkDetailed:
        @escaping @Sendable () async -> StartupHelperWorkProbe.DetailedObservation,
      detectActiveResize: @escaping @Sendable () async -> ActiveAPFSResizeDetectionResult,
      inspectHost: @escaping @Sendable () async throws -> AppleSiliconHostInspection,
      inspectTrappedTopology:
        @escaping @Sendable (AppleSiliconHostInspection) async -> MacOSTrappedTopology,
      inspectEngine:
        @escaping @Sendable (AppleSiliconHostInspection) async throws -> EngineInspectionOutput
    ) {
      self.observeHelperWorkDetailed = observeHelperWorkDetailed
      self.detectActiveResize = detectActiveResize
      self.inspectHost = inspectHost
      self.inspectTrappedTopology = inspectTrappedTopology
      self.inspectEngine = inspectEngine
    }

    /// Constructs a `HostInspectionGate` backed by a single native
    /// `StorageTopology` probe and `NativeInstallPlanner`, eliminating the
    /// bundled-engine tarball unpack and duplicate `diskutil` probes on Welcome.
    public static func native(
      observeHelperWork: @escaping @Sendable () async -> InstallerHelperWorkObservation,
      detectActiveResize: @escaping @Sendable () async -> ActiveAPFSResizeDetectionResult,
      probeTopology: @escaping @Sendable () async throws -> StorageTopology = {
        try await Task.detached(priority: .userInitiated) {
          try StorageTopologyProbe().probe()
        }.value
      },
      inspectHost:
        @escaping @Sendable (StorageTopology) async throws -> AppleSiliconHostInspection =
        { topology in
          try await Task.detached(priority: .userInitiated) {
            try AppleSiliconHostInspector().inspect(using: topology)
          }.value
        },
      readFirmware: @escaping @Sendable () async throws -> HostFirmwareProfile = {
        try await Task.detached(priority: .userInitiated) {
          try IOKitHostFirmwareReader().read()
        }.value
      },
      planner: NativeInstallPlanner = NativeInstallPlanner(),
      metadata: InstallerPayloadMetadata = .bundledDefault,
      onTopologyCaptured: (@Sendable (StorageTopology) -> Void)? = nil,
      onRecognitionCaptured: (@Sendable (StorageInstallRecognition) -> Void)? = nil,
      fallbackInspectEngine:
        (@Sendable (AppleSiliconHostInspection) async throws -> EngineInspectionOutput)? = nil
    ) -> HostInspectionGate {
      native(
        observeHelperWorkDetailed: {
          StartupHelperWorkProbe.DetailedObservation(
            work: await observeHelperWork(),
            helperLoadedButStopped: false
          )
        },
        detectActiveResize: detectActiveResize,
        probeTopology: probeTopology,
        inspectHost: inspectHost,
        readFirmware: readFirmware,
        planner: planner,
        metadata: metadata,
        onTopologyCaptured: onTopologyCaptured,
        onRecognitionCaptured: onRecognitionCaptured,
        fallbackInspectEngine: fallbackInspectEngine
      )
    }

    /// Constructs a `HostInspectionGate` backed by a single native
    /// `StorageTopology` probe and `NativeInstallPlanner`, preserving detailed
    /// helper work-probe diagnostics (such as client-requirement mismatches).
    public static func native(
      observeHelperWorkDetailed:
        @escaping @Sendable () async -> StartupHelperWorkProbe.DetailedObservation,
      detectActiveResize: @escaping @Sendable () async -> ActiveAPFSResizeDetectionResult,
      probeTopology: @escaping @Sendable () async throws -> StorageTopology = {
        try await Task.detached(priority: .userInitiated) {
          try StorageTopologyProbe().probe()
        }.value
      },
      inspectHost:
        @escaping @Sendable (StorageTopology) async throws -> AppleSiliconHostInspection =
        { topology in
          try await Task.detached(priority: .userInitiated) {
            try AppleSiliconHostInspector().inspect(using: topology)
          }.value
        },
      readFirmware: @escaping @Sendable () async throws -> HostFirmwareProfile = {
        try await Task.detached(priority: .userInitiated) {
          try IOKitHostFirmwareReader().read()
        }.value
      },
      planner: NativeInstallPlanner = NativeInstallPlanner(),
      metadata: InstallerPayloadMetadata = .bundledDefault,
      onTopologyCaptured: (@Sendable (StorageTopology) -> Void)? = nil,
      onRecognitionCaptured: (@Sendable (StorageInstallRecognition) -> Void)? = nil,
      fallbackInspectEngine:
        (@Sendable (AppleSiliconHostInspection) async throws -> EngineInspectionOutput)? = nil
    ) -> HostInspectionGate {
      final class CapturedTopologyBox: @unchecked Sendable {
        private let lock = NSLock()
        private var topology: StorageTopology?

        func store(_ value: StorageTopology) {
          lock.withLock { topology = value }
        }

        func load() -> StorageTopology? {
          lock.withLock { topology }
        }
      }

      let box = CapturedTopologyBox()
      return HostInspectionGate(
        observeHelperWorkDetailed: observeHelperWorkDetailed,
        detectActiveResize: detectActiveResize,
        inspectHost: {
          let topology = try await probeTopology()
          box.store(topology)
          onTopologyCaptured?(topology)
          return try await inspectHost(topology)
        },
        inspectTrappedTopology: { host in
          if let topology = box.load() {
            return topology.trappedTopology
          }
          return await Task.detached(priority: .userInitiated) {
            AppleSiliconHostInspector().trappedTopology(
              physicalStoreIdentifier: host.storage.physicalStoreIdentifier
            )
          }.value
        },
        inspectEngine: { host in
          let firmware = try await readFirmware()
          let topology = box.load()
          do {
            let result = try planner.inspect(
              topology: topology,
              firmware: firmware,
              metadata: metadata
            )
            if let recognition = result.recognition {
              onRecognitionCaptured?(recognition)
            }
            return EngineInspectionOutput(
              validated: result.validated,
              transcript: result.transcript,
              recognition: result.recognition
            )
          } catch NativePlanningError.unverifiedUnmountedOSContainer(let partitionIdentifier) {
            let recognition = topology?.recognizeForInstall(osLabel: metadata.defaultOSName)
            if let recognition {
              onRecognitionCaptured?(recognition)
            }
            if let fallbackInspectEngine {
              let fallback = try await fallbackInspectEngine(host)
              let postFallbackTopology = try await probeTopology()
              try NativeInstallPlanner.validatePostFallbackTopology(
                postFallbackTopology,
                inventory: fallback.validated.inventory
              )
              box.store(postFallbackTopology)
              onTopologyCaptured?(postFallbackTopology)
              let postRecognition = postFallbackTopology.recognizeForInstall(
                osLabel: metadata.defaultOSName
              )
              onRecognitionCaptured?(postRecognition)
              return EngineInspectionOutput(
                validated: fallback.validated,
                transcript: fallback.transcript,
                recognition: fallback.recognition ?? postRecognition
              )
            }
            throw NativePlanningError.unverifiedUnmountedOSContainer(
              partitionIdentifier: partitionIdentifier
            )
          }
        }
      )
    }

    public static func trappedNotchBlockedByLowFreeSpace(
      partitionSize: UInt64,
      containerCeiling: UInt64,
      containerFreeBytes: UInt64
    ) -> Bool {
      RemovalLayout.isTrappedNotchBlockedByLowFreeSpace(
        partitionSize: partitionSize,
        containerCeiling: containerCeiling,
        containerFreeBytes: containerFreeBytes
      )
    }

    public func run(
      engineUnavailableMessage: String,
      engineIdentityMismatchMessage: String
    ) async throws -> HostInspectionGateOutcome {
      let helperObservation = await observeHelperWorkDetailed()
      let resizeState = await detectActiveResize()

      switch helperObservation.work {
      case .working:
        return .activeWork(
          helperWorking: true,
          activeResize: resizeState.firstActiveProcess
        )
      case .unknown:
        if let active = resizeState.firstActiveProcess {
          return .activeWork(helperWorking: false, activeResize: active)
        }
        let reason: HostWorkUnknownReason
        if resizeState == .probeFailed {
          reason = .resizeProbeFailed
        } else if helperObservation.incompatibleClientRequirement {
          reason = .incompatibleHelperService
        } else {
          reason = .helperUnverifiable
        }
        return .helperWorkUnknown(reason: reason)
      case .idle:
        switch resizeState {
        case .active(let processes, _):
          return .activeWork(helperWorking: false, activeResize: processes.first)
        case .probeFailed:
          return .helperWorkUnknown(reason: .resizeProbeFailed)
        case .none:
          break
        }
      }

      let host = try await inspectHost()
      if host.storage.trappedContainerBytes > 0 {
        let topology = await inspectTrappedTopology(host)
        let notchBytes = RemovalLayout.trappedSpaceNotchBytes(
          partitionSize: host.storage.physicalStoreSizeBytes,
          containerCeiling: host.storage.containerCeilingBytes,
          containerFreeBytes: host.storage.containerFreeBytes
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
