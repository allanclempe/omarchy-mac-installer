import AppKit
import OmarchyAppleInstallerTrustCore
import OmarchyInstallerUXCore
import SwiftUI

struct OmarchyRemovalSheet: View {
  let isSimulation: Bool
  let onBusyChanged: (Bool) -> Void
  let onClose: () -> Void
  let onRequiresReview: () -> Void
  let simulationScenario: String?

  @State private var ticket: OmarchyRemovalTicket?
  @State private var phrase = ""
  @FocusState private var phraseFocused: Bool
  @State private var username = NSUserName()
  @State private var password = ""
  @State private var busy = false
  @State private var submitted = false
  @State private var completed = false
  @State private var message = "Checking for an existing Omarchy installation…"
  @State private var client: AuthenticatedEngineXPCSubmitter?
  /// No helper is installed yet: the sheet collects confirmation and account
  /// credentials once, sets up the helper, scans, and removes in one step.
  @State private var needsAccountFirst = false
  /// The person switched the helper off; the account first turns it back on.
  @State private var reenablingHelper = false
  /// True when the helper setup step already verified the typed credentials
  /// during this sheet session, so a fallback review does not ask for them again.
  @State private var accountVerifiedForSession = false
  /// Distinguishes helper setup from scanning during the one-step flow.
  @State private var scanningAfterHelperSetup = false
  /// Invalidated when the sheet disappears so a pending helper-setup or
  /// one-step task cannot submit a destructive RPC after teardown.
  @State private var sheetActive = true
  @State private var activeTask: Task<Void, Never>?
  @State private var contentHeight: CGFloat = 0
  @State private var footerHeight: CGFloat = 0
  @State private var measuredHeightCap: CGFloat?
  private var fixedHeightCap: CGFloat?
  private var preloaded = false
  private var showsAccountFieldsOverride: Bool?
  private var onControlFrame: ((String, CGRect) -> Void)?
  #if DEBUG
    @State private var scenario = RemovalPreviewScenario.success
  #endif

  init(
    isSimulation: Bool, onBusyChanged: @escaping (Bool) -> Void,
    onClose: @escaping () -> Void, onRequiresReview: @escaping () -> Void,
    simulationScenario: String? = nil
  ) {
    self.isSimulation = isSimulation
    self.simulationScenario = simulationScenario
    #if DEBUG
      if let simulationScenario, let selected = RemovalPreviewScenario(rawValue: simulationScenario)
      {
        _scenario = State(initialValue: selected)
      }
    #endif
    self.onBusyChanged = onBusyChanged
    self.onClose = onClose
    self.onRequiresReview = onRequiresReview
    _measuredHeightCap = State(
      initialValue: NSApp?.mainWindow.flatMap(RemovalSheetLayout.heightCap(for:)))
  }

  #if DEBUG
    init(
      previewScenario: RemovalPreviewScenario, heightCap: CGFloat?,
      showsAccountFields: Bool = false, removing: Bool = false,
      needsAccountFirst: Bool = false,
      onControlFrame: ((String, CGRect) -> Void)? = nil
    ) {
      self.init(
        isSimulation: !showsAccountFields && !needsAccountFirst,
        onBusyChanged: { _ in }, onClose: {}, onRequiresReview: {})
      if needsAccountFirst {
        _needsAccountFirst = State(initialValue: true)
        _message = State(initialValue: PlainLanguage.removalCredentialsFirst)
      } else {
        let (ticket, message) = previewScenario.previewTicket
        _scenario = State(initialValue: previewScenario)
        _ticket = State(initialValue: ticket)
        _message = State(initialValue: message)
      }
      _submitted = State(initialValue: removing)
      _busy = State(initialValue: removing)
      fixedHeightCap = heightCap
      preloaded = true
      showsAccountFieldsOverride = showsAccountFields
      self.onControlFrame = onControlFrame
    }
  #endif

  /// Missing/outdated helper: confirm and authenticate in one single sheet
  /// instead of prompting for credentials first and again after scanning.
  private var isOneStepRemoval: Bool {
    needsAccountFirst && !reenablingHelper && ticket == nil && !submitted && !isSimulation
  }

  private var isReenablingHelper: Bool {
    needsAccountFirst && reenablingHelper && ticket == nil && !submitted && !isSimulation
  }

  private var confirmationPhraseTarget: String? {
    if let ticket, !submitted { return ticket.confirmation }
    if isOneStepRemoval { return OmarchyRemovalTicket.confirmation }
    return nil
  }

  private var canRemove: Bool {
    ticket != nil && !busy && !submitted && phrase == ticket?.confirmation
      && (isSimulation || (!username.isEmpty && !password.isEmpty))
  }

  private var canRemoveOneStep: Bool {
    isOneStepRemoval && !busy && phrase == OmarchyRemovalTicket.confirmation
      && !username.isEmpty && !password.isEmpty
  }

