import AppKit

/// Tracks Utilities → Show Details state and preserves any pairing or
/// startup-disk repair issue while the log sheet is open.
struct DetailsSheetCoordinator {
  enum DismissOutcome: Equatable {
    case none
    case restoreRepairIssue(EnrollmentGateIssue)
  }

  private(set) var detailsShowing = false
  private(set) var suspendedRepairIssue: EnrollmentGateIssue?
  private(set) var copyingLog = false
  private(set) var copyError: String?

  static func canShowDetails(
    isWelcome: Bool, hasLogOutput: Bool, hasActiveSheet: Bool, issueShowing: Bool
  ) -> Bool {
    // There is nothing to show before the first attempt has logged anything.
    guard !isWelcome || hasLogOutput else { return false }
    return !hasActiveSheet || issueShowing
  }

  mutating func beginPresentingDetails(
    from issue: EnrollmentGateIssue?, isRepair: Bool
  ) -> EnrollmentGateIssue? {
    copyError = nil
    return isRepair ? issue : nil
  }

  /// Records whether the Details sheet opened; returns any repair issue that
  /// must be restored immediately when presentation failed.
  mutating func finishPresentingDetails(
    shown: Bool, suspendedIssue: EnrollmentGateIssue?
  ) -> EnrollmentGateIssue? {
    if shown {
      detailsShowing = true
      if let suspendedIssue { suspendedRepairIssue = suspendedIssue }
      return nil
    }
    detailsShowing = false
    return suspendedIssue
  }

  mutating func startCopyLog() -> Bool {
    guard detailsShowing, !copyingLog else { return false }
    copyingLog = true
    copyError = nil
    return true
  }

  /// Records completion of an asynchronous Copy Log operation. Returns true
  /// when the Details sheet is still active and should refresh its message.
  mutating func finishCopyLog(error: String?) -> Bool {
    copyingLog = false
    guard detailsShowing else { return false }
    copyError = error
    return true
  }

  var canDismissDetails: Bool { !copyingLog }

  mutating func didDismissDetails(
    hasPendingIssue: Bool, hasPendingFailure: Bool
  ) -> DismissOutcome {
    guard detailsShowing else { return .none }
    detailsShowing = false
    copyError = nil
    guard !hasPendingIssue && !hasPendingFailure, let issue = suspendedRepairIssue else {
      return .none
    }
    suspendedRepairIssue = nil
    return .restoreRepairIssue(issue)
  }

  /// If a separate failure appeared while Details was open, dismissing that
  /// failure sheet can still return to the suspended repair issue.
  mutating func takeSuspendedRepairIssueIfUnblocked(
    hasPendingIssue: Bool, hasPendingFailure: Bool
  ) -> EnrollmentGateIssue? {
    guard !detailsShowing, !hasPendingIssue, !hasPendingFailure,
      let issue = suspendedRepairIssue
    else { return nil }
    suspendedRepairIssue = nil
    return issue
  }

  mutating func clearSuspendedRepairIssue() { suspendedRepairIssue = nil }
}

/// Tracks the one sheet attached to the installer window.
final class SheetPresenter {
  private(set) var active: NSWindow?
  /// Runs after a sheet has fully closed; it may present the next sheet.
  var onDismiss: (() -> Void)?

  @discardableResult func present(_ sheet: NSWindow, on window: NSWindow?) -> Bool {
    guard let window, active == nil else { return false }
    active = sheet
    window.beginSheet(sheet) { [weak self, weak sheet] _ in
      guard let self, let sheet, self.active === sheet else { return }
      self.active = nil
      self.onDismiss?()
    }
    return true
  }

  func close() {
    guard let sheet = active else { return }
    // endSheet runs the completion synchronously, and onDismiss can present
    // another sheet. Release this one first so that sheet is not forgotten.
    active = nil
    sheet.sheetParent?.endSheet(sheet)
    sheet.orderOut(nil)
    onDismiss?()
  }
}
