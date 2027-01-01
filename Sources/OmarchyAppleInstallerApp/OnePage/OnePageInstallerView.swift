import AppKit
import OmarchyAppleInstallerTrustCore
import OmarchyInstallerUXCore
import SwiftUI

/// Version 2 of the installer: one page. A pinned masthead, a centered or
/// scrollable content column, and a pinned bottom action bar. The trust chain
/// and the session are untouched; only the presentation is smoothed and native.
struct OnePageInstallerView: View {
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var session: InstallerSession
  @State private var showsRecoveryRetryConfirmation = false
  /// The last host seen, so the header stays on the page through the phases
  /// that no longer carry it.
  @State private var host: HostDisplay?
  /// The size the owner chose for Omarchy, kept through installation so the
  /// header names it instead of the most Omarchy could take.
  @State private var chosenOmarchyBytes: UInt64?
  @State private var relaunchResizeState: ResizeActivityMonitor.WatchedResizeState?
  /// Set while the native Recovery handoff is prepared before shutdown, and
  /// what to tell the owner if that or the shutdown request fails.
  @State private var preparingShutdown = false
  @State private var shutdownFailure: String?
  /// Which channel this Mac reads. Owned by the scene so the banner always
  /// names the channel the next preparation will actually fetch; `nil` when
  /// the bundle has no release descriptor to fetch from.
  let channel: ReleaseChannel?
  let onChannelAvailability: (Bool) -> Void
  let onSessionAvailable: (InstallerSession) -> Void

  init(
    environment: any InstallerEnvironment,
    channel: ReleaseChannel?,
    onChannelAvailability: @escaping (Bool) -> Void = { _ in },
    onSessionAvailable: @escaping (InstallerSession) -> Void = { _ in }
  ) {
    _session = State(
      initialValue: InstallerSession(
        environment: environment,
        allowsEncryption: InstallerBuildProfile.current.allowsEncryption
      ))
    self.channel = channel
    self.onChannelAvailability = onChannelAvailability
    self.onSessionAvailable = onSessionAvailable
  }

  var body: some View {
    InstallerPageLayout(
      contentAlignment: pageContentAlignment,
      footerAlignment: footerAlignment
    ) {
      masthead
    } content: {
      VStack(alignment: .leading, spacing: Space.m) { stage }
        .id(phaseTransitionID)
        .transition(.opacity)
        .animation(phaseAnimation, value: phaseTransitionID)
    } actions: {
      HStack(spacing: Space.s + Space.xxs) { actions }
        .id(phaseTransitionID)
        .transition(.opacity)
        .animation(phaseAnimation, value: phaseTransitionID)
    }
    .foregroundStyle(OmarchyTheme.text)
    .background(OmarchyTheme.window)
    .onChange(of: session.canChangeChannel, initial: true) { _, available in
      onChannelAvailability(available)
    }
    .task(id: channel) {
      onSessionAvailable(session)
      // Switching channel cancels any in-flight download and starts fresh.
      await recheck()
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active {
        session.refreshHelperStatus()
      }
    }
    .onChange(of: session.phase, initial: true) { _, phase in
      remember(phase)
      // One page has no "everything is ready" stop: go straight to the plan.
      if case .planPrepared = phase {
        session.continueToPlanReview()
      }
    }
    .sheet(isPresented: credentialSheetBinding) {
      if let context = session.credentialSheet.context {
        CredentialSheet(
          context: context,
          isSimulation: session.isSimulation,
          approvedSize: approvedSize,
          onCancel: { session.dismissCredentials() },
          onSubmit: { authorization in
            Task { await session.submit(authorization) }
          },
          onCheckHelper: { await session.checkWhetherHelperIsSwitchedOff() }
        )
      }
    }
    .sheet(isPresented: $showsRecoveryRetryConfirmation) {
      ConfirmationSheet(
        title: PlainLanguage.recoveryRetryConfirmationTitle,
        message: PlainLanguage.recoveryRetryConfirmationBody,
        action: PlainLanguage.recoveryRetryConfirmationAction,
        onConfirm: {
          showsRecoveryRetryConfirmation = false
          session.presentRecoveryRetryCredentials()
        },
        onCancel: { showsRecoveryRetryConfirmation = false }
      )
    }
  }

  private var phaseAnimation: Animation? {
    reduceMotion ? nil : .easeInOut(duration: 0.2)
  }

  private var phaseTransitionID: String {
    switch session.phase {
    case .inspecting: "inspecting"
    case .unsupported: "unsupported"
    case .welcome: "welcome"
    case .existingInstallRefused: "existing:\(pendingRecoveryHandoff != nil)"
    case .preparingPlan: "preparing"
    case .planPrepared: "planPrepared"
    case .planReview: "planReview"
    case .awaitingInstall: "awaitingInstall"
    case .installing: "installing"
    case .awaitingRecovery: "awaitingRecovery"
    case .done: "done"
    case .failed: "failed"
    }
  }

  private var footerAlignment: Alignment {
    if case .installing = session.phase { .leading } else { .trailing }
  }

  private var pageContentAlignment: Alignment {
    Self.pageContentAlignment(
      for: session.phase,
      hasPendingRecoveryHandoff: pendingRecoveryHandoff != nil
    )
  }

  static func pageContentAlignment(
    for phase: InstallerSessionPhase,
    hasPendingRecoveryHandoff: Bool
  ) -> Alignment {
    switch phase {
    case .failed:
      .top
    case .existingInstallRefused:
      hasPendingRecoveryHandoff ? .top : .center
    case .awaitingRecovery(let handoff):
      handoff.steps.count > 3 || handoff.warning != nil ? .top : .center
    default:
      .center
    }
  }

  // MARK: Header — this Mac in one line

  /// Inspects the Mac, refreshes channel availability in parallel, and goes
  /// straight into planning + background payload download when ready.
  private func recheck() async {
    await session.inspect()
    let channelRefresh = Task { await session.refreshChannelAvailability() }
    if case .welcome(let seen) = session.phase {
      host = seen
      await session.continueToPlan()
    }
    await channelRefresh.value
  }