  var body: some View {
    VStack(spacing: 0) {
      ScrollView(.vertical) {
        scrollingContent
          .onGeometryChange(for: CGFloat.self) {
            $0.size.height
          } action: {
            contentHeight = $0
          }
      }
      .contentMargins(.bottom, bodyScrolls ? 18 : 0, for: .scrollContent)
      .frame(height: bodyHeight)
      .scrollBounceBehavior(.basedOnSize)
      footer
        .onGeometryChange(for: CGFloat.self) {
          $0.size.height
        } action: {
          footerHeight = $0
        }
        .overlay(alignment: .top) { if bodyScrolls { Divider() } }
    }
    .frame(width: 340)
    .coordinateSpace(.named(RemovalSheetLayout.coordinateSpace))
    .omarchyTypography()
    .foregroundStyle(OmarchyTheme.text)
    .background(OmarchyTheme.window)
    .background {
      if fixedHeightCap == nil {
        RemovalSheetHeightCapReader { measuredHeightCap = $0 }
      }
    }
    .interactiveDismissDisabled(busy)
    .task { if !preloaded { await prepare() } }
    .onAppear { sheetActive = true }
    .onDisappear {
      sheetActive = false
      activeTask?.cancel()
      activeTask = nil
      password = ""
      accountVerifiedForSession = false
    }
    .onChange(of: busy) { _, value in onBusyChanged(value) }
    .onChange(of: simulationScenario) { _, value in
      #if DEBUG
        if !busy, let value, let selected = RemovalPreviewScenario(rawValue: value) {
          scenario = selected
          Task { await prepare() }
        }
      #endif
    }
  }

  private var heightCap: CGFloat {
    fixedHeightCap ?? measuredHeightCap ?? RemovalSheetLayout.fallbackHeightCap()
  }

  private var bodyHeight: CGFloat {
    RemovalSheetLayout.bodyHeight(
      content: contentHeight, footer: footerHeight, cap: heightCap)
  }

  private var bodyScrolls: Bool { contentHeight > bodyHeight + 0.5 }

  private static let fieldLeadingInset: CGFloat = -3

