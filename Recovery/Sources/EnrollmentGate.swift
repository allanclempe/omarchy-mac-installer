import Darwin
import Foundation

// Interpret bputil's environment report separately from any command execution.
// Unknown output never authorizes enrollment.
enum EnrollmentGateIssue: String, Error, Identifiable, LocalizedError {
  case notRecovery, rootRequired, wrongPair, powerButtonRequired, optionsRecoveryRequired,
    cannotVerify
  var id: String { rawValue }

  var title: String {
    switch self {
    case .notRecovery: return "Open Aurora Installer in Recovery"
    case .rootRequired: return "Open the installer from Recovery"
    case .wrongPair: return "Open Omarchy’s paired Recovery"
    case .powerButtonRequired: return "Start Recovery with the power button"
    case .optionsRecoveryRequired: return "Open Omarchy’s paired Recovery via Options"
    case .cannotVerify: return "Couldn’t verify the recovery environment"
    }
  }
  var message: String {
    message(
      volumePath: "/Volumes/Omarchy", volumeName: "Omarchy", systemUUID: "",
      hasSetupLauncher: false)
  }

  func message(
    volumePath: String, volumeName: String = "", systemUUID: String = "",
    hasSetupLauncher: Bool = false
  ) -> String {
    switch self {
    case .notRecovery:
      return
        "Shut down, wait about 20 seconds until your Mac is completely off, then hold the power button until Startup Options appears. Select Omarchy to finish setup."
    case .rootRequired:
      return
        "Launch Aurora Installer from Recovery’s Utilities menu or Terminal. No installation changes have been made."
    case .wrongPair:
      return
        "This Recovery belongs to a different installation. Aurora will select Omarchy as the startup disk and shut down. Wait about 20 seconds until your Mac is completely off, hold the power button continuously until Startup Options appears, then select Omarchy."
    case .powerButtonRequired:
      return
        "This is ordinary Recovery. Aurora will select Omarchy as the startup disk and shut down. Wait about 20 seconds until your Mac is completely off, hold the power button continuously until Startup Options appears, then select Omarchy. Do not press and release it first."
    case .optionsRecoveryRequired:
      let primaryCommand = EnrollmentGate.manualSetupCommand(
        volumePath: volumePath, hasSetupLauncher: hasSetupLauncher)
      if EnrollmentGate.usesSimpleVolumeMount(volumePath: volumePath, volumeName: volumeName) {
        let mountTarget = EnrollmentGate.shellQuote(volumeName)
        let duplicateGuidance =
          systemUUID.isEmpty
          ? "If another drive or volume is also named \(volumeName), disconnect it first."
          : "If another drive or volume is also named \(volumeName), disconnect it first or open Utilities → Show Details for this volume’s UUID mount commands."
        return
          "Omarchy is already set as the startup disk, but this Recovery is not Omarchy’s paired power-button Recovery (1TR). Shut down, wait about 20 seconds until your Mac is completely off, then hold the power button continuously until Startup Options appears. Choose Options (not Omarchy), click Continue, open Utilities → Terminal, and run:\n\n\(primaryCommand)\n\nIf it isn’t mounted yet, mount it first and run that command again:\ndiskutil mount \(mountTarget)\n\n\(duplicateGuidance)"
      }
      guard !systemUUID.isEmpty else {
        return
          "Omarchy is already set as the startup disk, but this Recovery is not Omarchy’s paired power-button Recovery (1TR). Shut down, wait about 20 seconds until your Mac is completely off, then hold the power button continuously until Startup Options appears. Choose Options (not Omarchy), click Continue, open Utilities → Terminal, and run:\n\n\(primaryCommand)"
      }
      let uuidArg = EnrollmentGate.shellQuote(systemUUID)
      let relativeCommand =
        hasSetupLauncher
        ? "./setup"
        : "'./Omarchy Installer.app/Contents/MacOS/OmarchyRecovery'"
      return
        "Omarchy is already set as the startup disk, but this Recovery is not Omarchy’s paired power-button Recovery (1TR). Shut down, wait about 20 seconds until your Mac is completely off, then hold the power button continuously until Startup Options appears. Choose Options (not Omarchy), click Continue, open Utilities → Terminal, and first verify Omarchy’s mount point:\n\ndiskutil mount \(uuidArg)\ndiskutil info \(uuidArg) | grep \"Mount Point\"\n\nIf Mount Point is \(volumePath), run:\n\(primaryCommand)\n\nIf Mount Point is different, cd into that Mount Point and run:\n\(relativeCommand)"
    case .cannotVerify:
      return
        "Aurora could not confirm that this is Omarchy’s paired power-button Recovery. No installation changes have been made. Restart into that Recovery and try again."
    }
  }
  var canRepairStartupSelection: Bool {
    self == .wrongPair || self == .powerButtonRequired || self == .optionsRecoveryRequired
  }
  var repairButtonTitle: String {
    self == .optionsRecoveryRequired ? "Shut Down" : "Set Startup Disk and Shut Down"
  }
  var errorDescription: String? { message }
}