  private var masthead: some View {
    VStack(spacing: Space.s + Space.xxs) {
      OmarchyWordmark()
        .frame(maxWidth: 396, maxHeight: 93)
      header
    }
  }

  @ViewBuilder
  private var header: some View {
    if let host = host ?? session.lastHost {
      HStack(spacing: Space.s + Space.xxs) {
        Text(host.header(chosenOmarchyBytes: chosenOmarchyBytes))
          .font(OmarchyTheme.eyebrow)
          .textCase(.uppercase)
          .foregroundStyle(OmarchyTheme.accent)
        if let supported = session.modelSupported {
          StatusBadge(
            text: supported ? PlainLanguage.supportedBadge : PlainLanguage.blockedBadge,
            kind: supported ? .ok : .blocked)
        }
        if let channel {
          StatusBadge(text: PlainLanguage.badge(for: channel), kind: .ok)
        }
      }
      .lineLimit(1)
      .minimumScaleFactor(0.8)
    } else {
      Text(PlainLanguage.inspectingHeadline)
        .font(OmarchyTheme.eyebrow)
        .textCase(.uppercase)
        .foregroundStyle(OmarchyTheme.accent)
    }
  }

  // MARK: The middle of the page

  @ViewBuilder
  private var stage: some View {
    switch session.phase {
    case .inspecting:
      statusPanel(title: PlainLanguage.inspectingSubheadline)

    case .unsupported(let failure):
      let relaunchWork =
        !session.isSimulation && failure.device?.activeWork?.activeResizeStoreIdentifier != nil
        ? failure.device?.activeWork : nil
      let displayedHeadline: String = {
        guard let store = relaunchWork?.activeResizeStoreIdentifier else { return failure.headline }
        switch relaunchResizeState {
        case .finished: return PlainLanguage.relaunchResizeFinishedHeadline(storeIdentifier: store)
        case .unverifiable:
          return PlainLanguage.relaunchResizeUnverifiableHeadline(storeIdentifier: store)
        default: return failure.headline
        }
      }()
      let displayedDetail: String = {
        guard let store = relaunchWork?.activeResizeStoreIdentifier else {
          return failure.plainDetail
        }
        switch relaunchResizeState {
        case .finished: return PlainLanguage.relaunchResizeFinishedGuidance(storeIdentifier: store)
        case .unverifiable:
          return PlainLanguage.relaunchResizeUnverifiableGuidance(storeIdentifier: store)
        default: return failure.plainDetail
        }
      }()
      let displayedRemedy: String? = {
        guard relaunchWork != nil else { return failure.remedy }
        switch relaunchResizeState {
        case .finished, .unverifiable: return nil
        default: return failure.remedy
        }
      }()
      messagePanel(
        headline: displayedHeadline,
        detail: displayedDetail,
        remedy: displayedRemedy,
        technical: failure.technicalDetail,
        isError: false
      )
      if let activeWork = relaunchWork {
        RelaunchResizeMonitorPanel(
          activeWork: activeWork,
          onStateChange: { relaunchResizeState = $0 }
        )
      }

    case .welcome:
      Text(PlainLanguage.checkSubheadline)
        .font(OmarchyTheme.body)
        .foregroundStyle(OmarchyTheme.secondaryText)
        .multilineTextAlignment(.center)
        .frame(maxWidth: 480)
        .frame(maxWidth: .infinity)
        .fixedSize(horizontal: false, vertical: true)

    case .existingInstallRefused(let refusedHost):
      if let handoff = pendingRecoveryHandoff {
        recoveryPanel(handoff)
      } else {
        existingInstallRefusedPanel(for: refusedHost)
      }

    case .preparingPlan(let update), .planPrepared(_, let update):
      DownloadPanel(update: update)

    case .planReview(let plan, let acknowledged):
      VStack(alignment: .leading, spacing: Space.s) {
        DiskSplitPanel(
          plan: plan,
          editable: plan.isResizable,
          isBusy: session.isBusy,
          onSizeChosen: { bytes in
            chosenOmarchyBytes = bytes
            session.setAcknowledged(false)
            Task { await session.replan(omarchyBytes: bytes) }
          },
          onEditingChange: { session.setSizeEditing($0) }
        )
        .id(session.planRevision)
        PrefetchStrip(
          state: session.prefetchState,
          onRetry: session.canRetryPrefetch ? { session.retryPrefetch() } : nil
        )
        if session.allowsEncryption {
          encryptionNote
        } else {
          plainInstallCaution
        }
      }
      if let notice = session.allocationNotice {
        CautionCallout(text: notice)
      }
      acknowledgement(acknowledged, resizesMacOS: plan.fixedMacOSBytes == nil)
        .padding(.top, Space.xs)

    case .awaitingInstall(let plan, let helper, _):
      VStack(alignment: .leading, spacing: Space.s) {
        DiskSplitPanel(plan: plan, editable: false, isBusy: false, onSizeChosen: { _ in })
        PrefetchStrip(
          state: session.prefetchState,
          onRetry: session.canRetryPrefetch ? { session.retryPrefetch() } : nil
        )
        if session.allowsEncryption {
          encryptionNote
        } else {
          plainInstallCaution
        }
      }
      if !helper.isReady {
        helperNote
      }

    case .installing(let progress):
      InstallPanel(progress: progress, isSimulation: session.isSimulation)

    case .awaitingRecovery(let handoff):
      recoveryPanel(handoff)

    case .done(let completion):
      donePanel(completion)

    case .failed(let failure):
      messagePanel(
        headline: failure.headline,
        detail: failure.plainDetail,
        remedy: failure.remedy,
        technical: failure.technicalDetail,
        isError: true
      )
    }
  }

  // MARK: The one row of buttons

