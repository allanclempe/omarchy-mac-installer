#if os(macOS)
  import Foundation
  import OSLog

  /// Where the privileged helper stands, as the app sees it.
  public enum InstallerHelperStatus: Equatable, Sendable {
    /// No helper is registered with launchd.
    case missing
    /// The helper answers and is the build this app carries.
    case current
    /// The helper answers but reports a different build, or none at all, as
    /// helpers installed by the installer package do; or it is loaded but
    /// refuses this app, as a helper from another build does.
    case outdated
    /// The helper is registered but launchd has not loaded it, because the
    /// person switched it off in Login Items.
    case disabled
    /// The helper is loaded but did not answer in time, as when it is busy
    /// verifying a large payload for another job. It is never replaced for
    /// that alone, which would end the job.
    case busy
  }

  /// What `InstallerHelperProvisioner.ensureCurrent` did.
  extension InstallerHelperProvisioningOutcome {
    var installed: Bool {
      self == .installedSilently || self == .installedWithDialog
    }
  }

  public enum InstallerHelperProvisioningOutcome: Equatable, Sendable {
    /// The helper was already current; nothing was installed.
    case alreadyCurrent
    /// Installed with the typed credentials and no system dialog.
    case installedSilently
    /// macOS refused the typed credentials, so its own administrator dialog
    /// was shown and the person approved it there.
    case installedWithDialog
    /// The typed name or password was not accepted locally. Nothing was
    /// attempted.
    case credentialsRejected
    /// The password is right but the account is not an administrator, and the
    /// helper needs installing, which only administrators may do.
    case notAdministrator
    /// The person cancelled macOS's administrator dialog, or macOS refused it.
    case cancelled
    /// The helper is switched off and was left that way.
    case disabled
    /// The helper is busy with another job; nothing was changed.
    case busy
    /// This build cannot install the helper itself.
    case unavailable
    /// A registered helper plist whose client code-signing requirement rejects
    /// this app remained in place after `SMJobBless` (for example a higher-build
    /// developer `.pkg` helper that `SMJobBless` cannot downgrade).
    case incompatibleInstalledHelper
    /// Installation reported success but the helper does not answer, or the
    /// installation failed outright. The message is for diagnostics only.
    case failed(String)
  }

  /// Observes the installed helper. The shipping probe checks launchd's job
  /// file and asks the helper over XPC; tests supply a fake.
  public protocol InstallerHelperProbing: Sendable {
    /// Cheap and synchronous, safe on the main actor: whether launchd has the
    /// helper's job file.
    var isRegistered: Bool { get }
    /// Whether the registered LaunchDaemon plist's client code-signing
    /// requirement accepts this app bundle.
    ///
    /// Checked locally without XPC so a stopped incompatible daemon is never
    /// woken just to reject this app. Returns `true` when no plist is
    /// registered.
    var installedClientRequirementMatchesApp: Bool { get }
    /// How the helper answered a ping: yes, refused quickly, or not in time.
    func ping() async -> AuthenticatedEngineXPCSubmitter.PingResult
    /// True if the installed helper agrees to be replaced by this token (no
    /// job runs, no other app holds it, and it starts none meanwhile), false
    /// if it is working or held, nil if it can't be asked.
    func prepareForReplacement(token: String) async -> Bool?
    /// Lets a helper this token held take work again.
    func cancelReplacement(token: String) async
    /// For a helper that can't be asked: whether it is verifiably idle (no
    /// engine runs under it and no other copy of the installer, the only
    /// thing that sends it work, is open), at work, or unknown.
    func observeWork() async -> InstallerHelperWorkObservation
    /// Whether launchd has the helper's job loaded. Switching the helper off in
    /// Login Items unloads the job but leaves its file, while a helper from
    /// another build stays loaded and refuses this app.
    func isLoaded() async -> Bool
    /// The build the running helper reports, or nil when it reports none.
    func reportedVersion() async -> String?
  }

  public enum InstallerHelperWorkObservation: Equatable, Sendable {
    case idle
    case working
    /// The process list or the helper's job couldn't be read. Treated like
    /// working: a helper is never replaced on a guess.
    case unknown
  }

  public enum InstallerHelperBlessResult: Equatable, Sendable {
    case blessed
    /// macOS refused the authorization; nothing was installed.
    case refused
    /// The person cancelled macOS's administrator dialog.
    case cancelled
    /// This build cannot install the helper.
    case unavailable
    /// Authorized, but the last check before installing found the installed
    /// helper at work; nothing was installed.
    case declined
    case failed(String)
  }

  /// Installs the helper bundled in the app, replacing any installed copy.
  /// `confirm` runs after authorization succeeds and immediately before the
  /// installed copy is replaced, however long a dialog took; when it says no,
  /// nothing is installed and the result is `.declined`.
  public protocol InstallerHelperBlessing: Sendable {
    /// Uses the typed credentials and never shows a system dialog.
    func blessSilently(
      with authorization: MachineOwnerAuthorization,
      confirm: @escaping @Sendable () async -> Bool
    ) async -> InstallerHelperBlessResult
    /// Lets macOS show its own administrator dialog.
    func blessWithDialog(
      confirm: @escaping @Sendable () async -> Bool
    ) async -> InstallerHelperBlessResult
  }

  /// Follow-up work once the app has installed its own helper, such as
  /// removing the app the installer package left in /Applications. It runs
  /// in the background and can never hold up or fail the setup.
  public protocol InstallerHelperHousekeeping: Sendable {
    func afterInstall() async
  }

  public struct NoInstallerHelperHousekeeping: InstallerHelperHousekeeping {
    public init() {}
    public func afterInstall() async {}
  }

  /// The blesser for builds that still rely on the installer package to put
  /// the helper in place.
  public struct UnavailableInstallerHelperBlesser: InstallerHelperBlessing {
    public init() {}

    public func blessSilently(
      with authorization: MachineOwnerAuthorization,
      confirm: @escaping @Sendable () async -> Bool
    ) async -> InstallerHelperBlessResult {
      .unavailable
    }

    public func blessWithDialog(
      confirm: @escaping @Sendable () async -> Bool
    ) async -> InstallerHelperBlessResult {
      .unavailable
    }
  }

  /// Decides whether the privileged helper needs installing and installs it
  /// with the credentials the person typed for the action at hand. It keeps
  /// no credential: each call uses the one it is given and forgets it.
  public struct InstallerHelperProvisioner: Sendable {
    private let probe: any InstallerHelperProbing
    private let blesser: any InstallerHelperBlessing
    private let credentialValidator: any MachineOwnerCredentialValidating
    private let administrators: any HelperAdministratorChecking
    private let bundledHelperVersion: String?
    private let housekeeping: any InstallerHelperHousekeeping

    /// - Parameter bundledHelperVersion: the build of the helper this app
    ///   carries. When nil the app cannot tell builds apart, and any helper
    ///   that answers counts as current.
    /// - Parameter housekeeping: started, not awaited, after each install.
    public init(
      probe: any InstallerHelperProbing,
      blesser: any InstallerHelperBlessing,
      credentialValidator: any MachineOwnerCredentialValidating,
      administrators: any HelperAdministratorChecking,
      bundledHelperVersion: String?,
      housekeeping: any InstallerHelperHousekeeping = NoInstallerHelperHousekeeping()
    ) {
      self.probe = probe
      self.blesser = blesser
      self.credentialValidator = credentialValidator
      self.administrators = administrators
      self.bundledHelperVersion = bundledHelperVersion
      self.housekeeping = housekeeping
    }

    /// The build of the helper an app bundle carries: the `CFBundleVersion`
    /// of the Info.plist linked into the helper binary. Nil when the bundle
    /// has no helper there or the helper carries no version.
    public static func bundledHelperVersion(
      in bundle: Bundle = .main,
      label: String = InstallerProductIdentity.helperIdentifier
    ) -> String? {
      let helper = bundle.bundleURL
        .appendingPathComponent("Contents/Library/LaunchServices", isDirectory: true)
        .appendingPathComponent(label, isDirectory: false)
      guard FileManager.default.isExecutableFile(atPath: helper.path),
        let info = CFBundleCopyInfoDictionaryForURL(helper as CFURL) as? [String: Any],
        let version = info["CFBundleVersion"] as? String, !version.isEmpty
      else {
        return nil
      }
      return version
    }

    /// The synchronous status the screens show: missing, or current as far as
    /// the job file tells. `probeStatus()` refines current into outdated or
    /// disabled.
    public var registrationStatus: InstallerHelperStatus {
      probe.isRegistered ? .current : .missing
    }

    /// Asks the helper, so it may take a few seconds when the helper is slow
    /// or switched off.
    public func probeStatus() async -> InstallerHelperStatus {
      guard probe.isRegistered else {
        return .missing
      }
      // A registered plist whose client code-signing requirement rejects this
      // app can never answer an XPC ping: avoid waking a stopped incompatible
      // daemon over Mach IPC.
      guard probe.installedClientRequirementMatchesApp else {
        return await probe.isLoaded() ? .outdated : .disabled
      }
      switch await probe.ping() {
      case .answered:
        break
      case .refused:
        // Loaded but refusing means another build that only accepts its own
        // app; it is replaced like any outdated helper, not reported as
        // switched off.
        return await probe.isLoaded() ? .outdated : .disabled
      case .noAnswer:
        // Slow is not broken: a loaded helper may be busy with another job.
        return await probe.isLoaded() ? .busy : .disabled
      }
      guard let bundledHelperVersion else {
        return .current
      }
      return await probe.reportedVersion() == bundledHelperVersion ? .current : .outdated
    }

    /// Makes the helper current for the action the person just authorized.
    /// The password is checked locally first, so a typo never leads to a
    /// system dialog; an administrator is required only if the helper has to
    /// be installed; macOS's dialog appears only when the credentials
    /// were right and macOS still refused to use them.
    ///
    /// - Parameter reenablingSwitchedOff: the person chose to turn a helper
    ///   they switched off in Login Items back on. Without it a switched-off
    ///   helper is left alone and reported as `.disabled`.
    public func ensureCurrent(
      _ authorization: MachineOwnerAuthorization,
      reenablingSwitchedOff: Bool = false
    ) async -> InstallerHelperProvisioningOutcome {
      do {
        try credentialValidator.validate(authorization)
      } catch {
        return .credentialsRejected
      }
      guard !Task.isCancelled else {
        return .cancelled
      }
      let status = await probeStatus()
      guard !Task.isCancelled else {
        return .cancelled
      }
      switch status {
      case .current:
        return .alreadyCurrent
      case .disabled where !reenablingSwitchedOff:
        return .disabled
      case .busy:
        return .busy
      case .missing, .outdated, .disabled:
        break
      }
      // Only installing needs an administrator; a standard account can use a
      // helper that is already current.
      guard administrators.isAdministrator(authorization.username) else {
        return .notAdministrator
      }
      // Replacing a helper ends its engine too, so it is replaced only with
      // proof that it is idle, and that proof is checked again immediately
      // before installing. A helper that answers is held for this app alone;
      // one that can't be asked (older, or refusing this app) counts as idle
      // only while no engine process runs under it.
      let token = UUID().uuidString
      let probe = probe
      let holdTracker = ReplacementHoldTracker()
      let clearance: Clearance
      switch status {
      case .outdated:
        if !probe.installedClientRequirementMatchesApp {
          // The installed daemon's client requirement rejects this app, so
          // asking it over XPC would only wake a stopped incompatible daemon
          // to get rejected. Verify idle passively instead.
          guard await probe.observeWork() == .idle else { return .busy }
          clearance = .unaskable
        } else {
          switch await probe.prepareForReplacement(token: token) {
          case true?:
            holdTracker.markHeld()
            clearance = .held
          case false?:
            return .busy
          case nil:
            // The reply may have been lost after a hold was granted; release
            // it, which only the holder's token can, so the helper doesn't
            // refuse work until it lapses.
            await probe.cancelReplacement(token: token)
            guard await probe.observeWork() == .idle else { return .busy }
            clearance = .unaskable
          }
        }
      default:
        // Even when launchd has no plist registered (.missing) or the job is
        // disabled, verify no orphaned helper process or other installer holds
        // active work (via the durable active-job marker and process checks)
        // before authorizing or blessing.
        guard await probe.observeWork() == .idle else { return .busy }
        clearance = .nothingInstalled
      }
      guard !Task.isCancelled else {
        if holdTracker.shouldCancel {
          await probe.cancelReplacement(token: token)
        }
        return .cancelled
      }
      let confirm: @Sendable () async -> Bool = {
        guard !Task.isCancelled else { return false }
        let clear = await Self.stillClear(
          clearance, probe: probe, token: token, holdTracker: holdTracker)
        return clear && !Task.isCancelled
      }
      let outcome = await bless(authorization, confirm: confirm)
      if !outcome.installed, holdTracker.shouldCancel {
        await probe.cancelReplacement(token: token)
      }
      return outcome
    }

    private final class ReplacementHoldTracker: @unchecked Sendable {
      private let lock = NSLock()
      private var mayHold = false

      func markHeld() {
        lock.withLock { mayHold = true }
      }

      var shouldCancel: Bool {
        lock.withLock { mayHold }
      }
    }

    private enum Clearance: Sendable, Equatable {
      case held
      case unaskable
      case nothingInstalled
    }

    /// The last check before installing, after any dialog: the hold is still
    /// this app's and the helper still idle, or, where nothing was installed,
    /// nothing another app has installed since is at work. A held helper can't
    /// start a job after this check. For one that can't be asked, a job could
    /// still start in the instant between this check and `SMJobBless`; an
    /// older helper has no way to refuse work, so that window is a documented
    /// migration limitation.
    private static func stillClear(
      _ clearance: Clearance, probe: any InstallerHelperProbing, token: String,
      holdTracker: ReplacementHoldTracker
    ) async -> Bool {
      switch clearance {
      case .held:
        return await probe.prepareForReplacement(token: token) == true
      case .unaskable, .nothingInstalled:
        if clearance == .nothingInstalled, !probe.isRegistered {
          // Even without a LaunchDaemon plist, re-verify the durable work-state
          // marker and process list right before blessing so an orphaned active
          // helper cannot be interrupted.
          return await probe.observeWork() == .idle
        }
        if !probe.installedClientRequirementMatchesApp {
          return await probe.observeWork() == .idle
        }
        // Whatever is installed now is asked first: a newer helper another
        // app put in place meanwhile can be held, and must be. Even if a
        // newly re-enabled or reappearing helper answers `true`, verify
        // `observeWork() == .idle` so an orphaned active helper holding the
        // durable marker cannot be interrupted.
        switch await probe.prepareForReplacement(token: token) {
        case true?:
          holdTracker.markHeld()
          return await probe.observeWork() == .idle
        case false?:
          return false
        case nil:
          holdTracker.markHeld()
          return await probe.observeWork() == .idle
        }
      }
    }

    private func bless(
      _ authorization: MachineOwnerAuthorization,
      confirm: @escaping @Sendable () async -> Bool
    ) async -> InstallerHelperProvisioningOutcome {
      guard !Task.isCancelled else { return .cancelled }
      switch await blesser.blessSilently(with: authorization, confirm: confirm) {
      case .blessed:
        return await confirmCurrent(.installedSilently)
      case .refused:
        break
      case .cancelled:
        return .cancelled
      case .unavailable:
        return .unavailable
      case .declined:
        return Task.isCancelled ? .cancelled : .busy
      case .failed(let message):
        return .failed(message)
      }
      guard !Task.isCancelled else { return .cancelled }
      switch await blesser.blessWithDialog(confirm: confirm) {
      case .blessed:
        return await confirmCurrent(.installedWithDialog)
      case .refused, .cancelled:
        return .cancelled
      case .unavailable:
        return .unavailable
      case .declined:
        return Task.isCancelled ? .cancelled : .busy
      case .failed(let message):
        return .failed(message)
      }
    }

    /// After installing, the bundled build must be the one answering: a
    /// helper that is silent, or still reports another build, is a failure.
    private func confirmCurrent(
      _ outcome: InstallerHelperProvisioningOutcome
    ) async -> InstallerHelperProvisioningOutcome {
      guard probe.installedClientRequirementMatchesApp else {
        return .incompatibleInstalledHelper
      }
      switch await probeStatus() {
      case .current:
        let housekeeping = housekeeping
        Task.detached { await housekeeping.afterInstall() }
        return outcome
      case .outdated:
        // SMJobBless reports success without replacing a higher build.
        return .failed("SMJobBless succeeded but another build still answers.")
      case .missing, .disabled, .busy:
        return .failed("The helper was installed but does not answer.")
      }
    }
  }

  /// The shipping housekeeping: asks the freshly installed helper to remove
  /// the app the installer package left behind, and logs what it did.
  public struct SystemInstallerHelperHousekeeping: InstallerHelperHousekeeping {
    private static let logger = Logger(
      subsystem: InstallerProductIdentity.appIdentifier, category: "helper")
    private let submitter: @Sendable () throws -> AuthenticatedEngineXPCSubmitter

    public init(
      submitter: @escaping @Sendable () throws -> AuthenticatedEngineXPCSubmitter
    ) {
      self.submitter = submitter
    }

    public func afterInstall() async {
      guard let submitter = try? submitter() else {
        return
      }
      let summary = await submitter.retirePackageInstalledApps() ?? "no answer"
      Self.logger.info("package-installed app retirement: \(summary, privacy: .public)")
    }
  }

  /// The shipping probe: launchd's job file for the synchronous check, and
  /// the helper's own XPC service for the rest.
  public struct SystemInstallerHelperProbe: InstallerHelperProbing {
    private let submitter: @Sendable () throws -> AuthenticatedEngineXPCSubmitter
    private let workingDirectory: URL
    private let expectedMarkerOwner: uid_t

    /// - Parameter submitter: builds a connection to the helper from the
    ///   release configuration; a failure counts as a helper that does not
    ///   answer.
    public init(
      submitter: @escaping @Sendable () throws -> AuthenticatedEngineXPCSubmitter,
      workingDirectory: URL = URL(
        fileURLWithPath: InstallerProductIdentity.helperWorkingDirectory,
        isDirectory: true
      ),
      expectedMarkerOwner: uid_t = 0
    ) {
      self.submitter = submitter
      self.workingDirectory = workingDirectory
      self.expectedMarkerOwner = expectedMarkerOwner
    }

    public var isRegistered: Bool {
      FileManager.default.fileExists(
        atPath: InstallerProductIdentity.systemLaunchDaemonPath
      )
    }

    public var installedClientRequirementMatchesApp: Bool {
      StartupHelperWorkProbe.installedClientRequirementMatch() ?? true
    }

    /// `launchctl print` needs no privileges for a system job and fails when
    /// launchd has no such job loaded.
    public func isLoaded() async -> Bool {
      let label = InstallerProductIdentity.helperIdentifier
      return await Task.detached {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["print", "system/\(label)"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
          try process.run()
        } catch {
          return false
        }
        process.waitUntilExit()
        return process.terminationStatus == 0
      }.value
    }

    public func ping() async -> AuthenticatedEngineXPCSubmitter.PingResult {
      guard let submitter = try? submitter() else {
        return .refused
      }
      return await submitter.pingResult()
    }

    public func reportedVersion() async -> String? {
      guard let submitter = try? submitter() else {
        return nil
      }
      return await submitter.helperVersion()
    }

    public func prepareForReplacement(token: String) async -> Bool? {
      guard let submitter = try? submitter() else {
        return nil
      }
      return await submitter.prepareForReplacement(token: token)
    }

    public func cancelReplacement(token: String) async {
      await (try? submitter())?.cancelReplacement(token: token)
    }

    /// launchd reports the helper's pid without privileges, `ps` lists every
    /// process's parent (catching child engine processes), and the helper's
    /// durable active-job marker records in-process work (which spawns no child
    /// process). Only a helper verifiably idle across all three signals while
    /// no other copy of the installer is open counts as idle; any unreadable
    /// process table, launchd output, or marker fails closed as `.unknown`.
    public func observeWork() async -> InstallerHelperWorkObservation {
      let label = InstallerProductIdentity.helperIdentifier
      let workingDirectory = workingDirectory
      let expectedMarkerOwner = expectedMarkerOwner
      return await Task.detached {
        Self.observeWorkSnapshot(
          label: label,
          workingDirectory: workingDirectory,
          expectedMarkerOwner: expectedMarkerOwner
        )
      }.value
    }

    static func observeWorkSnapshot(
      label: String = InstallerProductIdentity.helperIdentifier,
      workingDirectory: URL = URL(
        fileURLWithPath: InstallerProductIdentity.helperWorkingDirectory,
        isDirectory: true
      ),
      expectedMarkerOwner: uid_t = 0,
      anotherInstallerIsOpen: () -> Bool? = { Self.anotherInstallerIsOpen() },
      runLaunchctl: (String) -> (status: Int32, output: String) = {
        Self.runWithStatus("/bin/launchctl", ["print", "system/\($0)"])
      },
      runPS: () -> (status: Int32, output: String) = {
        Self.runWithStatus("/bin/ps", ["-axo", "ppid="])
      },
      currentBootSessionUUID: () -> String? = {
        try? InstallBootSessionMarker.currentBootSessionUUID()
      },
      isHelperProcessAlive: ((pid_t, pid_t?) -> Bool?)? = nil
    ) -> InstallerHelperWorkObservation {
      switch anotherInstallerIsOpen() {
      case true?: return .working
      case nil: return .unknown
      case false?: break
      }

      let launchd = runLaunchctl(label)
      let helperPID: pid_t?
      switch launchd.status {
      case 0:
        let pidLines = launchd.output.split(separator: "\n").filter {
          $0.trimmingCharacters(in: .whitespaces).hasPrefix("pid = ")
        }
        if let line = pidLines.first {
          let pidText = line.split(separator: "=").last?.trimmingCharacters(in: .whitespaces)
          guard let pid = Int32(pidText ?? ""), pid > 0 else {
            return .unknown
          }
          helperPID = pid
        } else {
          // Loaded but not running: launchd prints a pid only for a live job.
          guard launchd.output.contains("state = not running") else {
            return .unknown
          }
          helperPID = nil
        }
      case 113:
        // No such job: still inspect durable marker in case an orphaned helper
        // process from this boot is still alive performing in-process work.
        helperPID = nil
      default:
        return .unknown
      }

      if let pid = helperPID {
        let table = runPS()
        guard table.status == 0 else { return .unknown }
        let lines = table.output
          .split(whereSeparator: \.isNewline)
          .map { $0.trimmingCharacters(in: .whitespaces) }
          .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return .unknown }
        var hasChild = false
        for line in lines {
          guard let ppid = Int32(line), ppid >= 0 else {
            return .unknown
          }
          if ppid == pid {
            hasChild = true
          }
        }
        if hasChild {
          return .working
        }
      }

      return HelperActiveJobMarker.observeWork(
        in: workingDirectory,
        helperPID: helperPID,
        expectedOwner: expectedMarkerOwner,
        currentBootSessionUUID: currentBootSessionUUID,
        isHelperProcessAlive: isHelperProcessAlive
      )
    }

    /// Another copy of the installer, of any build, name or user, is running:
    /// only an installer sends an older helper work. Only this process is
    /// excluded, by ID, so the same bundle open in another user's session, or
    /// an older process whose bundle was updated in place, still counts. Nil
    /// when the process list can't be verified.
    static func anotherInstallerIsOpen(
      processes: [PackageInstalledAppRetirement.RunningProcess]? =
        PackageInstalledAppRetirement.runningProcesses(),
      own: pid_t = getpid()
    ) -> Bool? {
      guard let processes else { return nil }
      return processes.contains { $0.pid != own && $0.mayBeInstaller }
    }

    private static func runWithStatus(
      _ path: String, _ arguments: [String]
    ) -> (status: Int32, output: String) {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: path)
      process.arguments = arguments
      let output = Pipe()
      process.standardOutput = output
      process.standardError = FileHandle.nullDevice
      do { try process.run() } catch { return (-1, "") }
      let data = output.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

  }
#endif