enum EnrollmentGate {
  static let expectedSetupLauncherScript =
    """
    #!/bin/sh
    set -eu
    root=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
    exec "$root/Omarchy Installer.app/Contents/MacOS/OmarchyRecovery" "$@"
    """ + "\n"

  /// - Parameter targetIsDefault: `true` if Omarchy is confirmed as the default
  ///   startup disk, `false` if another volume is default, `nil` if reading the
  ///   default startup disk failed (fails closed to `.cannotVerify`).
  static func issue(
    isRecovery: Bool, isRoot: Bool, policy: String?, targetIsDefault: Bool? = false
  ) -> EnrollmentGateIssue? {
    guard isRecovery else { return .notRecovery }
    guard isRoot else { return .rootRequired }
    guard let policy else { return .cannotVerify }
    let fields = policy.split(whereSeparator: { $0.isNewline }).compactMap {
      line -> (String, String)? in
      guard let colon = line.firstIndex(of: ":") else { return nil }
      let name = line[..<colon].trimmingCharacters(in: .whitespaces)
      let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      return (name, value)
    }
    // Match Asahi's precedence: the current environment is authoritative.
    // OS Type is an older fallback and can describe a different policy field.
    let current = fields.filter { $0.0 == "Current OS environment" }.map { $0.1.lowercased() }
    let environments =
      current.isEmpty ? fields.filter { $0.0 == "OS Type" }.map { $0.1.lowercased() } : current
    guard !environments.isEmpty, Set(environments).count == 1 else { return .cannotVerify }
    let environment = environments[0]
    if environment == "macos" { return .notRecovery }
    guard ["one true recoveryos", "ordinary recoveryos", "recoveryos"].contains(environment) else {
      return .cannotVerify
    }
    // bputil labels the target policy Paired/Unpaired. Match a complete
    // field value so warnings or "Not Paired" cannot count as approval.
    let paired = fields.contains { $0.1 == "Paired" }
    let unpaired = fields.contains { ["Unpaired", "Not Paired"].contains($0.1) }
    if unpaired && paired { return .cannotVerify }
    if unpaired {
      switch targetIsDefault {
      case .some(true): return .optionsRecoveryRequired
      case .some(false): return .wrongPair
      case nil: return .cannotVerify
      }
    }
    guard paired else { return .cannotVerify }
    if environment == "one true recoveryos" { return nil }
    switch targetIsDefault {
    case .some(true): return .optionsRecoveryRequired
    case .some(false): return .powerButtonRequired
    case nil: return .cannotVerify
    }
  }

  /// Non-secret summary of environment and pairing fields from `bputil -d -v`
  /// for diagnosing Recovery pairing rejections in the installer log.
  static func diagnosticSummary(policy: String) -> String {
    let lines = policy.split(whereSeparator: { $0.isNewline }).compactMap { line -> String? in
      guard let colon = line.firstIndex(of: ":") else { return nil }
      let name = line[..<colon].trimmingCharacters(in: .whitespaces)
      let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      if name == "Current OS environment" || name == "OS Type"
        || ["Paired", "Unpaired", "Not Paired"].contains(value)
      {
        return "\(name)=\(value)"
      }
      return nil
    }
    return lines.isEmpty ? "no environment/pairing fields" : lines.joined(separator: ", ")
  }

  /// Non-secret diagnostic record appended to the Recovery installer log on
  /// preflight rejection, always preserving volume path, `systemUUID`, and
  /// UUID-based mount commands for `.optionsRecoveryRequired`.
  static func diagnosticLogLine(
    policy: String, targetIsDefault: Bool?, issue: EnrollmentGateIssue,
    volumePath: String, volumeName: String, systemUUID: String, hasSetupLauncher: Bool
  ) -> String {
    let summary = diagnosticSummary(policy: policy)
    let defaultState = targetIsDefault.map(String.init(describing:)) ?? "unknown"
    let detail = issue.message(
      volumePath: volumePath, volumeName: volumeName, systemUUID: systemUUID,
      hasSetupLauncher: hasSetupLauncher)
    var line =
      "Recovery environment rejected (\(summary), targetIsDefault=\(defaultState), volume=\(volumePath), systemUUID=\(systemUUID)): \(issue.title). \(detail)"
    if issue == .optionsRecoveryRequired, !systemUUID.isEmpty,
      usesSimpleVolumeMount(volumePath: volumePath, volumeName: volumeName)
    {
      let uuidArg = shellQuote(systemUUID)
      line +=
        " UUID mount fallback: diskutil mount \(uuidArg) && diskutil info \(uuidArg) | grep \"Mount Point\""
    }
    return line
  }