  @ViewBuilder
  private var actions: some View {
    switch session.phase {
    case .inspecting, .preparingPlan, .planPrepared:
      EmptyView()

    case .unsupported:
      Button {
        Task { await recheck() }
      } label: {
        footerLabel(PlainLanguage.checkAgain)
      }
      .omarchySecondaryButton()
      .disabled(session.isBusy)

    case .welcome:
      Button {
        Task { await session.continueToPlan() }
      } label: {
        footerLabel(PlainLanguage.checkContinue)
      }
      .omarchyPrimaryButton()
      .disabled(session.isBusy)
      .keyboardShortcut(.defaultAction)

    case .existingInstallRefused:
      if pendingRecoveryHandoff != nil {
        if session.recoveryAccountDeferred {
          Button {
            shutdownFailure = nil
            session.cancelRecoveryAccountSetup()
          } label: {
            footerLabel(PlainLanguage.cancel)
          }
          .omarchySecondaryButton()
          .disabled(preparingShutdown)
          .keyboardShortcut(.cancelAction)
        }
        shutDownButton
      } else {
        Button {
          NSApplication.shared.terminate(nil)
        } label: {
          footerLabel(PlainLanguage.closeInstaller)
        }
        .omarchyPrimaryButton()
        .keyboardShortcut(.defaultAction)
      }

    case .planReview:
      Button {
        // Approve the exact plan and go straight to the password. If the
        // helper is not ready the page stays here and says so.
        session.approve()
        if session.canStartInstallation {
          session.presentInstallCredentials()
        }
      } label: {
        footerLabel(PlainLanguage.planInstall)
      }
      .omarchyPrimaryButton()
      .disabled(session.planInstallHold != nil)
      .keyboardShortcut(.defaultAction)

    case .awaitingInstall:
      Button {
        session.editPlan()
      } label: {
        footerLabel("Change size")
      }
      .omarchySecondaryButton()
      .disabled(!session.canEditPlan)
      Button {
        session.presentInstallCredentials()
      } label: {
        footerLabel(PlainLanguage.planInstall)
      }
      .omarchyPrimaryButton()
      .disabled(!session.canStartInstallation)
      .keyboardShortcut(.defaultAction)

    case .installing:
      Text(PlainLanguage.installWarning)
        .font(OmarchyTheme.detail)
        .foregroundStyle(OmarchyTheme.secondaryText)

    case .awaitingRecovery:
      shutDownButton

    case .done:
      Button {
        NSApplication.shared.terminate(nil)
      } label: {
        footerLabel("Close")
      }
      .omarchySecondaryButton()

    case .failed(let failure):
      if session.canInspect {
        Button {
          Task { await recheck() }
        } label: {
          footerLabel("Check again")
        }
        .omarchySecondaryButton()
      }
      if failure.retryRecoveryAvailable {
        Button {
          showsRecoveryRetryConfirmation = true
        } label: {
          footerLabel(PlainLanguage.retry)
        }
        .omarchyPrimaryButton()
        .disabled(!session.canRetryRecoveryAuthorization)
        .keyboardShortcut(.defaultAction)
      } else if failure.replanAvailable {
        Button {
          Task { await session.replanAfterEngineRefusal() }
        } label: {
          footerLabel(PlainLanguage.replanAction)
        }
        .omarchyPrimaryButton()
        .disabled(session.isBusy)
        .keyboardShortcut(.defaultAction)
      } else if let url = failure.actionURL, let title = failure.actionTitle {
        Button {
          if !session.isSimulation { NSWorkspace.shared.open(url) }
        } label: {
          footerLabel(title)
        }
        .disabled(session.isSimulation)
        .omarchyPrimaryButton()
        .keyboardShortcut(.defaultAction)
      }
    }
  }

  // MARK: Pieces

  private func statusPanel(title: String) -> some View {
    VStack(spacing: Space.l) {
      Text(title)
        .font(OmarchyTheme.title)
        .foregroundStyle(OmarchyTheme.text)
        .multilineTextAlignment(.center)
      NativeSpinner().controlSize(.regular)
    }
    .frame(maxWidth: .infinity)
    .accessibilityElement(children: .combine)
  }

  private func messagePanel(
    headline: String, detail: String, remedy: String?, technical: String?, isError: Bool
  ) -> some View {
    Panel {
      VStack(alignment: .leading, spacing: Space.s) {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
          Image(systemName: isError ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
            .foregroundStyle(isError ? OmarchyTheme.danger : OmarchyTheme.caution)
            .accessibilityHidden(true)
          Text(headline)
            .font(OmarchyTheme.heading)
            .foregroundStyle(OmarchyTheme.text)
        }
        Text(detail)
          .font(OmarchyTheme.body)
          .foregroundStyle(OmarchyTheme.secondaryText)
          .fixedSize(horizontal: false, vertical: true)
        if let remedy {
          Text(remedy)
            .font(OmarchyTheme.body)
            .foregroundStyle(OmarchyTheme.text)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .padding(.top, Space.xxs)
        }
        if let technical {
          DisclosureGroup("Technical details") {
            VStack(alignment: .leading, spacing: Space.s) {
              TechnicalDetailText(text: technical)
              Button("Copy error details") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(technical, forType: .string)
              }
              .omarchySecondaryButton(size: .small)
            }
            .padding(.top, Space.xs)
          }
          .font(OmarchyTheme.detail.weight(.medium))
          .padding(.top, Space.xs)
        }
        if session.hasExecutionStarted {
          CautionCallout(
            text:
              "This installation can’t be started again yet. Review the installation record below, and keep this Mac plugged in."
          )
          .padding(.top, Space.xs)
          if session.canOpenRemoval && !session.canRetryRecoveryAuthorization {
            Text(
              "To start over, choose Installation → Remove Omarchy… to remove what this installation left on the disk, then install again. Retrying without removing it won’t work."
            )
            .font(OmarchyTheme.body)
            .foregroundStyle(OmarchyTheme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
          }
          DisclosureGroup("Last verified steps") {
            VStack(alignment: .leading, spacing: Space.s) {
              if session.journal.feed.isEmpty {
                Text(
                  "No completed disk step was confirmed. Disk changes may still have started."
                )
                .font(OmarchyTheme.detail)
                .foregroundStyle(OmarchyTheme.secondaryText)
              } else {
                TechnicalDetailText(text: session.journal.feed.map(\.text).joined(separator: "\n"))
              }
              Button("Copy installation record") {
                let record =
                  ([headline, detail, technical ?? ""] + session.journal.feed.map(\.text))
                  .joined(separator: "\n")
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(record, forType: .string)
              }
              .omarchySecondaryButton(size: .small)
            }
            .padding(.top, Space.xs)
          }
          .font(OmarchyTheme.detail.weight(.medium))
        }
      }
      .padding(.vertical, Space.xxs)
    }
  }

