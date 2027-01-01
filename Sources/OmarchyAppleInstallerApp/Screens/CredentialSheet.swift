import AppKit
import OmarchyAppleInstallerTrustCore
import OmarchyInstallerUXCore
import SwiftUI

/// Screen C — the machine-owner authorization sheet.
///
/// Password lifecycle (unchanged from the previous view): the password exists
/// only as sheet-local state, is converted straight into a
/// `MachineOwnerAuthorization` on submit, and is cleared at the same three
/// points — on submit, on cancel, and unconditionally on disappear. Nothing
/// above the XPC boundary can retain the string: the session and environment
/// APIs accept only `MachineOwnerAuthorization`.
struct CredentialSheet: View {
  let context: CredentialSheetContext
  let isSimulation: Bool
  let approvedSize: String?
  let onCancel: () -> Void
  let onSubmit: (MachineOwnerAuthorization) -> Void
  /// Asks whether the helper is switched off, as the sheet appears.
  var onCheckHelper: () async -> Void = {}

  @State private var input = CredentialInput(username: "")
  @FocusState private var focus: Field?
  @State private var showsLongWait = false

  private enum Field: Hashable {
    case username
    case password
  }

  var body: some View {
    let showsOpenLoginItems = context.helperSwitchedOff && !isSimulation
    VStack(alignment: .leading, spacing: Space.l + Space.xs) {
      VStack(alignment: .leading, spacing: Space.l) {
        VStack(alignment: .leading, spacing: Space.xs + Space.xxs) {
          Text(isRetry ? PlainLanguage.authorizeRetryTitle : PlainLanguage.authorizeTitle)
            .font(OmarchyTheme.sheetTitle)
            .foregroundStyle(OmarchyTheme.text)
          Text(
            isSimulation
              ? "This simulation uses a test account. No real password is needed."
              : "Use a macOS account that is allowed to install on this Mac. Your password approves the disk changes you reviewed and the final setup."
          )
          .font(OmarchyTheme.detail)
          .foregroundStyle(OmarchyTheme.secondaryText)
          .fixedSize(horizontal: false, vertical: true)
        }

        HStack {
          Text(isRetry ? "Approved operation" : "Space for Omarchy")
            .foregroundStyle(OmarchyTheme.secondaryText)
          Spacer()
          Text(isRetry ? "Recovery authorization only" : approvedSize ?? "Reviewed size")
            .fontWeight(.semibold)
            .monospacedDigit()
        }
        .font(OmarchyTheme.detail)
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.s)
        .background(
          OmarchyTheme.card,
          in: RoundedRectangle(cornerRadius: OmarchyTheme.controlRadius, style: .continuous)
        )
        .overlay(
          RoundedRectangle(cornerRadius: OmarchyTheme.controlRadius, style: .continuous)
            .strokeBorder(OmarchyTheme.separator, lineWidth: 1)
        )

        if showsOpenLoginItems {
          CautionCallout(
            text: PlainLanguage.authorizeHelperSwitchedOffNotice, systemImage: "switch.2")
        } else if context.mentionsBackgroundItem && !isSimulation {
          Text(PlainLanguage.authorizeBackgroundItemNotice)
            .font(OmarchyTheme.caption)
            .foregroundStyle(OmarchyTheme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
        }

        VStack(alignment: .leading, spacing: Space.m) {
          FormField(label: PlainLanguage.authorizeUsernameLabel, reason: input.usernameReason) {
            TextField("", text: isSimulation ? .constant("simulation") : $input.username)
              .textFieldStyle(.roundedBorder)
              .textContentType(.username)
              .accessibilityLabel(PlainLanguage.authorizeUsernameLabel)
              .autocorrectionDisabled()
              .focused($focus, equals: .username)
              .onSubmit { focus = .password }
              .disabled(isSimulation)
          }
          FormField(label: PlainLanguage.authorizePasswordLabel, reason: input.passwordReason) {
            SecureField("", text: isSimulation ? .constant("simulation-only") : $input.password)
              .textFieldStyle(.roundedBorder)
              .textContentType(.password)
              .accessibilityLabel(PlainLanguage.authorizePasswordLabel)
              .privacySensitive()
              .focused($focus, equals: .password)
              .onSubmit(submit)
              .disabled(isSimulation)
          }
        }

        if context.isVerifying || context.error != nil {
          HStack(alignment: .top, spacing: Space.s) {
            if context.isVerifying {
              NativeSpinner().controlSize(.small)
              Text(
                showsLongWait
                  ? PlainLanguage.authorizeStillWorking : PlainLanguage.authorizeChecking)
            } else if let message = errorMessage {
              Image(systemName: "exclamationmark.triangle")
              Text(message)
                .foregroundStyle(OmarchyTheme.danger)
                .textSelection(.enabled)
            }
          }
          .font(OmarchyTheme.detail)
          .foregroundStyle(OmarchyTheme.secondaryText)
          .lineSpacing(OmarchyTheme.helpLineSpacing)
          .frame(maxWidth: .infinity, alignment: .topLeading)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityElement(children: .combine)
        }
      }

      HStack(spacing: Space.s) {
        if showsOpenLoginItems {
          Button(PlainLanguage.openLoginItems) {
            NSWorkspace.shared.open(PlainLanguage.loginItemsSettingsURL)
          }
          .omarchySecondaryButton(size: .large)
          .fixedSize()
          .focusEffectDisabled()
        }
        Spacer(minLength: 0)
        Button(PlainLanguage.authorizeCancel, action: cancel)
          .omarchySecondaryButton(size: .large)
          .fixedSize()
          .keyboardShortcut(.cancelAction)
          .focusEffectDisabled()
        Button(primaryTitle, action: submit)
          .omarchyPrimaryButton(size: .large)
          .fixedSize()
          .keyboardShortcut(.defaultAction)
          .disabled(!input.isValid)
      }
    }
    .padding(Space.l + Space.xs)
    .frame(width: showsOpenLoginItems ? 400 : 310)
    .omarchyTypography()
    .foregroundStyle(OmarchyTheme.text)
    .background(OmarchyTheme.window)
    .disabled(context.isVerifying)
    .onAppear {
      input.username = isSimulation ? "simulation" : NSUserName()
      if isSimulation { input.password = "simulation-only" }
      if !isSimulation { focus = input.username.isEmpty ? .username : .password }
    }
    // The spinner alone reads as stuck once the helper moves from checking
    // the password to preparing the package; after a few seconds say so.
    .task(id: context.isVerifying) {
      showsLongWait = false
      guard context.isVerifying else { return }
      try? await Task.sleep(for: .seconds(5))
      if !Task.isCancelled {
        showsLongWait = true
      }
    }
    .onChange(of: context.error) { _, error in
      if error == .credentialsRejected {
        if isSimulation { input.password = "simulation-only" }
        if !isSimulation { focus = .password }
      }
    }
    .task { await onCheckHelper() }
    .onDisappear {
      input.clearPassword()
    }
  }

  private var isRetry: Bool {
    context.kind == .retryRecoveryAuthorization
  }

  private var primaryTitle: String {
    if context.helperSwitchedOff && !isSimulation {
      return isRetry
        ? PlainLanguage.authorizeTurnOnAndRetry : PlainLanguage.authorizeTurnOnAndInstall
    }
    return isRetry ? "Authorize Recovery" : "Authorize & install"
  }

  private var errorMessage: String? {
    switch context.error {
    case .credentialsRejected: PlainLanguage.authorizeRejected
    case .helperSetupCancelled: PlainLanguage.authorizeHelperCancelled
    case .helperSwitchedOff: PlainLanguage.authorizeHelperSwitchedOff
    case .helperSetupFailed: PlainLanguage.authorizeHelperFailed
    case .incompatibleHelperService: PlainLanguage.authorizeHelperIncompatible
    case .helperBusy: PlainLanguage.authorizeHelperBusy
    case .notAdministrator: PlainLanguage.authorizeNotAdministrator
    case nil: nil
    }
  }

  private func submit() {
    guard let authorization = input.validated() else {
      return
    }
    input.clearPassword()
    onSubmit(authorization)
  }

  private func cancel() {
    input.clearPassword()
    onCancel()
  }
}