  static func usesSimpleVolumeMount(volumePath: String, volumeName: String) -> Bool {
    isSafeSimpleVolumeName(volumeName)
      && volumePath.utf8.elementsEqual("/Volumes/\(volumeName)".utf8)
  }

  private static func asciiLowercased(_ value: String) -> [UInt8] {
    value.utf8.map { byte in
      byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z") ? byte + 32 : byte
    }
  }

  /// Returns true only when `name` is unambiguously interpreted by
  /// `diskutil mount <name>` as a volume name rather than a flag, reserved
  /// option keyword, path, BSD device identifier, or UUID.
  static func isSafeSimpleVolumeName(_ name: String) -> Bool {
    let bytes = asciiLowercased(name)
    guard !bytes.isEmpty,
      bytes[0] != UInt8(ascii: "-"),
      !bytes.contains(UInt8(ascii: "/")),
      name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
    else { return false }
    if bytes == Array("readonly".utf8) || bytes == Array("nobrowse".utf8) { return false }
    if UUID(uuidString: name) != nil { return false }
    let diskPrefix = Array("disk".utf8)
    let rdiskPrefix = Array("rdisk".utf8)
    let digitIndex: Int?
    if bytes.starts(with: rdiskPrefix) {
      digitIndex = rdiskPrefix.count
    } else if bytes.starts(with: diskPrefix) {
      digitIndex = diskPrefix.count
    } else {
      digitIndex = nil
    }
    if let index = digitIndex, index < bytes.count,
      bytes[index] >= UInt8(ascii: "0") && bytes[index] <= UInt8(ascii: "9")
    {
      return false
    }
    return true
  }

  /// Verifies that `<volume>/setup` is an executable, non-group/world-writable
  /// regular file owned by root or the current user (never a symlink, FIFO, or
  /// directory) containing the exact Omarchy Recovery launcher.
  static func hasVerifiedSetupLauncher(at volume: URL) -> Bool {
    let path = volume.appendingPathComponent("setup").path
    let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    let expected = Data(expectedSetupLauncherScript.utf8)
    var fdInfo = stat()
    guard fstat(fd, &fdInfo) == 0,
      (fdInfo.st_mode & S_IFMT) == S_IFREG,
      (fdInfo.st_mode & 0o111) != 0,
      (fdInfo.st_mode & 0o022) == 0,
      fdInfo.st_uid == 0 || fdInfo.st_uid == geteuid(),
      fdInfo.st_size == off_t(expected.count)
    else { return false }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: expected.count + 1)
    while data.count <= expected.count {
      let count = Darwin.read(fd, &buffer, buffer.count - data.count)
      if count < 0 {
        if errno == EINTR { continue }
        return false
      }
      if count == 0 { break }
      data.append(buffer, count: count)
    }
    return data == expected
  }

  /// Exact Terminal command to launch this app from paired 1TR after choosing Options.
  static func manualSetupCommand(volumePath: String, hasSetupLauncher: Bool) -> String {
    let path =
      hasSetupLauncher
      ? "\(volumePath)/setup"
      : "\(volumePath)/Omarchy Installer.app/Contents/MacOS/OmarchyRecovery"
    return shellQuote(path)
  }

  static func shellQuote(_ value: String) -> String {
    let safe =
      !value.isEmpty
      && value.unicodeScalars.allSatisfy {
        ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0)
          || $0 == "/" || $0 == "_" || $0 == "." || $0 == "-"
      }
    if safe { return value }
    var quoted = "'"
    for scalar in value.unicodeScalars {
      if scalar == "'" {
        quoted += "'\\''"
      } else {
        quoted.unicodeScalars.append(scalar)
      }
    }
    quoted += "'"
    return quoted
  }
}

// Do not shut down after a failed selection or an unverified readback.
enum RecoveryBootRepair {
  enum Failure: Error { case selectionNotVerified }
  static func perform(
    isTargetDefault: () throws -> Bool,
    selectTarget: () throws -> Void,
    shutDown: () throws -> Void
  ) throws {
    if try !isTargetDefault() { try selectTarget() }
    guard try isTargetDefault() else { throw Failure.selectionNotVerified }
    try shutDown()
  }
}