  private func existingInstallRefusedPanel(for refusedHost: HostDisplay) -> some View {
    Panel {
      Text(PlainLanguage.existingInstallHeadline)
        .font(OmarchyTheme.heading)
        .fixedSize(horizontal: false, vertical: true)
      Text(
        PlainLanguage.existingInstallRemovalGuidance(
          removable: refusedHost.existingInstallRemovable
        )
      )
      .font(OmarchyTheme.body)
      .foregroundStyle(OmarchyTheme.secondaryText)
      .fixedSize(horizontal: false, vertical: true)
      if let note = Self.existingInstallRecoveryNote(for: session) {
        Label(note, systemImage: "info.circle")
          .omarchyHelpText()
          .fixedSize(horizontal: false, vertical: true)
          .padding(.top, Space.xs)
      }
    }
  }

  static func existingInstallRecoveryNote(for session: InstallerSession) -> String? {
    session.recoveryAccountStarted ? PlainLanguage.recoveryAccountStartedNote : nil
  }

  /// The tick and its text. Both are inert while a re-plan runs so a tick
  /// cannot land between the drag and the new plan.
  private func acknowledgement(_ acknowledged: Bool, resizesMacOS: Bool) -> some View {
    let text = PlainLanguage.planAcknowledgement(resizesMacOS: resizesMacOS)
    return Toggle(
      isOn: Binding(get: { acknowledged }, set: { session.setAcknowledged($0) })
    ) {
      Text(text)
        .fixedSize(horizontal: false, vertical: true)
    }
    .toggleStyle(.checkbox)
    .controlSize(.regular)
    .font(OmarchyTheme.detail)
    .tint(OmarchyTheme.accent)
    .disabled(session.isBusy || session.isEditingSize)
    .padding(.horizontal, Space.xs)
  }

  /// Every build but the private plain-install test encrypts the Omarchy
  /// disk. There is nothing to choose, only the password to keep safe.
  private var encryptionNote: some View {
    Text(PlainLanguage.encryptionNote)
      .omarchyHelpText()
      .padding(.horizontal, Space.xs)
  }

  /// The private plain-install test build never encrypts; every other build
  /// always does, so there is nothing to choose.
  private var plainInstallCaution: some View {
    CautionCallout(text: "Private M3 test: Linux will be installed without disk encryption.")
  }

  private var helperNote: some View {
    HStack(spacing: Space.s) {
      Image(systemName: "lock.shield")
        .foregroundStyle(OmarchyTheme.caution)
        .accessibilityHidden(true)
      Text(PlainLanguage.helperNotInstalled)
        .omarchyHelpText()
      Spacer(minLength: 0)
    }
    .padding(.horizontal, Space.xs)
  }

  private func recoveryPanel(_ handoff: HandoffDisplay) -> some View {
    VStack(alignment: .leading, spacing: Space.s) {
      Text(handoff.headline)
        .font(OmarchyTheme.heading)
        .padding(.bottom, Space.xs)
      if let warning = handoff.warning {
        CautionCallout(text: warning)
      }
      ForEach(handoff.steps) { step in
        RecoveryStepRow(step: step)
      }
      if let message = shutdownFailure ?? session.shutdownMessage {
        CautionCallout(text: message)
      }
    }
  }

  private func footerLabel(_ title: String) -> some View {
    Text(title)
      .frame(minWidth: 72)
  }

  /// Shuts down straight away: the steps above already say to save work
  /// first, and macOS still asks about unsaved documents. With no
  /// confirmation left, Return doesn't press it; only a click does.
  private var shutDownButton: some View {
    Button {
      shutDown()
    } label: {
      footerLabel(PlainLanguage.recoveryShutDown)
    }
    .omarchyPrimaryButton()
    .disabled(preparingShutdown)
  }

  /// The Recovery steps for an installation that finished but has not been
  /// through Recovery yet, found when the installer is opened again. One that
  /// skipped only the optional recovery account is installed, so it shows its
  /// steps only when the person asks to set that account up.
  private var pendingRecoveryHandoff: HandoffDisplay? {
    guard let target = session.recoveryAccount?.target else { return nil }
    let guide = session.powerButtonGuide
    if session.recoveryAccountDeferred {
      guard session.showsRecoveryAccountSetup else { return nil }
      let resuming = session.recoveryAccountStarted
      return HandoffDisplay(
        headline: resuming
          ? PlainLanguage.recoveryAccountFinishHeadline
          : PlainLanguage.recoveryAccountSetupHeadline,
        steps: PlainLanguage.recoveryAccountSteps(
          volumeName: target.volumeName,
          holdInstruction: guide.holdInstruction,
          resuming: resuming),
        warning: nil)
    }
    return HandoffDisplay(
      headline: "Finish the installation in Recovery",
      steps: PlainLanguage.pendingRecoverySteps(
        volumeName: target.volumeName,
        holdInstruction: guide.holdInstruction),
      warning: "Don’t restart normally yet: unfinished setup can cause a boot loop.")
  }

  /// A live installation prepares the native Recovery handoff before asking
  /// macOS to shut down; the simulation only plays the shutdown.
  private func shutDown() {
    shutdownFailure = nil
    guard !session.isSimulation else {
      session.shutDown()
      return
    }
    preparingShutdown = true
    Task { @MainActor in
      defer { preparingShutdown = false }
      do {
        if !(try await session.prepareRecoveryHandoffAndShutdown()) {
          shutdownFailure =
            "Your Mac couldn’t shut down. Save your work, then choose Apple menu → Shut Down. Keep the setup steps handy."
        }
      } catch {
        shutdownFailure = error.localizedDescription
      }
    }
  }

