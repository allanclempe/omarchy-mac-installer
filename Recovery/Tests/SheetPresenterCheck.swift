import AppKit

@main struct Check {
  static func panel() -> NSPanel {
    NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 120, height: 80), styleMask: [.titled],
      backing: .buffered, defer: false)
  }

  static func settle() { RunLoop.current.run(until: Date().addingTimeInterval(0.3)) }

  static func main() {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let window = NSWindow(
      contentRect: NSRect(x: -4000, y: -4000, width: 300, height: 200), styleMask: [.titled],
      backing: .buffered, defer: false)
    window.orderFrontRegardless()
    let sheets = SheetPresenter()
    let details = panel()
    let issue = panel()
    var failurePending = false
    var dismissals = 0
    // Mirrors InstallerView.refresh(): a failure waiting behind an open sheet is shown on dismissal.
    sheets.onDismiss = {
      dismissals += 1
      if failurePending, sheets.active == nil {
        failurePending = false
        sheets.present(issue, on: window)
      }
    }

    precondition(sheets.present(details, on: window))
    precondition(!sheets.present(panel(), on: window), "second sheet accepted while one is open")
    settle()
    precondition(window.attachedSheet === details)
    failurePending = true
    sheets.close()
    settle()
    precondition(sheets.active === issue, "issue sheet raised during dismissal was forgotten")
    precondition(window.attachedSheet === issue)
    sheets.close()
    settle()
    precondition(sheets.active == nil && window.attachedSheet == nil, "issue sheet not dismissed")
    precondition(dismissals == 2)
    precondition(!sheets.present(panel(), on: nil), "presented without a window")

    // Utilities → Show Details stays enabled on both failure and repair issue sheets,
    // disabled before any log output on welcome, and disabled when another sheet is open.
    precondition(
      !DetailsSheetCoordinator.canShowDetails(
        isWelcome: true, hasLogOutput: false, hasActiveSheet: false, issueShowing: false))
    precondition(
      !DetailsSheetCoordinator.canShowDetails(
        isWelcome: true, hasLogOutput: false, hasActiveSheet: true, issueShowing: true))
    precondition(
      DetailsSheetCoordinator.canShowDetails(
        isWelcome: true, hasLogOutput: true, hasActiveSheet: false, issueShowing: false))
    precondition(
      DetailsSheetCoordinator.canShowDetails(
        isWelcome: true, hasLogOutput: true, hasActiveSheet: true, issueShowing: true))
    precondition(
      !DetailsSheetCoordinator.canShowDetails(
        isWelcome: true, hasLogOutput: true, hasActiveSheet: true, issueShowing: false))
    precondition(
      DetailsSheetCoordinator.canShowDetails(
        isWelcome: false, hasLogOutput: false, hasActiveSheet: false, issueShowing: false))
    precondition(
      DetailsSheetCoordinator.canShowDetails(
        isWelcome: false, hasLogOutput: false, hasActiveSheet: true, issueShowing: true))
    precondition(
      !DetailsSheetCoordinator.canShowDetails(
        isWelcome: false, hasLogOutput: false, hasActiveSheet: true, issueShowing: false))

    // Exercise the real DetailsSheetCoordinator across all three repair issues,
    // repeated cycles, copy errors, failed presentation, and interrupting failures.
    var coordinator = DetailsSheetCoordinator()
    for repairKind: EnrollmentGateIssue in [
      .wrongPair, .powerButtonRequired, .optionsRecoveryRequired,
    ] {
      for _ in 0..<2 {
        let suspended = coordinator.beginPresentingDetails(
          from: repairKind, isRepair: repairKind.canRepairStartupSelection)
        precondition(suspended == repairKind)
        precondition(
          coordinator.finishPresentingDetails(shown: true, suspendedIssue: suspended) == nil)
        precondition(coordinator.detailsShowing)

        // Copying disables Done; copy failures stay local and never drop repair restoration.
        precondition(coordinator.startCopyLog())
        precondition(!coordinator.startCopyLog(), "duplicate copy started while busy")
        precondition(!coordinator.canDismissDetails, "Done allowed while copying")
        precondition(coordinator.finishCopyLog(error: "Disk read failed"))
        precondition(coordinator.copyError == "Disk read failed")
        precondition(coordinator.canDismissDetails)

        precondition(
          coordinator.didDismissDetails(hasPendingIssue: false, hasPendingFailure: false)
            == .restoreRepairIssue(repairKind))
        precondition(!coordinator.detailsShowing)
        precondition(coordinator.copyError == nil)
        // Late copy callback after dismissal is ignored cleanly.
        precondition(!coordinator.finishCopyLog(error: "Late error"))
        precondition(coordinator.copyError == nil)
      }
    }

    // Ordinary failures are consumed when opening Show Details and do not return on Done.
    let ordinarySuspended = coordinator.beginPresentingDetails(
      from: EnrollmentGateIssue.cannotVerify,
      isRepair: EnrollmentGateIssue.cannotVerify.canRepairStartupSelection)
    precondition(ordinarySuspended == nil)
    precondition(
      coordinator.finishPresentingDetails(shown: true, suspendedIssue: ordinarySuspended) == nil)
    precondition(
      coordinator.didDismissDetails(hasPendingIssue: false, hasPendingFailure: false) == .none)

    // Failed presentation restores the repair issue immediately.
    let failedPresent = coordinator.beginPresentingDetails(
      from: .optionsRecoveryRequired, isRepair: true)
    precondition(
      coordinator.finishPresentingDetails(shown: false, suspendedIssue: failedPresent)
        == .optionsRecoveryRequired)
    precondition(!coordinator.detailsShowing)

    // An unrelated failure raised while Details is open shows first, then closing
    // that failure still restores the suspended repair issue.
    let bgSuspended = coordinator.beginPresentingDetails(from: .wrongPair, isRepair: true)
    precondition(
      coordinator.finishPresentingDetails(shown: true, suspendedIssue: bgSuspended) == nil)
    precondition(
      coordinator.didDismissDetails(hasPendingIssue: false, hasPendingFailure: true) == .none)
    precondition(
      coordinator.takeSuspendedRepairIssueIfUnblocked(
        hasPendingIssue: false, hasPendingFailure: false) == .wrongPair)
    precondition(
      coordinator.takeSuspendedRepairIssueIfUnblocked(
        hasPendingIssue: false, hasPendingFailure: false) == nil)

    // Verify real RecoverySheet.updateMessage resizes inline while attached
    // and SheetPresenter restores the repair sheet on Details dismissal.
    let repairIssue = panel()
    let repairDetails = RecoverySheet(
      title: "Installation details",
      message: "Short message.",
      width: 550, body: NSView(), bodyHeight: 80, buttons: [])

    var liveCoordinator = DetailsSheetCoordinator()
    sheets.onDismiss = {
      if liveCoordinator.detailsShowing {
        if case .restoreRepairIssue = liveCoordinator.didDismissDetails(
          hasPendingIssue: false, hasPendingFailure: false)
        {
          sheets.present(repairIssue, on: window)
        }
      }
    }
    precondition(sheets.present(repairIssue, on: window))
    settle()
    precondition(window.attachedSheet === repairIssue)
    let liveSuspended = liveCoordinator.beginPresentingDetails(
      from: .optionsRecoveryRequired, isRepair: true)
    sheets.close()
    let opened = sheets.present(repairDetails, on: window)
    precondition(opened)
    precondition(
      liveCoordinator.finishPresentingDetails(shown: opened, suspendedIssue: liveSuspended) == nil)
    settle()
    precondition(window.attachedSheet === repairDetails)
    let attachedHeight = repairDetails.frame.height
    repairDetails.updateMessage(
      "Short message.\nCould not copy the log: An extended error description that wraps across lines to verify dynamic sheet resizing."
    )
    settle()
    precondition(repairDetails.frame.height > attachedHeight)
    sheets.close()
    settle()
    precondition(sheets.active === repairIssue && window.attachedSheet === repairIssue)
    sheets.close()
    settle()
    precondition(sheets.active == nil && window.attachedSheet == nil)

    print(
      "PASS sheet lifecycle: coordinator, inline copy errors, and repair-sheet return after Show Details"
    )
    window.orderOut(nil)
  }
}
