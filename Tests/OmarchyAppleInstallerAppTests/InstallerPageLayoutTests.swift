#if os(macOS)
  import AppKit
  import OmarchyAppleInstallerTrustCore
  import OmarchyInstallerUXCore
  import RecoveryAccountCore
  import SwiftUI
  import XCTest
  @testable import OmarchyAppleInstallerApp

  @MainActor
  final class InstallerPageLayoutTests: XCTestCase {
    func testColumnMetricsMatchStableWindowMinimum() {
      let requiredWidth =
        InstallerPageMetrics.columnWidth + InstallerPageMetrics.columnMargin * 2
      XCTAssertGreaterThan(700, requiredWidth)
      XCTAssertEqual(OmarchyTheme.cardRadius, 12)
      XCTAssertEqual(OmarchyTheme.controlRadius, 8)
    }

    func testPageLayoutKeepsHeaderAndFooterPinnedAcrossContentHeights() throws {
      let short = try hostLayout(contentAlignment: .center, rowCount: 1)
      defer { short.window.close() }
      let tall = try hostLayout(contentAlignment: .top, rowCount: 30)
      defer { tall.window.close() }

      XCTAssertEqual(short.header.minY, tall.header.minY, accuracy: 1)
      XCTAssertEqual(short.header.maxY, tall.header.maxY, accuracy: 1)
      XCTAssertEqual(short.footer.minY, tall.footer.minY, accuracy: 1)
      XCTAssertEqual(short.footer.maxY, tall.footer.maxY, accuracy: 1)
    }

    func testCenteredContentSitsEquidistantBetweenHeaderAndFooter() throws {
      let window = NSWindow(
        contentRect: CGRect(x: 0, y: 0, width: 760, height: 500),
        styleMask: [.titled, .fullSizeContentView],
        backing: .buffered,
        defer: false
      )
      window.titlebarAppearsTransparent = true
      window.titleVisibility = .hidden
      window.isReleasedWhenClosed = false
      defer { window.close() }
      var headerFrame: CGRect?
      var contentFrame: CGRect?
      var footerFrame: CGRect?
      let view = NSHostingView(
        rootView: InstallerPageLayout(
          contentAlignment: .center,
          footerAlignment: .trailing
        ) {
          VStack(spacing: Space.s + Space.xxs) {
            OmarchyWordmark()
              .frame(maxWidth: 396, maxHeight: 93)
            HStack(spacing: Space.s + Space.xxs) {
              Text("SIMULATED MAC · 464 GB FREE · 230 GB FOR OMARCHY")
                .font(OmarchyTheme.eyebrow)
              StatusBadge(text: "Supported", kind: .ok)
              StatusBadge(text: "Edge", kind: .ok)
            }
          }
          .onGeometryChange(for: CGRect.self) {
            $0.frame(in: .named("page"))
          } action: {
            headerFrame = $0
          }
        } content: {
          VStack(alignment: .leading, spacing: Space.s) {
            Text("Finish setup")
              .font(OmarchyTheme.heading)
              .padding(.bottom, Space.xs)
            ForEach(
              PlainLanguage.recoverySteps(for: [
                "enterOneTrueRecovery", "authenticateMachineOwner",
              ])
            ) { step in
              RecoveryStepRow(step: step)
            }
          }
          .onGeometryChange(for: CGRect.self) {
            $0.frame(in: .named("page"))
          } action: {
            contentFrame = $0
          }
        } actions: {
          Button("Shut down") {}
            .omarchyPrimaryButton()
            .onGeometryChange(for: CGRect.self) {
              $0.frame(in: .named("page"))
            } action: {
              footerFrame = $0
            }
        }
        .frame(width: 760, height: 500)
        .ignoresSafeArea(.container, edges: .top)
        .coordinateSpace(.named("page"))
      )
      window.contentView = view
      for _ in 0..<15 {
        view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        if headerFrame != nil, contentFrame != nil, footerFrame != nil { break }
      }
      let header = try XCTUnwrap(headerFrame)
      let content = try XCTUnwrap(contentFrame)
      let footer = try XCTUnwrap(footerFrame)
      let gapAbove = content.minY - header.maxY
      let gapBelow = footer.minY - content.maxY
      XCTAssertEqual(
        gapAbove, gapBelow, accuracy: 2,
        "header=\(header) content=\(content) footer=\(footer) gapAbove=\(gapAbove) gapBelow=\(gapBelow)"
      )
    }

    func testDiskSizePromptRendersWithValidation() {
      var input = DiskSizeInput()
      input.begin(bytes: 137_438_953_472, minimum: 80_000_000_000, maximum: 700_000_000_000)
      let host = NSHostingView(
        rootView: DiskSizePrompt(
          input: .constant(input),
          minimumBytes: 80_000_000_000,
          maximumBytes: 700_000_000_000,
          onApply: {},
          onCancel: {}
        )
      )
      host.layoutSubtreeIfNeeded()
      XCTAssertEqual(host.fittingSize.width, 320, accuracy: 1)
      XCTAssertGreaterThan(host.fittingSize.height, 120)
    }

    func testExistingInstallPanelOmitsInlineNoteWhenRecoveryAccountWasSkipped() async {
      let target = RecoveryAccountTarget(
        volumeName: "Omarchy",
        systemUUID: "11111111-1111-4111-8111-111111111111",
        dataUUID: "22222222-2222-4222-8222-222222222222",
        groupUUID: "33333333-3333-4333-8333-333333333333",
        prebootUUID: "44444444-4444-4444-8444-444444444444")

      let skipped = InstallerSession(
        environment: MockExistingInstallEnvironment(
          accountReply: RecoveryAccountReply(
            ticket: "skipped-ticket", target: target, accountDeferred: true)))
      await skipped.inspect()
      XCTAssertTrue(skipped.recoveryAccountDeferred)
      XCTAssertFalse(skipped.recoveryAccountStarted)
      XCTAssertTrue(skipped.canSetUpRecoveryAccount)
      XCTAssertNil(OnePageInstallerView.existingInstallRecoveryNote(for: skipped))

      let startedRecord = RecoveryAccountRecord(
        target: target, username: "omarchy-owner",
        generatedUID: "55555555-5555-4555-8555-555555555555", phase: "awaiting-ownership")
      let started = InstallerSession(
        environment: MockExistingInstallEnvironment(
          accountReply: RecoveryAccountReply(
            ticket: "started-ticket", target: target, record: startedRecord,
            accountDeferred: true)))
      await started.inspect()
      XCTAssertTrue(started.recoveryAccountDeferred)
      XCTAssertTrue(started.recoveryAccountStarted)
      XCTAssertEqual(
        OnePageInstallerView.existingInstallRecoveryNote(for: started),
        PlainLanguage.recoveryAccountStartedNote)
    }

    private func hostLayout(
      contentAlignment: Alignment,
      rowCount: Int
    ) throws -> (window: NSWindow, header: CGRect, footer: CGRect) {
      let window = NSWindow(
        contentRect: CGRect(x: 0, y: 0, width: 760, height: 460),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
      )
      window.isReleasedWhenClosed = false
      var headerFrame: CGRect?
      var footerFrame: CGRect?
      let view = NSHostingView(
        rootView: InstallerPageLayout(
          contentAlignment: contentAlignment,
          footerAlignment: .trailing
        ) {
          Text("Header")
            .onGeometryChange(for: CGRect.self) {
              $0.frame(in: .named("page"))
            } action: {
              headerFrame = $0
            }
        } content: {
          VStack(spacing: Space.m) {
            ForEach(0..<rowCount, id: \.self) { index in
              Text("Row \(index)")
            }
          }
        } actions: {
          Button("Continue") {}
            .omarchyPrimaryButton()
            .onGeometryChange(for: CGRect.self) {
              $0.frame(in: .named("page"))
            } action: {
              footerFrame = $0
            }
        }
        .frame(width: 760, height: 460)
        .coordinateSpace(.named("page"))
      )
      window.contentView = view
      for _ in 0..<10 {
        view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        if headerFrame != nil, footerFrame != nil { break }
      }
      return (
        window,
        try XCTUnwrap(headerFrame, "Header was not laid out"),
        try XCTUnwrap(footerFrame, "Footer was not laid out")
      )
    }
  }

  private final class MockExistingInstallEnvironment: InstallerEnvironment, @unchecked Sendable {
    private let accountReply: RecoveryAccountReply

    init(accountReply: RecoveryAccountReply) {
      self.accountReply = accountReply
    }

    var installationBlocked: Bool { false }
    var engineSupported: Bool { true }
    var hasApprovedPlan: Bool { false }
    var helperStatus: HelperDisplay { HelperDisplay(status: .current, canInstall: true) }
    var payloadPrefetchState: PayloadPrefetchState { .idle }

    func inspectRecoveryAccount() async throws -> RecoveryAccountReply? { accountReply }

    func inspect() async throws -> HostDisplay {
      HostDisplay(
        chipAndSpace: "Apple M2 · 133 GB free",
        supported: true,
        existingInstalls: [
          ExistingInstallDisplay(sourceIdentifier: "disk0s3", sizeDescription: "89 GB")
        ])
    }

    func preparePlan(
      omarchyBytes: UInt64?,
      progress: @escaping @Sendable (AssetProgressUpdate) -> Void
    ) async throws -> PlanPreparationDisplay {
      .existingInstallChoice([
        ExistingInstallDisplay(sourceIdentifier: "disk0s3", sizeDescription: "89 GB")
      ])
    }

    func approve() throws {}
    func discardApproval() {}
    func refreshHelperStatus() -> HelperDisplay {
      HelperDisplay(status: .current, canInstall: true)
    }
    func probeHelperStatus() async -> HelperDisplay {
      HelperDisplay(status: .current, canInstall: true)
    }
    func ensureHelper(
      _ authorization: MachineOwnerAuthorization, reenablingSwitchedOff: Bool
    ) async throws {}
    func execute(
      operation: InstallOperationKind,
      authorization: MachineOwnerAuthorization,
      encryptLinuxDisk: Bool,
      journal: @escaping @Sendable (Data) -> Void
    ) async throws -> CompletionDisplay {
      fatalError("execute should not be called for an existing installation")
    }
    func prefetchPayload(
      progress: @escaping @Sendable (PayloadPrefetchState) -> Void
    ) async throws {}
    func waitUntilPayloadVerified() async throws {}
    func cancelPayloadPrefetch() {}
    func restartPayloadPrefetch() {}
    func channelAvailability() async -> [ReleaseChannel: ReleaseChannelAvailability] { [:] }
  }
#endif