  private func donePanel(_ completion: CompletionDisplay) -> some View {
    Panel {
      VStack(alignment: .leading, spacing: Space.s) {
        HStack(spacing: Space.s) {
          Image(systemName: "checkmark.circle.fill")
            .font(OmarchyTheme.heading)
            .imageScale(.large)
            .foregroundStyle(OmarchyTheme.success)
          Text(completion.headline)
            .font(OmarchyTheme.heading)
        }
        Text(completion.subheadline)
          .font(OmarchyTheme.body)
          .foregroundStyle(OmarchyTheme.secondaryText)
          .fixedSize(horizontal: false, vertical: true)
        FactGrid(rows: completion.verified, labelWidth: 118)
          .padding(.top, Space.xs)
      }
    }
  }

  // MARK: Plumbing

  private var approvedSize: String? {
    guard case .awaitingInstall(let plan, _, _) = session.phase else { return nil }
    return PlainLanguage.bytes(plan.omarchyBytes)
  }

  private var credentialSheetBinding: Binding<Bool> {
    Binding(
      get: { session.credentialSheet.context != nil },
      set: { presented in
        if !presented {
          session.dismissCredentials()
        }
      }
    )
  }

  private func remember(_ phase: InstallerSessionPhase) {
    switch phase {
    case .welcome(let seen):
      host = seen
      chosenOmarchyBytes = nil
    case .existingInstallRefused(let seen):
      host = seen
      chosenOmarchyBytes = nil
    case .unsupported(let failure):
      host = failure.device
      chosenOmarchyBytes = nil
    case .inspecting:
      host = nil
      chosenOmarchyBytes = nil
    case .planReview(let plan, _) where chosenOmarchyBytes != nil:
      // The engine may round a chosen size; name the size it planned.
      chosenOmarchyBytes = plan.omarchyBytes
    case .awaitingInstall(let plan, _, _):
      chosenOmarchyBytes = plan.omarchyBytes
    default:
      break
    }
  }
}

// MARK: - Prefetch strip

private struct PrefetchStrip: View {
  let state: PayloadPrefetchState
  var onRetry: (() -> Void)?

  var body: some View {
    if showsStrip {
      Panel {
        VStack(alignment: .leading, spacing: Space.xs + Space.xxs) {
          HStack(spacing: Space.xs) {
            if state == .verified {
              Image(systemName: "checkmark.circle.fill")
                .font(OmarchyTheme.detail)
                .foregroundStyle(OmarchyTheme.success)
                .accessibilityHidden(true)
            }
            Text(PlainLanguage.prefetchTitle(for: state))
              .font(OmarchyTheme.detail.weight(.semibold))
            Spacer(minLength: Space.s)
            if let accessory {
              Text(accessory)
                .font(OmarchyTheme.caption)
                .monospacedDigit()
                .foregroundStyle(OmarchyTheme.secondaryText)
            }
          }
          if case .failed(let reason) = state {
            Text(reason)
              .omarchyHelpText()
              .textSelection(.enabled)
            if let onRetry {
              Button(PlainLanguage.prefetchRetry, action: onRetry)
                .omarchySecondaryButton(size: .small)
            }
          } else {
            ProgressTrack(fraction: fraction, controlSize: .small)
          }
        }
      }
    }
  }

  private var showsStrip: Bool {
    switch state {
    case .idle: false
    default: true
    }
  }

  private var fraction: Double? {
    switch state {
    case .downloading(let completed, let total), .paused(let completed, let total):
      total > 0 ? Double(completed) / Double(total) : nil
    case .verifying, .verified:
      1
    default:
      nil
    }
  }

  private var accessory: String? {
    switch state {
    case .downloading(let completed, let total), .paused(let completed, let total):
      total > 0 && completed < total
        ? "\(PlainLanguage.bytes(completed)) of \(PlainLanguage.bytes(total))" : nil
    case .verified:
      "100%"
    default:
      nil
    }
  }
}

// MARK: - The download bar

/// One bar for the OS package download; later stages (engine checks,
/// planning) keep the last position instead of resetting.
private struct DownloadPanel: View {
  let update: AssetProgressUpdate

  @State private var lastCompleted: UInt64 = 0
  @State private var lastTotal: UInt64 = 0

  private var package: AssetProgressRow? {
    update.rows.first { $0.role == "payload" }
  }

  var body: some View {
    VStack(spacing: Space.xl) {
      VStack(spacing: Space.s) {
        Text("Preparing to install")
          .font(OmarchyTheme.title)
        Text(title)
          .font(OmarchyTheme.body)
          .foregroundStyle(OmarchyTheme.secondaryText)
      }
      VStack(spacing: Space.s) {
        ProgressTrack(fraction: fraction)
        HStack {
          if let accessory {
            Text(accessory)
          }
          Spacer()
          if let fraction {
            Text("\(Int(fraction * 100))%").monospacedDigit()
          }
        }
        .font(OmarchyTheme.detail)
        .monospacedDigit()
        .foregroundStyle(OmarchyTheme.secondaryText)
      }
    }
    .frame(maxWidth: 420)
    .frame(maxWidth: .infinity)
    .onChange(of: update, initial: true) { _, _ in
      if let package, package.totalBytes > 0 {
        lastCompleted = package.bytesCompleted
        lastTotal = package.totalBytes
      }
    }
  }

  private var title: String {
    update.stage == .downloading
      ? PlainLanguage.downloadingPackagesTitle
      : PlainLanguage.preparingStageTitle(update.stage)
  }

  private var fraction: Double? {
    if update.stage == .downloading, let package, package.totalBytes > 0 {
      return Double(package.bytesCompleted) / Double(package.totalBytes)
    }
    guard lastTotal > 0 else {
      return nil
    }
    return Double(lastCompleted) / Double(lastTotal)
  }

