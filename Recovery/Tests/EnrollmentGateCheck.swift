import Foundation

@main struct EnrollmentGateCheck {
  enum FixtureFailure: Error { case selectionFailed }
  static func main() throws {
    func check(
      _ policy: String?, _ expected: EnrollmentGateIssue?, recovery: Bool = true, root: Bool = true,
      targetIsDefault: Bool? = false
    ) {
      precondition(
        EnrollmentGate.issue(
          isRecovery: recovery, isRoot: root, policy: policy, targetIsDefault: targetIsDefault)
          == expected)
    }
    check(nil, .notRecovery, recovery: false)
    check(nil, .rootRequired, root: false)
    check(nil, .cannotVerify)
    check("Current OS environment: macOS\nPairing: Paired", .notRecovery)
    check("Current OS environment: one true recoveryOS\nPairing: Paired", nil)
    check(
      "Current OS environment: one true recoveryOS\nPairing: Paired", nil,
      targetIsDefault: true)
    check(
      "Current OS environment: one true recoveryOS\nPairing: Paired", nil,
      targetIsDefault: nil)
    check(" OS Type : one true recoveryOS\r\n Pairing : Paired\r\n", nil)
    check("Current OS environment: ordinary recoveryOS\nPairing: Paired", .powerButtonRequired)
    check(
      "Current OS environment: ordinary recoveryOS\nPairing: Paired", .optionsRecoveryRequired,
      targetIsDefault: true)
    check(
      "Current OS environment: ordinary recoveryOS\nPairing: Paired", .cannotVerify,
      targetIsDefault: nil)
    check("OS Type: recoveryOS\nPairing: Paired", .powerButtonRequired)
    check("OS Type: one true recoveryOS\nPairing: Unpaired", .wrongPair)
    check(
      "OS Type: one true recoveryOS\nPairing: Unpaired", .optionsRecoveryRequired,
      targetIsDefault: true)
    check(
      "OS Type: one true recoveryOS\nPairing: Unpaired", .cannotVerify,
      targetIsDefault: nil)
    check("OS Type: ordinary recoveryOS\nPairing: Not Paired", .wrongPair)
    check(
      "OS Type: ordinary recoveryOS\nPairing: Not Paired", .optionsRecoveryRequired,
      targetIsDefault: true)
    check(
      "OS Type: ordinary recoveryOS\nPairing: Not Paired", .cannotVerify,
      targetIsDefault: nil)
    precondition(EnrollmentGateIssue.optionsRecoveryRequired.canRepairStartupSelection)
    precondition(EnrollmentGateIssue.optionsRecoveryRequired.repairButtonTitle == "Shut Down")
    precondition(
      EnrollmentGateIssue.wrongPair.repairButtonTitle == "Set Startup Disk and Shut Down")
    let verifiedOptionsMessage = EnrollmentGateIssue.optionsRecoveryRequired.message(
      volumePath: "/Volumes/Omarchy",
      systemUUID: "11111111-1111-4111-8111-111111111111",
      hasSetupLauncher: true)
    precondition(verifiedOptionsMessage.contains("Choose Options (not Omarchy)"))
    let mountIdx = verifiedOptionsMessage.range(
      of: "diskutil mount 11111111-1111-4111-8111-111111111111")!.lowerBound
    let infoIdx = verifiedOptionsMessage.range(
      of: "diskutil info 11111111-1111-4111-8111-111111111111 | grep \"Mount Point\"")!.lowerBound
    let cmdIdx = verifiedOptionsMessage.range(of: "/Volumes/Omarchy/setup")!.lowerBound
    precondition(mountIdx < infoIdx && infoIdx < cmdIdx)
    precondition(verifiedOptionsMessage.contains("If Mount Point is /Volumes/Omarchy"))
    precondition(
      verifiedOptionsMessage.contains(
        "If Mount Point is different, cd into that Mount Point and run:\n./setup"))

    // When the launcher fails verification, the message must NEVER direct the
    // user to run `setup` (neither primary nor remount fallback).
    let unverifiedOptionsMessage = EnrollmentGateIssue.optionsRecoveryRequired.message(
      volumePath: "/Volumes/Omarchy",
      systemUUID: "11111111-1111-4111-8111-111111111111",
      hasSetupLauncher: false)
    precondition(!unverifiedOptionsMessage.contains("/setup"))
    precondition(!unverifiedOptionsMessage.contains("./setup"))
    precondition(
      unverifiedOptionsMessage.contains(
        "'/Volumes/Omarchy/Omarchy Installer.app/Contents/MacOS/OmarchyRecovery'"))
    precondition(
      unverifiedOptionsMessage.contains(
        "If Mount Point is different, cd into that Mount Point and run:\n'./Omarchy Installer.app/Contents/MacOS/OmarchyRecovery'"
      ))
    // Default `.message` fails closed to the bundle executable too.
    precondition(!EnrollmentGateIssue.optionsRecoveryRequired.message.contains("/setup"))
    precondition(
      EnrollmentGate.diagnosticSummary(
        policy: "OS Type : ordinary recoveryOS\nOS Pairing Status : Not Paired\nECID: 0x1234")
        == "OS Type=ordinary recoveryOS, OS Pairing Status=Not Paired")
    precondition(
      EnrollmentGate.manualSetupCommand(volumePath: "/Volumes/Omarchy", hasSetupLauncher: true)
        == "/Volumes/Omarchy/setup")
    precondition(
      EnrollmentGate.manualSetupCommand(volumePath: "/Volumes/Omarchy", hasSetupLauncher: false)
        == "'/Volumes/Omarchy/Omarchy Installer.app/Contents/MacOS/OmarchyRecovery'")
    precondition(
      EnrollmentGate.manualSetupCommand(volumePath: "/Volumes/Omarchy 2", hasSetupLauncher: true)
        == "'/Volumes/Omarchy 2/setup'")
    precondition(
      EnrollmentGate.manualSetupCommand(volumePath: "/Volumes/Omarchy 2", hasSetupLauncher: false)
        == "'/Volumes/Omarchy 2/Omarchy Installer.app/Contents/MacOS/OmarchyRecovery'")
    precondition(
      EnrollmentGate.manualSetupCommand(volumePath: "/Volumes/A'B", hasSetupLauncher: true)
        == "'/Volumes/A'\\''B/setup'")

    // Verify hasVerifiedSetupLauncher accepts only the exact executable regular script.
    let expectedLiteralScript =
      """
      #!/bin/sh
      set -eu
      root=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
      exec "$root/Omarchy Installer.app/Contents/MacOS/OmarchyRecovery" "$@"
      """ + "\n"
    let fm = FileManager.default
    let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: temp) }
    let setup = temp.appendingPathComponent("setup")
    precondition(!EnrollmentGate.hasVerifiedSetupLauncher(at: temp))
    // Directory named setup must be rejected even though it is searchable/executable.
    try fm.createDirectory(at: setup, withIntermediateDirectories: false)
    precondition(!EnrollmentGate.hasVerifiedSetupLauncher(at: temp))
    try fm.removeItem(at: setup)
    // Symlink to a valid script must be rejected.
    let realTarget = temp.appendingPathComponent("real-setup")
    try Data(expectedLiteralScript.utf8).write(to: realTarget)
    precondition(chmod(realTarget.path, 0o755) == 0)
    try fm.createSymbolicLink(at: setup, withDestinationURL: realTarget)
    precondition(!EnrollmentGate.hasVerifiedSetupLauncher(at: temp))
    try fm.removeItem(at: setup)
    // Wrong content must be rejected even if executable.
    try Data("#!/bin/sh\necho wrong\n".utf8).write(to: setup)
    precondition(chmod(setup.path, 0o755) == 0)
    precondition(!EnrollmentGate.hasVerifiedSetupLauncher(at: temp))
    // Same-length 1-byte mismatch must be rejected.
    var mutated = Data(expectedLiteralScript.utf8)
    mutated[mutated.count - 2] = UInt8(ascii: "X")
    try mutated.write(to: setup)
    precondition(chmod(setup.path, 0o755) == 0)
    precondition(!EnrollmentGate.hasVerifiedSetupLauncher(at: temp))
    // FIFO named setup must fail cleanly without blocking.
    try fm.removeItem(at: setup)
    precondition(mkfifo(setup.path, 0o755) == 0)
    precondition(!EnrollmentGate.hasVerifiedSetupLauncher(at: temp))
    try fm.removeItem(at: setup)
    // Non-executable expected script must be rejected.
    try Data(expectedLiteralScript.utf8).write(to: setup)
    precondition(chmod(setup.path, 0o644) == 0)
    precondition(!EnrollmentGate.hasVerifiedSetupLauncher(at: temp))
    // Group- or world-writable expected script must be rejected.
    precondition(chmod(setup.path, 0o775) == 0)
    precondition(!EnrollmentGate.hasVerifiedSetupLauncher(at: temp))
    precondition(chmod(setup.path, 0o777) == 0)
    precondition(!EnrollmentGate.hasVerifiedSetupLauncher(at: temp))
    // Exact executable regular script passes.
    precondition(chmod(setup.path, 0o755) == 0)
    precondition(EnrollmentGate.hasVerifiedSetupLauncher(at: temp))
    check("Warning: use one true recoveryOS\nPairing: Paired", .cannotVerify)
    check("OS Type: not one true recoveryOS\nPairing: Paired", .cannotVerify)
    check("OS Type: one true recoveryOS\nPairing: Not Paired\nOther: Paired", .cannotVerify)
    check(
      "OS Type: one true recoveryOS\nCurrent OS environment: ordinary recoveryOS\nPairing: Paired",
      .powerButtonRequired)
    check("Current OS environment: one true recoveryOS\nOS Type: Paired", nil)
    check(
      "Current OS environment: one true recoveryOS\nCurrent OS environment: ordinary recoveryOS\nPairing: Paired",
      .cannotVerify)
    check("OS Type: one true recoveryOS\nPairing: Paired eventually", .cannotVerify)

    var selected = false
    var calls: [String] = []
    try RecoveryBootRepair.perform(
      isTargetDefault: {
        calls.append("read")
        return selected
      },
      selectTarget: {
        calls.append("select")
        selected = true
      }, shutDown: { calls.append("shutdown") })
    precondition(calls == ["read", "select", "read", "shutdown"])

    calls = []
    try RecoveryBootRepair.perform(
      isTargetDefault: {
        calls.append("read")
        return true
      }, selectTarget: { preconditionFailure("Already selected; no authorization needed") },
      shutDown: { calls.append("shutdown") })
    precondition(calls == ["read", "read", "shutdown"])

    var shutDown = false
    do {
      try RecoveryBootRepair.perform(
        isTargetDefault: { false },
        selectTarget: { throw FixtureFailure.selectionFailed },
        shutDown: { shutDown = true })
      preconditionFailure("Selection failure was accepted")
    } catch FixtureFailure.selectionFailed {}
    precondition(!shutDown)
    do {
      try RecoveryBootRepair.perform(
        isTargetDefault: { false }, selectTarget: {},
        shutDown: { shutDown = true })
      preconditionFailure("Failed readback was accepted")
    } catch RecoveryBootRepair.Failure.selectionNotVerified {}
    precondition(!shutDown)
    var reads = 0
    do {
      try RecoveryBootRepair.perform(
        isTargetDefault: {
          reads += 1
          return reads == 1
        },
        selectTarget: {}, shutDown: { shutDown = true })
      preconditionFailure("Changed startup selection was accepted")
    } catch RecoveryBootRepair.Failure.selectionNotVerified {}
    precondition(!shutDown)
    print(
      "PASS environment classifications; selection/readback/shutdown ordering; no shutdown on failed or changed selection"
    )
  }
}