  private var scrollingContent: some View {
    VStack(alignment: .leading, spacing: Space.m + Space.xxs) {
      VStack(alignment: .leading, spacing: Space.m) {
        Text(heading)
          .font(OmarchyTheme.sheetTitle)
          .foregroundStyle(OmarchyTheme.text)

        // While the sheet is busy, only the spinner line says what's happening.
        if busy {
          EmptyView()
        } else if reenablingHelper && needsAccountFirst {
          // The same caution callout as the authorize sheet, so a switched-off
          // helper is not mistaken for the ordinary first-time account step.
          CautionCallout(text: message, systemImage: "switch.2")
            .accessibilityIdentifier("removal-message")
        } else {
          Text(message)
            .font(OmarchyTheme.detail)
            .foregroundStyle(OmarchyTheme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .accessibilityIdentifier("removal-message")
            .reportsFrame("removal-message", to: onControlFrame)
        }
      }
      if let ticket, !submitted {
        ForEach(ticket.notes, id: \.self) { note in
          Text(note)
            .font(OmarchyTheme.detail)
            .foregroundStyle(OmarchyTheme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
        }
        Text(
          ticket.kind == .freeSpace
            ? "Your macOS files stay as they are. This can’t be undone."
            : "Your macOS files stay as they are. Removal can’t be undone."
        )
        .font(OmarchyTheme.detail)
        .foregroundStyle(OmarchyTheme.text)
        .fixedSize(horizontal: false, vertical: true)
      } else if isOneStepRemoval, !busy {
        Text("Your macOS files stay as they are. Removal can’t be undone.")
          .font(OmarchyTheme.detail)
          .foregroundStyle(OmarchyTheme.text)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, Space.l + Space.xs)
    .padding(.top, Space.xl)
  }

  private var showsAccountFieldsForTicket: Bool {
    guard ticket != nil, !submitted else { return false }
    if let showsAccountFieldsOverride { return showsAccountFieldsOverride }
    return !isSimulation && !accountVerifiedForSession
  }

  private var footer: some View {
    let hasForm = isReenablingHelper || isOneStepRemoval || (ticket != nil && !submitted)
    let showsClose = submitted || (ticket == nil && !isOneStepRemoval)
    return VStack(alignment: .leading, spacing: hasForm ? Space.xl + Space.s : Space.xl) {
      if hasForm {
        VStack(alignment: .leading, spacing: Space.xl) {
          if isReenablingHelper {
            accountFields
          }
          if let targetPhrase = confirmationPhraseTarget {
            VStack(alignment: .leading, spacing: Space.s + Space.xxs) {
              VStack(alignment: .leading, spacing: Space.xs) {
                Text("Type this to confirm:")
                  .font(OmarchyTheme.caption.weight(.medium))
                  .foregroundStyle(OmarchyTheme.secondaryText)
                Text(targetPhrase)
                  .font(OmarchyTheme.detail.weight(.semibold))
                  .foregroundStyle(OmarchyTheme.text)
                  .textSelection(.enabled)
                  .fixedSize(horizontal: false, vertical: true)
              }
              TextField(targetPhrase, text: $phrase)
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .autocorrectionDisabled()
                .disabled(busy)
                .focused($phraseFocused)
                .accessibilityLabel("Confirmation phrase")
                .accessibilityIdentifier("removal-confirmation")
                .reportsFrame("removal-confirmation", to: onControlFrame)
                .padding(.leading, Self.fieldLeadingInset)
                .padding(.trailing, 1)
            }
          }
          if isOneStepRemoval || showsAccountFieldsForTicket {
            accountFields
          }
        }
      }
      if busy {
        HStack(spacing: Space.s) {
          NativeSpinner().controlSize(.small)
          Text(progressText)
            .font(OmarchyTheme.detail)
        }
        .foregroundStyle(OmarchyTheme.secondaryText)
        .reportsFrame("removal-progress", to: onControlFrame)
      }
      HStack(spacing: Space.s) {
        Spacer(minLength: 0)
        Button(showsClose ? "Close" : "Cancel") {
          password = ""
          accountVerifiedForSession = false
          onClose()
        }
        .omarchySecondaryButton(size: .large)
        .keyboardShortcut(.cancelAction)
        .focusEffectDisabled()
        .disabled(busy)
        if isReenablingHelper {
          Button(PlainLanguage.openLoginItems) {
            NSWorkspace.shared.open(PlainLanguage.loginItemsSettingsURL)
          }
          .omarchySecondaryButton(size: .large)
          .focusEffectDisabled()
          Button(continueTitle) {
            activeTask?.cancel()
            activeTask = Task { await setUpHelperThenScan() }
          }
          .omarchyPrimaryButton(size: .large)
          .keyboardShortcut(.defaultAction)
          .disabled(busy || username.isEmpty || password.isEmpty)
        }
        if isOneStepRemoval {
          Button("Remove Omarchy", role: .destructive) {
            activeTask?.cancel()
            activeTask = Task { await oneStepRemove() }
          }
          .omarchyDangerButton(size: .large)
          .disabled(!canRemoveOneStep)
          .accessibilityIdentifier("remove-omarchy")
          .reportsFrame("remove-omarchy", to: onControlFrame)
        }
        if let ticket, !submitted {
          if ticket.kind == .freeSpace {
            Button("Return Space") {
              activeTask?.cancel()
              activeTask = Task { await remove() }
            }
            .omarchyPrimaryButton(size: .large)
            .disabled(!canRemove)
            .accessibilityIdentifier("remove-omarchy")
            .reportsFrame("remove-omarchy", to: onControlFrame)
          } else {
            Button("Remove Omarchy", role: .destructive) {
              activeTask?.cancel()
              activeTask = Task { await remove() }
            }
            .omarchyDangerButton(size: .large)
            .disabled(!canRemove)
            .accessibilityIdentifier("remove-omarchy")
            .reportsFrame("remove-omarchy", to: onControlFrame)
          }
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, Space.l + Space.xs)
    .padding(.top, bodyScrolls ? Space.l + Space.xs : (hasForm ? Space.xl + Space.s : Space.xl))
    .padding(.bottom, Space.xl)
    .onChange(of: ticket?.id) { _, id in
      if id != nil { phraseFocused = true }
    }
    .onChange(of: isOneStepRemoval) { _, active in
      if active { phraseFocused = true }
    }
  }

  private var continueTitle: String {
    reenablingHelper ? PlainLanguage.removalTurnOnAndContinue : PlainLanguage.removalContinue
  }

  private var progressText: String {
    if submitted { return "Keep your Mac on until removal finishes." }
    if scanningAfterHelperSetup { return "Looking for Omarchy…" }
    return needsAccountFirst ? "Setting up the removal service…" : "Looking for Omarchy…"
  }

  private var accountFields: some View {
    VStack(alignment: .leading, spacing: Space.l + Space.xs) {
      FormField(
        label: "macOS administrator account",
        labelSpacing: Space.s,
        fieldLeadingInset: Self.fieldLeadingInset
      ) {
        TextField("", text: isSimulation ? .constant("simulation") : $username)
          .textFieldStyle(.roundedBorder)
          .textContentType(.username)
          .accessibilityLabel("Account name")
          .autocorrectionDisabled()
          .disabled(isSimulation || busy)
          .reportsFrame("removal-account", to: onControlFrame)
      }
      FormField(
        label: PlainLanguage.authorizePasswordLabel,
        labelSpacing: Space.s,
        fieldLeadingInset: Self.fieldLeadingInset
      ) {
        SecureField("", text: isSimulation ? .constant("simulation-only") : $password)
          .textFieldStyle(.roundedBorder)
          .textContentType(.password)
          .accessibilityLabel(PlainLanguage.authorizePasswordLabel)
          .privacySensitive()
          .disabled(isSimulation || busy)
      }
    }
  }

  private var heading: String {
    Self.heading(
      freeSpace: ticket?.kind == .freeSpace, removing: submitted && busy, completed: completed)
  }

  nonisolated static func heading(freeSpace: Bool, removing: Bool, completed: Bool) -> String {
    if completed { return freeSpace ? "Space returned" : "Omarchy removed" }
    if removing { return freeSpace ? "Returning free space" : "Removing Omarchy" }
    return freeSpace ? "Return free space" : "Remove Omarchy"
  }

  /// - Parameter keepingAccount: true right after the helper was set up with
  ///   the typed account, which then also approves the removal.
  @MainActor private func prepare(keepingAccount: Bool = false) async {
    guard !busy else { return }
    busy = true
    defer { busy = false }
    ticket = nil
    phrase = ""
    if !keepingAccount {
      password = ""
      accountVerifiedForSession = false
    }
    scanningAfterHelperSetup = false
    submitted = false
    completed = false
    message = "Checking for an existing Omarchy installation…"
    #if DEBUG
      if isSimulation {
        try? await Task.sleep(for: .milliseconds(350))
        if scenario == .none || scenario == .ambiguous || scenario == .helperUnavailable {
          message = scenario.message
        } else {
          (ticket, message) = scenario.previewTicket
        }
        return
      }
    #endif
    if !keepingAccount {
      // Check helper/resize activity BEFORE probing XPC so a live helper that
      // cannot confirm inactivity is never unloaded and a stopped older helper
      // is not woken before credentialed replacement.
      let precheck = await removalStartPrecheck()
      switch precheck {
      case .busy:
        message = PlainLanguage.removalServiceBusy
        return
      case .helperWorkUnknown:
        message = PlainLanguage.removalWorkStateUnknown
        return
      case .incompatibleHelperService:
        message = PlainLanguage.removalIncompatibleHelperService
        return
      case .resizeStatusUnknown:
        message = PlainLanguage.removalResizeStatusUnknown
        return
      case .stoppedOutdatedHelperNeedsCredentials:
        if InstallerHelperSetup.canInstall {
          needsAccountFirst = true
          message = PlainLanguage.removalCredentialsFirst
        } else {
          message = PlainLanguage.removalServiceMissing
        }
        return
      case .proceedToProbe:
        break
      }
      // No model is refused by name; removal recognises an installation by
      // its own records on any Mac the installer could have installed.
      switch RemovalHelperStart(helper: await InstallerHelperSetup.probeDisplay()) {
      case .busy:
        message = PlainLanguage.removalServiceBusy
        return
      case .scan:
        break
      case .credentialsFirst:
        needsAccountFirst = true
        message = PlainLanguage.removalCredentialsFirst
        return
      case .switchedOff:
        needsAccountFirst = true
        reenablingHelper = true
        message = PlainLanguage.removalSwitchedOff
        return
      case .unavailable:
        message = PlainLanguage.removalServiceMissing
        return
      }
    }
    guard
      RemovalSheetStartGate.canSendRemovalRPC(canInstall: InstallerHelperSetup.canInstall)
    else {
      password = ""
      message = PlainLanguage.removalServiceMismatch
      return
    }
    do {
      let submitter = try InstallerHelperSetup.removalSubmitter()
      let reply = try await submitter.removal()
      guard sheetActive, !Task.isCancelled else {
        password = ""
        accountVerifiedForSession = false
        return
      }
      client = submitter
      ticket = reply.ticket
      message = reply.message
    } catch EngineXPCSubmissionError.invalidCodeSigningRequirement {
      message = PlainLanguage.removalServiceMismatch
    } catch EngineXPCSubmissionError.peerCodeSigningMismatch {
      message = PlainLanguage.removalRunningServiceMismatch
    } catch {
      message =
        InstallerHelperSetup.canInstall
        ? PlainLanguage.removalServiceNotResponding : PlainLanguage.removalServiceMissing
    }
    guard sheetActive, !Task.isCancelled else {
      password = ""
      accountVerifiedForSession = false
      return
    }
    // Nothing to confirm, or credentials were cleared during teardown, so
    // nothing for the typed password to approve.
    if ticket == nil || password.isEmpty {
      password = ""
      accountVerifiedForSession = false
    } else if keepingAccount {
      accountVerifiedForSession = true
    }
  }

  /// Sets up the helper, scans, and removes immediately when the scanned ticket
  /// matches the standard Omarchy installation already confirmed on this sheet.
  /// Non-standard outcomes (no installation, free/trapped space, older non-Omarchy
  /// installations, or extra caution notes) pause for explicit review without
  /// asking for the administrator password again.
  @MainActor private func oneStepRemove() async {
    guard !preloaded, canRemoveOneStep else { return }
    let authorization: MachineOwnerAuthorization
    do {
      authorization = try MachineOwnerAuthorization(
        username: username, password: Data(password.utf8))
    } catch {
      password = ""
      accountVerifiedForSession = false
      message = "Enter a valid macOS administrator account and password."
      return
    }
    let confirmedPhrase = phrase
    busy = true
    scanningAfterHelperSetup = false
    defer {
      busy = false
      scanningAfterHelperSetup = false
      activeTask = nil
    }
    message = "Setting up the removal service…"
    switch await removalStartPrecheck() {
    case .proceedToProbe, .stoppedOutdatedHelperNeedsCredentials:
      break
    case .busy:
      password = ""
      accountVerifiedForSession = false
      message = PlainLanguage.removalServiceBusy
      return
    case .helperWorkUnknown:
      password = ""
      accountVerifiedForSession = false
      message = PlainLanguage.removalWorkStateUnknown
      return
    case .incompatibleHelperService:
      password = ""
      accountVerifiedForSession = false
      needsAccountFirst = false
      reenablingHelper = false
      message = PlainLanguage.removalIncompatibleHelperService
      return
    case .resizeStatusUnknown:
      password = ""
      accountVerifiedForSession = false
      message = PlainLanguage.removalResizeStatusUnknown
      return
    }
    guard sheetActive, !Task.isCancelled else {
      password = ""
      accountVerifiedForSession = false
      return
    }
    do {
      try await InstallerHelperSetup.ensure(authorization, reenablingSwitchedOff: false)
    } catch {
      password = ""
      accountVerifiedForSession = false
      if error as? InstallerHelperSetupError == .switchedOff {
        reenablingHelper = true
        message = PlainLanguage.removalSwitchedOff
      } else {
        if error as? InstallerHelperSetupError == .incompatibleInstalledHelper {
          needsAccountFirst = false
          reenablingHelper = false
        }
        message = PlainLanguage.removalHelperSetupMessage(for: error)
      }
      return
    }
    guard sheetActive, !Task.isCancelled else {
      password = ""
      accountVerifiedForSession = false
      return
    }
    guard
      RemovalSheetStartGate.canSendRemovalRPC(canInstall: InstallerHelperSetup.canInstall)
    else {
      password = ""
      accountVerifiedForSession = false
      needsAccountFirst = false
      reenablingHelper = false
      message = PlainLanguage.removalServiceMismatch
      return
    }
    scanningAfterHelperSetup = true
    message = "Checking for an existing Omarchy installation…"
    let submitter: AuthenticatedEngineXPCSubmitter
    let reply: OmarchyRemovalReply
    do {
      submitter = try InstallerHelperSetup.removalSubmitter()
      reply = try await submitter.removal()
    } catch EngineXPCSubmissionError.invalidCodeSigningRequirement {
      password = ""
      accountVerifiedForSession = false
      needsAccountFirst = false
      message = PlainLanguage.removalServiceMismatch
      return
    } catch EngineXPCSubmissionError.peerCodeSigningMismatch {
      password = ""
      accountVerifiedForSession = false
      needsAccountFirst = false
      message = PlainLanguage.removalRunningServiceMismatch
      return
    } catch {
      password = ""
      accountVerifiedForSession = false
      needsAccountFirst = false
      message =
        InstallerHelperSetup.canInstall
        ? PlainLanguage.removalServiceNotResponding : PlainLanguage.removalServiceMissing
      return
    }
    guard sheetActive, !Task.isCancelled else {
      password = ""
      accountVerifiedForSession = false
      return
    }
    client = submitter
    needsAccountFirst = false
    reenablingHelper = false
    guard let scannedTicket = reply.ticket else {
      password = ""
      accountVerifiedForSession = false
      message = reply.message
      return
    }
    ticket = scannedTicket
    message = reply.message
    guard RemovalOneStepPolicy.canExecuteDirectly(ticket: scannedTicket),
      confirmedPhrase == scannedTicket.confirmation
    else {
      // Non-standard target (free/trapped space, older non-Omarchy install, or
      // extra notes): require fresh phrase confirmation of the exact summary,
      // keeping the already-verified credentials so the person isn't prompted twice.
      phrase = ""
      accountVerifiedForSession = true
      return
    }
    password = ""
    accountVerifiedForSession = false
    submitted = true
    await executeRemoval(
      ticket: scannedTicket, confirmation: confirmedPhrase, authorization: authorization,
      submitter: submitter)
  }

  /// Sets the helper up with the typed account, then scans as usual (used when
  /// re-enabling a helper that was switched off in Login Items).
  @MainActor private func setUpHelperThenScan() async {
    guard !preloaded, needsAccountFirst, !busy else { return }
    let authorization: MachineOwnerAuthorization
    do {
      authorization = try MachineOwnerAuthorization(
        username: username, password: Data(password.utf8))
    } catch {
      password = ""
      accountVerifiedForSession = false
      message = "Enter a valid macOS administrator account and password."
      return
    }
    busy = true
    defer { activeTask = nil }
    message = "Setting up the removal service…"
    switch await removalStartPrecheck() {
    case .proceedToProbe, .stoppedOutdatedHelperNeedsCredentials:
      break
    case .busy:
      busy = false
      password = ""
      accountVerifiedForSession = false
      message = PlainLanguage.removalServiceBusy
      return
    case .helperWorkUnknown:
      busy = false
      password = ""
      accountVerifiedForSession = false
      message = PlainLanguage.removalWorkStateUnknown
      return
    case .incompatibleHelperService:
      busy = false
      password = ""
      accountVerifiedForSession = false
      needsAccountFirst = false
      reenablingHelper = false
      message = PlainLanguage.removalIncompatibleHelperService
      return
    case .resizeStatusUnknown:
      busy = false
      password = ""
      accountVerifiedForSession = false
      message = PlainLanguage.removalResizeStatusUnknown
      return
    }
    guard sheetActive, !Task.isCancelled else {
      busy = false
      password = ""
      accountVerifiedForSession = false
      return
    }
    do {
      try await InstallerHelperSetup.ensure(
        authorization, reenablingSwitchedOff: reenablingHelper)
    } catch {
      busy = false
      password = ""
      accountVerifiedForSession = false
      if error as? InstallerHelperSetupError == .incompatibleInstalledHelper {
        needsAccountFirst = false
        reenablingHelper = false
      }
      message = PlainLanguage.removalHelperSetupMessage(for: error)
      return
    }
    guard sheetActive, !Task.isCancelled else {
      busy = false
      password = ""
      accountVerifiedForSession = false
      return
    }
    guard
      RemovalSheetStartGate.canSendRemovalRPC(canInstall: InstallerHelperSetup.canInstall)
    else {
      busy = false
      password = ""
      accountVerifiedForSession = false
      needsAccountFirst = false
      reenablingHelper = false
      message = PlainLanguage.removalServiceMismatch
      return
    }
    busy = false
    needsAccountFirst = false
    reenablingHelper = false
    await prepare(keepingAccount: true)
  }

  private func removalStartPrecheck() async -> RemovalSheetPrecheckOutcome {
    let helperObservation = await StartupHelperWorkProbe(
      submitter: InstallerHelperSetup.submitter
    ).observeDetailed()
    let resizeState = await Task.detached(priority: .userInitiated) {
      ActiveAPFSResizeDetector().detect()
    }.value
    return RemovalSheetStartGate.evaluate(
      helperObservation: helperObservation,
      resizeState: resizeState,
      canInstall: InstallerHelperSetup.canInstall
    )
  }

  @MainActor private func remove() async {
    guard canRemove, let ticket else { return }
    let authorization: MachineOwnerAuthorization?
    do {
      authorization =
        isSimulation
        ? nil : try MachineOwnerAuthorization(username: username, password: Data(password.utf8))
    } catch {
      password = ""
      accountVerifiedForSession = false
      message = "Enter a valid macOS administrator account and password."
      return
    }
    let confirmedPhrase = phrase
    password = ""
    accountVerifiedForSession = false
    busy = true
    submitted = true
    defer {
      busy = false
      activeTask = nil
    }
    #if DEBUG
      if isSimulation {
        try? await Task.sleep(for: .seconds(2))
        if scenario == .disconnected {
          connectionLost()
          return
        }
        completed = [.success, .asahi, .freeSpace, .startupDisk].contains(scenario)
        if [.interrupted, .reclaimFailed, .disconnected].contains(scenario) { onRequiresReview() }
        message = scenario.message
        return
      }
    #endif
    guard let client else {
      submitted = false
      message = PlainLanguage.removalNotStarted
      return
    }
    await executeRemoval(
      ticket: ticket, confirmation: confirmedPhrase, authorization: authorization,
      submitter: client)
  }

  @MainActor private func executeRemoval(
    ticket: OmarchyRemovalTicket, confirmation: String,
    authorization: MachineOwnerAuthorization?, submitter: AuthenticatedEngineXPCSubmitter
  ) async {
    guard sheetActive, !Task.isCancelled else {
      submitted = false
      accountVerifiedForSession = false
      return
    }
    guard
      RemovalSheetStartGate.canSendRemovalRPC(canInstall: InstallerHelperSetup.canInstall)
    else {
      submitted = false
      accountVerifiedForSession = false
      message = PlainLanguage.removalServiceMismatch
      return
    }
    do {
      let reply = try await submitter.removal(
        ticket: ticket, confirmation: confirmation, authorization: authorization)
      completed = reply.completed
      if reply.requiresReview { onRequiresReview() }
      message = reply.message
    } catch EngineXPCSubmissionError.peerCodeSigningMismatch {
      // Rejected by XPC code-signing requirement before removal started.
      submitted = false
      accountVerifiedForSession = false
      message = PlainLanguage.removalRunningServiceMismatch
    } catch EngineXPCSubmissionError.notSubmitted {
      // Never sent, so nothing started and nothing needs review.
      submitted = false
      accountVerifiedForSession = false
      message = PlainLanguage.removalNotStarted
    } catch {
      let helperRetired = await RemovalOutcomeProbe.helperRetired()
      let helperStays = RemovalOutcomeProbe.helperStaysAfterRemoval(
        appCanInstallHelper: InstallerHelperSetup.declared)
      // A helper that stays is asked: only its records show the removal
      // completed and set aside the earlier installation's journals.
      let keptHelper =
        helperRetired
        ? nil
        : await RemovalOutcomeProbe.finalization {
          await submitter.removalFinalization(ticket: ticket.id)
        }
      // Skip diskutil when the helper explicitly reports .busy — a stalled
      // storage daemon can block diskutil and would confirm nothing anyway.
      let macOSBytes: UInt64? =
        keptHelper == .busy ? nil : await RemovalOutcomeProbe.macOSContainerBytes()
      let outcome = RemovalConnectionLoss(
        helperRetired: helperRetired, helperStays: helperStays, keptHelper: keptHelper,
        macOSContainerBytes: macOSBytes,
        macOSBytesAfter: ticket.macOSBytesAfter, reclaimBytes: ticket.reclaimBytes)
      switch outcome {
      case .completed:
        completed = true
        message = PlainLanguage.removalCompletedWithoutReply(
          freeSpace: ticket.kind == .freeSpace, serviceStays: !helperRetired)
      case .spaceReclaimedUnconfirmed:
        onRequiresReview()
        message = PlainLanguage.removalSpaceBackUnconfirmed(
          freeSpace: ticket.kind == .freeSpace, finalization: keptHelper)
      case .unknown:
        connectionLost()
      }
    }
  }

  private func connectionLost() {
    onRequiresReview()
    message =
      "The connection to the removal service was lost. Removal may still be running. Don’t restart removal or turn off this Mac. Check the removal record before continuing."
  }
}

enum RemovalSheetLayout {
  static let coordinateSpace = "removal-sheet"
  static let screenMargin: CGFloat = 16
  static let minimumHeightCap: CGFloat = 360

  /// A sheet hangs from just below its parent window's title bar, so it can
  /// only grow down to the bottom of the parent screen's visible frame.
  static func heightCap(
    parentFrame: CGRect, titleBarHeight: CGFloat, visibleFrame: CGRect
  ) -> CGFloat {
    let available =
      min(parentFrame.maxY - titleBarHeight, visibleFrame.maxY) - visibleFrame.minY - screenMargin
    return min(max(available, minimumHeightCap), visibleFrame.height).rounded(.down)
  }

  static func bodyHeight(content: CGFloat, footer: CGFloat, cap: CGFloat) -> CGFloat {
    max(min(content, cap - footer), 0)
  }

  @MainActor static func fallbackHeightCap() -> CGFloat {
    guard let visibleFrame = NSScreen.main?.visibleFrame else { return .greatestFiniteMagnitude }
    return max(visibleFrame.height - screenMargin, minimumHeightCap)
  }

  @MainActor static func heightCap(for parent: NSWindow) -> CGFloat? {
    guard let screen = parent.screen ?? NSScreen.main else { return nil }
    return heightCap(
      parentFrame: parent.frame,
      titleBarHeight: parent.frame.height - parent.contentLayoutRect.height,
      visibleFrame: screen.visibleFrame)
  }
}

extension View {
  fileprivate func reportsFrame(_ id: String, to report: ((String, CGRect) -> Void)?) -> some View {
    onGeometryChange(for: CGRect.self) {
      $0.frame(in: .named(RemovalSheetLayout.coordinateSpace))
    } action: {
      report?(id, $0)
    }
  }
}

private struct RemovalSheetHeightCapReader: NSViewRepresentable {
  let onChange: (CGFloat) -> Void

  func makeNSView(context: Context) -> ReaderView {
    let view = ReaderView()
    view.onChange = onChange
    return view
  }

  func updateNSView(_ view: ReaderView, context: Context) {
    view.onChange = onChange
  }

  final class ReaderView: NSView {
    var onChange: ((CGFloat) -> Void)?
    private var lastCap: CGFloat?

    // Selector observers are removed automatically when the view is freed.
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      let center = NotificationCenter.default
      center.removeObserver(self)
      guard window != nil else { return }
      for name in [
        NSWindow.didMoveNotification, NSWindow.didResizeNotification,
        NSWindow.didChangeScreenNotification, NSWindow.didBecomeKeyNotification,
        NSApplication.didChangeScreenParametersNotification,
      ] {
        center.addObserver(self, selector: #selector(changed(_:)), name: name, object: nil)
      }
      DispatchQueue.main.async { [weak self] in self?.update() }
    }

    @objc private func changed(_ note: Notification) {
      guard let changed = note.object as? NSWindow else { return update() }
      if changed === window || changed === window?.sheetParent { update() }
    }

    private func update() {
      guard let parent = window?.sheetParent ?? NSApp?.mainWindow, parent !== window,
        let cap = RemovalSheetLayout.heightCap(for: parent), cap != lastCap
      else { return }
      lastCap = cap
      onChange?(cap)
    }
  }
}

#if DEBUG
  enum RemovalPreviewScenario: String, CaseIterable {
    case success = "Complete removal"
    case asahi = "Older omarchy-mac installation"
    case startupDisk = "Starts up from Omarchy"
    case startupFailed = "Startup disk not changed"
    case freeSpace = "Free space only"
    case trappedSpace = "Trapped resize space"
    case none = "No installation"
    case ambiguous = "Unfamiliar or partial layout"
    case helperUnavailable = "Helper unavailable"
    case credentials = "Incorrect password"
    case changed = "Disk changed since confirmation"
    case interrupted = "Deletion interrupted"
    case reclaimFailed = "macOS resize failed"
    case disconnected = "Connection lost"

    /// Each preview is one consistent disk: members sit between macOS and
    /// Recovery, so macOS after removal is macOS plus everything removed.
    /// `success` is the M1 Pro lab Mac's converged install (2026-09-28).
    var previewTicket: (OmarchyRemovalTicket, String) {
      func kept(macOS: UInt64, after: UInt64, recovery: String) -> [OmarchyRemovalItem] {
        [
          OmarchyRemovalItem(
            title: "macOS “Macintosh HD”",
            detail: "disk0s2 · grows to \(String(format: "%.1f GB", Double(after) / 1e9))",
            bytes: macOS),
          OmarchyRemovalItem(
            title: "Apple system container", detail: "disk0s1", bytes: 524_288_000),
          OmarchyRemovalItem(title: "Apple Recovery", detail: recovery, bytes: 5_368_664_064),
        ]
      }
      func ticket(
        kind: OmarchyRemovalKind = .installation, macOS: UInt64, deletions: [OmarchyRemovalItem],
        free: UInt64 = 0, recovery: String, notes: [String] = [],
        startupDisk: OmarchyRemovalItem? = nil
      ) -> OmarchyRemovalTicket {
        let reclaim = deletions.reduce(free) { $0 + $1.bytes }
        return OmarchyRemovalTicket(
          id: UUID(), kind: kind, reclaimBytes: reclaim, macOSBytesAfter: macOS + reclaim,
          deletions: deletions,
          kept: kept(macOS: macOS, after: macOS + reclaim, recovery: recovery),
          notes: notes, startupDisk: startupDisk)
      }
      switch self {
      case .freeSpace:
        return (
          ticket(
            kind: .freeSpace, macOS: 461_600_000_000, deletions: [], free: 32_800_505_856,
            recovery: "disk0s6",
            notes: [
              "macOS takes all the unallocated space directly after it, whatever put it there."
            ]),
          "No installation was found, but 32.8 GB directly after macOS is unallocated. macOS can take it back. Nothing will be deleted."
        )
      case .trappedSpace:
        return (
          ticket(
            kind: .freeSpace, macOS: 842_663_104_512, deletions: [], free: 151_999_479_808,
            recovery: "disk0s3",
            notes: [
              "macOS reclaims the trapped space inside its partition in two resize steps without deleting any files."
            ]),
          "No installation was found, but 152.0 GB inside your macOS partition is trapped from an interrupted resize (container 842.7 GB inside a 994.7 GB partition). macOS can reclaim it in two steps. Nothing will be deleted."
        )
      case .asahi:
        return (
          ticket(
            macOS: 461_600_000_000,
            deletions: [
              OmarchyRemovalItem(
                title: "Startup container “Arch Linux ARM”", detail: "disk0s3 · APFS",
                bytes: 2_499_805_184),
              OmarchyRemovalItem(
                title: "EFI partition “EFI - ARCH”", detail: "disk0s4", bytes: 524_288_000),
              OmarchyRemovalItem(
                title: "Linux partition", detail: "disk0s5", bytes: 29_776_412_672),
            ], recovery: "disk0s6"),
          "The Arch Linux ARM installation was found. Removing it deletes it permanently and reallocates the space back to macOS."
        )
      default:
        let startsUpFromOmarchy = [.startupDisk, .startupFailed].contains(self)
        return (
          ticket(
            macOS: 678_662_672_384,
            deletions: [
              OmarchyRemovalItem(
                title: "Startup container “Omarchy”", detail: "disk0s3 · APFS",
                bytes: 2_499_805_184),
              OmarchyRemovalItem(
                title: "EFI partition “EFI - OMARC”", detail: "disk0s4", bytes: 524_288_000),
              OmarchyRemovalItem(title: "Linux partition", detail: "disk0s5", bytes: 2_147_483_648),
              OmarchyRemovalItem(
                title: "Linux partition", detail: "disk0s6", bytes: 310_828_335_104),
            ], recovery: "disk0s7",
            startupDisk: startsUpFromOmarchy
              ? OmarchyRemovalItem(
                title: "Set macOS “Macintosh HD” as the startup disk",
                detail: "Your Mac starts up from “Omarchy” now", bytes: 0) : nil),
          startsUpFromOmarchy
            ? "The Omarchy installation was found. Removing it first sets macOS as the startup disk, then deletes it permanently and reallocates the space back to macOS."
            : "The Omarchy installation was found. Removing it deletes it permanently and reallocates the space back to macOS."
        )
      }
    }

    var message: String {
      switch self {
      case .success:
        "“Omarchy” and its data have been removed. The freed space is now part of macOS."
      case .asahi:
        "“Arch Linux ARM” and its data have been removed. The freed space is now part of macOS."
      case .freeSpace: "The free space is now part of macOS."
      case .trappedSpace: "The trapped space has been returned to macOS."
      case .startupDisk:
        "“Omarchy” and its data have been removed. The freed space is now part of macOS."
      case .startupFailed:
        "macOS didn’t set “Macintosh HD” as the startup disk. It reported: “Failed to authenticate owner”. Nothing was deleted."
      case .none:
        "No Omarchy installation, or other installation made with the Asahi installer, was found, and there’s no unallocated space after macOS. Nothing was changed."
      case .ambiguous:
        "Found disk0s4 (EFI partition, “EFI - ARCH”, 524.3 MB); disk0s5 (Linux partition, 29.8 GB) without the startup container every installation made with the Asahi installer has. This looks like a partly removed installation, which needs a manual review. Nothing was changed."
      case .helperUnavailable:
        PlainLanguage.removalServiceNotResponding
      case .credentials:
        "The macOS account or password was not accepted. No disk changes were made."
      case .changed:
        "The disk layout changed since you reviewed it. No disk changes were made. Close this window and review removal again."
      case .interrupted:
        "Removal stopped, and some Omarchy data may already be deleted. Don’t start removal again; the removal record was kept for recovery."
      case .reclaimFailed:
        "Omarchy was removed, but the installer couldn’t confirm its space went back to macOS. The space may still be unallocated. Don’t start removal again; the removal record was kept for recovery."
      case .disconnected:
        "The connection to the removal service was lost. Removal may still be running. Don’t restart removal or turn off this Mac. Check the removal record before continuing."
      }
    }
  }
#endif