  private var accessory: String? {
    guard update.stage == .downloading, let package,
      package.totalBytes > 0, package.bytesCompleted < package.totalBytes
    else {
      return nil
    }
    return
      "\(PlainLanguage.bytes(package.bytesCompleted)) of \(PlainLanguage.bytes(package.totalBytes))"
  }
}

// MARK: - The disk split

/// The disk bar with the draggable divider and a native sheet prompt for exact
/// sizing. Letting go on a new whole-GB size re-plans; the chosen size stays on
/// screen until the new plan lands.
private struct DiskSplitPanel: View {
  let plan: PlanDisplay
  let editable: Bool
  let isBusy: Bool
  let onSizeChosen: (UInt64) -> Void
  var onEditingChange: (Bool) -> Void = { _ in }

  @State private var exploredOmarchyGB: Double?
  @State private var sizeInput = DiskSizeInput()
  @State private var showsSizePrompt = false

  var body: some View {
    VStack(alignment: .leading, spacing: Space.s) {
      Panel {
        VStack(alignment: .leading, spacing: Space.s + Space.xxs) {
          HStack(alignment: .bottom, spacing: Space.s) {
            capacity(
              plan.fixedMacOSBytes == nil ? "macOS" : "macOS (kept)",
              bytes: plan.macOSBytes(for: displayedOmarchyBytes),
              highlighted: false
            )
            Spacer(minLength: Space.s)
            capacity("Omarchy", bytes: displayedOmarchyBytes, highlighted: true)
          }
          .overlay(alignment: .center) {
            HStack(spacing: Space.xs) {
              NativeSpinner().controlSize(.small)
              Text(PlainLanguage.replanning)
                .font(OmarchyTheme.caption)
                .foregroundStyle(OmarchyTheme.secondaryText)
            }
            .opacity(isBusy ? 1 : 0)
            .accessibilityHidden(!isBusy)
          }
          DiskBar(
            macOSBytes: plan.macOSBytes(for: displayedOmarchyBytes),
            omarchyBytes: displayedOmarchyBytes,
            unallocatedBytes: plan.unallocatedBytes(for: displayedOmarchyBytes),
            macOSSpaceCaution: plan.macOSSpaceCaution(for: displayedOmarchyBytes),
            onAdjustOmarchyFraction: editable ? { adjust($0) } : nil,
            onCommitOmarchyFraction: editable ? { commit($0) } : nil,
            isFrozen: isBusy || sizeInput.isEditing
          )
          .transaction { $0.animation = nil }
          if plan.fixedMacOSBytes != nil {
            Text(
              "\(PlainLanguage.bytes(plan.unallocatedBytes(for: displayedOmarchyBytes))) remains unallocated. macOS keeps its current size."
            )
            .font(OmarchyTheme.caption)
            .foregroundStyle(OmarchyTheme.secondaryText)
            .lineSpacing(OmarchyTheme.helpLineSpacing)
            .fixedSize(horizontal: false, vertical: true)
          }
        }
      }
      ForEach(plan.spaceCautions(for: displayedOmarchyBytes), id: \.self) { caution in
        CautionCallout(text: caution)
      }
    }
    .sheet(
      isPresented: $showsSizePrompt,
      onDismiss: {
        if sizeInput.isEditing { cancelSize() }
      }
    ) {
      DiskSizePrompt(
        input: $sizeInput,
        minimumBytes: plan.minimumBytes,
        maximumBytes: plan.maximumBytes,
        onApply: applySize,
        onCancel: cancelSize
      )
    }
    .onChange(of: plan.omarchyBytes) { _, _ in
      exploredOmarchyGB = nil
    }
  }

  private func capacity(_ title: String, bytes: UInt64, highlighted: Bool) -> some View {
    VStack(alignment: highlighted ? .trailing : .leading, spacing: Space.xxs) {
      Text(title)
        .font(OmarchyTheme.caption)
        .foregroundStyle(OmarchyTheme.secondaryText)
      HStack(alignment: .center, spacing: Space.s) {
        if highlighted && editable {
          Button(action: beginSizeEdit) {
            Image(systemName: "pencil")
              .font(.system(size: 11, weight: .medium))
          }
          .omarchySecondaryButton(size: .small)
          .disabled(isBusy)
          .accessibilityLabel("Change Omarchy size")
          .help("Change Omarchy size")
        }
        Text(PlainLanguage.bytes(bytes))
          .font(OmarchyTheme.display)
          .monospacedDigit()
          .foregroundStyle(highlighted ? OmarchyTheme.accent : OmarchyTheme.text)
      }
    }
  }

  private var displayedOmarchyBytes: UInt64 {
    guard let exploredOmarchyGB else {
      return plan.omarchyBytes
    }
    return UInt64(exploredOmarchyGB * 1_000_000_000)
  }

  private func beginSizeEdit() {
    guard !isBusy && editable else { return }
    sizeInput.begin(
      bytes: displayedOmarchyBytes, minimum: plan.minimumBytes, maximum: plan.maximumBytes)
    onEditingChange(true)
    showsSizePrompt = true
  }

  private func applySize() {
    guard !isBusy, let chosen = sizeInput.apply() else { return }
    showsSizePrompt = false
    onEditingChange(false)
    if chosen != plan.omarchyBytes { onSizeChosen(chosen) }
  }

  private func cancelSize() {
    sizeInput.cancel()
    showsSizePrompt = false
    onEditingChange(false)
  }

  private func adjust(_ fraction: Double) {
    onEditingChange(true)
    let requested = Double(plan.diskTotalBytes) * min(1, max(0, fraction))
    let chosen = min(Double(plan.maximumBytes), max(Double(plan.minimumBytes), requested))
    exploredOmarchyGB = chosen / 1_000_000_000
  }

  private func commit(_ fraction: Double) {
    adjust(fraction)
    onEditingChange(false)
    let rounded = (Double(displayedOmarchyBytes) / 1_000_000_000).rounded() * 1_000_000_000
    let chosen = min(plan.maximumBytes, max(plan.minimumBytes, UInt64(rounded)))
    if chosen != plan.omarchyBytes {
      onSizeChosen(chosen)
    } else {
      exploredOmarchyGB = nil
    }
  }
}

struct DiskSizePrompt: View {
  @Binding var input: DiskSizeInput
  let minimumBytes: UInt64
  let maximumBytes: UInt64
  let onApply: () -> Void
  let onCancel: () -> Void
  @FocusState private var focused: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: Space.m) {
      Text("Space for Omarchy")
        .font(OmarchyTheme.sheetTitle)
      HStack(spacing: Space.s) {
        TextField("Size", text: $input.text)
          .textFieldStyle(.roundedBorder)
          .font(OmarchyTheme.detail)
          .monospacedDigit()
          .frame(width: 110)
          .focused($focused)
          .autocorrectionDisabled()
          .accessibilityLabel("Omarchy size in gigabytes")
          .onSubmit { if input.requestedBytes != nil { onApply() } }
        Text("GB")
          .font(OmarchyTheme.detail)
          .foregroundStyle(OmarchyTheme.secondaryText)
      }
      Text(
        input.validationMessage
          ?? "Between \(PlainLanguage.bytes(minimumBytes)) and \(PlainLanguage.bytes(maximumBytes))"
      )
      .font(OmarchyTheme.caption)
      .foregroundStyle(
        input.validationMessage == nil ? OmarchyTheme.secondaryText : OmarchyTheme.danger
      )
      .fixedSize(horizontal: false, vertical: true)
      HStack(spacing: Space.s) {
        Spacer()
        Button(PlainLanguage.cancel, action: onCancel)
          .omarchySecondaryButton(size: .large)
          .keyboardShortcut(.cancelAction)
          .focusEffectDisabled()
        Button("Set size", action: onApply)
          .omarchyPrimaryButton(size: .large)
          .disabled(input.requestedBytes == nil)
          .keyboardShortcut(.defaultAction)
      }
    }
    .padding(Space.l + Space.xs)
    .frame(width: 320)
    .omarchyTypography()
    .foregroundStyle(OmarchyTheme.text)
    .background(OmarchyTheme.window)
    .task { focused = true }
  }
}

// MARK: - The install bar

/// The current phase, one estimated bar and the time left. Verified activity
/// stays one click away.
private struct InstallPanel: View {
  let progress: InstallProgressDisplay
  let isSimulation: Bool
  @State private var estimate = InstallationProgressEstimate(
    expectedSeconds: InstallationTimingHistory.expectedSeconds)
  @State private var monitor = ResizeActivityMonitor()
  @State private var shrinkStartedAt: Date?

  var body: some View {
    Panel {
      VStack(alignment: .leading, spacing: Space.s + Space.xxs) {
        HStack(spacing: Space.s) {
          NativeSpinner().controlSize(.small)
          Text(progress.phaseTitle)
            .font(OmarchyTheme.heading)
            .lineLimit(1)
            .truncationMode(.tail)
        }
        TimelineView(.periodic(from: progress.startedAt, by: 1)) { context in
          let elapsed = max(0, context.date.timeIntervalSince(progress.startedAt))
          let shrinkOrigin = progress.shrinkStartedAt ?? shrinkStartedAt ?? progress.startedAt
          let shrinkElapsed = max(0, context.date.timeIntervalSince(shrinkOrigin))
          let throughput = displayedThroughput(at: shrinkElapsed)
          VStack(alignment: .leading, spacing: Space.s) {
            VStack(alignment: .leading, spacing: Space.s) {
              ProgressTrack(
                fraction: estimate.displayedFraction(isShrinkingMacOS: progress.isShrinkingMacOS)
              )
              Group {
                if progress.isShrinkingMacOS {
                  VStack(alignment: .leading, spacing: Space.xs) {
                    HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                      Text(PlainLanguage.elapsedTime(shrinkElapsed))
                        .monospacedDigit()
                      Spacer(minLength: Space.s)
                      DiskActivityReadout(throughputBytesPerSecond: throughput)
                    }
                    Text(PlainLanguage.installShrinkingMacOSGuidance)
                      .fixedSize(horizontal: false, vertical: true)
                  }
                } else if let minutes = estimate.remainingMinutes(
                  elapsed: elapsed, isShrinkingMacOS: false)
                {
                  Text("About \(minutes) min remaining")
                    .monospacedDigit()
                } else {
                  Text("Taking longer than estimated")
                }
              }
              .font(OmarchyTheme.detail)
              .foregroundStyle(OmarchyTheme.secondaryText)
            }
            if progress.isShrinkingMacOS,
              PlainLanguage.shouldShowResizeEscalation(elapsed: shrinkElapsed)
            {
              ResizeExtendedWaitBanner()
            }
          }
          .onChange(of: context.date, initial: true) { _, date in
            updateEstimate(at: date)
          }
        }
        DisclosureGroup("View activity") {
          VStack(alignment: .leading, spacing: Space.xs) {
            ForEach(progress.feed) { line in
              Text(line.text)
                .font(OmarchyTheme.technical)
                .foregroundStyle(OmarchyTheme.secondaryText)
                .textSelection(.enabled)
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.top, Space.xs)
        }
        .font(OmarchyTheme.detail.weight(.medium))
        if progress.degraded {
          CautionCallout(text: PlainLanguage.installDegraded)
        }
      }
      .padding(.vertical, Space.xxs)
    }
    .onChange(of: progress.isShrinkingMacOS, initial: true) { _, shrinking in
      if shrinking {
        if shrinkStartedAt == nil {
          shrinkStartedAt = progress.shrinkStartedAt ?? Date()
        }
        if !isSimulation {
          monitor.start()
        }
      } else {
        shrinkStartedAt = nil
        monitor.stop()
      }
      updateEstimate(at: Date())
    }
    .onChange(of: progress.stageFractions) { _, _ in
      updateEstimate(at: Date())
    }
    .onDisappear {
      monitor.stop()
    }
  }

  private func displayedThroughput(at shrinkElapsed: TimeInterval) -> Double? {
    if let simulated = progress.simulatedShrinkDisplay {
      return simulated.throughput(atElapsed: shrinkElapsed)
    }
    guard !isSimulation else { return nil }
    return monitor.throughputBytesPerSecond
  }

  private func updateEstimate(at date: Date) {
    let shrinkOrigin = progress.shrinkStartedAt ?? shrinkStartedAt
    let shrinkStartedElapsed = shrinkOrigin.map {
      max(0, $0.timeIntervalSince(progress.startedAt))
    }
    estimate.update(
      elapsed: date.timeIntervalSince(progress.startedAt),
      completedStages: progress.stageFractions.filter { $0 >= 1 }.count,
      isShrinkingMacOS: progress.isShrinkingMacOS,
      shrinkStartedElapsed: shrinkStartedElapsed
    )
  }
}

private struct DiskActivityReadout: View {
  let throughputBytesPerSecond: Double?

  var body: some View {
    HStack(spacing: Space.xs + Space.xxs) {
      Circle()
        .fill(indicatorColor)
        .frame(width: 6, height: 6)
        .accessibilityHidden(true)
      Text(PlainLanguage.diskActivitySummary(throughputBytesPerSecond: throughputBytesPerSecond))
        .monospacedDigit()
    }
  }

  private var indicatorColor: Color {
    guard let throughputBytesPerSecond else {
      return OmarchyTheme.secondaryText.opacity(0.55)
    }
    return throughputBytesPerSecond >= 1_000_000 ? OmarchyTheme.success : OmarchyTheme.caution
  }
}

private struct RelaunchResizeMonitorPanel: View {
  let activeWork: ActiveWorkDisplay
  let onStateChange: (ResizeActivityMonitor.WatchedResizeState) -> Void
  @State private var monitor = ResizeActivityMonitor()
  @State private var appearedAt = Date()

  var body: some View {
    let origin = activeWork.activeResizeStartTime ?? appearedAt
    Panel {
      Group {
        switch monitor.watchedResizeState {
        case .finished:
          if let store = activeWork.activeResizeStoreIdentifier {
            Text(PlainLanguage.relaunchResizeFinishedGuidance(storeIdentifier: store))
              .font(OmarchyTheme.detail)
              .foregroundStyle(OmarchyTheme.secondaryText)
              .fixedSize(horizontal: false, vertical: true)
          }
        case .unverifiable:
          if let store = activeWork.activeResizeStoreIdentifier {
            Text(PlainLanguage.relaunchResizeUnverifiableGuidance(storeIdentifier: store))
              .font(OmarchyTheme.detail)
              .foregroundStyle(OmarchyTheme.secondaryText)
              .fixedSize(horizontal: false, vertical: true)
          }
        case .notWatched, .checking, .running:
          TimelineView(.periodic(from: origin, by: 1)) { context in
            let elapsed = max(0, context.date.timeIntervalSince(origin))
            VStack(alignment: .leading, spacing: Space.s) {
              HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                Text(PlainLanguage.elapsedTime(elapsed))
                  .monospacedDigit()
                Spacer(minLength: Space.s)
                DiskActivityReadout(throughputBytesPerSecond: monitor.throughputBytesPerSecond)
              }
              .font(OmarchyTheme.detail)
              .foregroundStyle(OmarchyTheme.secondaryText)
              if monitor.watchedResizeState == .running,
                PlainLanguage.shouldShowResizeEscalation(elapsed: elapsed),
                let store = activeWork.activeResizeStoreIdentifier
              {
                switch activeWork.activeResizeTarget {
                case .bootContainer:
                  ResizeExtendedWaitBanner(
                    guidance: PlainLanguage.bootContainerResizeExtendedWaitGuidance(
                      storeIdentifier: store
                    )
                  )
                case .otherContainer:
                  Text(
                    PlainLanguage.otherContainerResizeExtendedWaitGuidance(storeIdentifier: store)
                  )
                  .font(OmarchyTheme.detail)
                  .foregroundStyle(OmarchyTheme.secondaryText)
                  .fixedSize(horizontal: false, vertical: true)
                case .unknown:
                  Text(
                    PlainLanguage.unknownTargetResizeExtendedWaitGuidance(storeIdentifier: store)
                  )
                  .font(OmarchyTheme.detail)
                  .foregroundStyle(OmarchyTheme.secondaryText)
                  .fixedSize(horizontal: false, vertical: true)
                }
              }
            }
          }
        }
      }
      .padding(.vertical, Space.xxs)
    }
    .onChange(of: monitor.watchedResizeState, initial: true) { _, state in
      onStateChange(state)
    }
    .onAppear {
      monitor.start(
        targetStoreIdentifier: activeWork.activeResizeStoreIdentifier,
        watchedResizePID: activeWork.activeResizePID,
        watchProcess: true
      )
    }
    .onDisappear {
      monitor.stop()
      onStateChange(.notWatched)
    }
  }
}

private struct ResizeExtendedWaitBanner: View {
  var guidance: String = PlainLanguage.resizeExtendedWaitGuidance

  var body: some View {
    VStack(alignment: .leading, spacing: Space.xs) {
      HStack(alignment: .firstTextBaseline, spacing: Space.s) {
        Image(systemName: "exclamationmark.triangle.fill")
          .foregroundStyle(OmarchyTheme.caution)
          .accessibilityHidden(true)
        Text(PlainLanguage.resizeExtendedWaitHeadline)
          .font(OmarchyTheme.caption.weight(.semibold))
          .foregroundStyle(OmarchyTheme.caution)
      }
      Text(guidance)
        .font(OmarchyTheme.caption)
        .foregroundStyle(OmarchyTheme.secondaryText)
        .lineSpacing(OmarchyTheme.helpLineSpacing)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(.horizontal, Space.m)
    .padding(.vertical, Space.s)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: OmarchyTheme.controlRadius, style: .continuous)
        .fill(OmarchyTheme.caution.opacity(0.12))
    )
  }
}
