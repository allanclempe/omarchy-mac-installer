#if os(macOS)
  import AppKit
  import SwiftUI
  import XCTest
  @testable import OmarchyAppleInstallerApp

  final class RemovalSheetLayoutTests: XCTestCase {
    struct Placement {
      let name: String
      let visibleFrame: CGRect
      let window: CGRect

      var cap: CGFloat {
        RemovalSheetLayout.heightCap(
          parentFrame: window, titleBarHeight: 28, visibleFrame: visibleFrame)
      }
    }

    // 900 and 800 point tall windows filling the visible frame, and the
    // installer's default 780x600 window centred on a 14" MacBook Pro.
    static let placements = [
      Placement(
        name: "14in", visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 900),
        window: CGRect(x: 0, y: 0, width: 1512, height: 900)),
      Placement(
        name: "13in", visibleFrame: CGRect(x: 0, y: 0, width: 1470, height: 800),
        window: CGRect(x: 0, y: 0, width: 1470, height: 800)),
      Placement(
        name: "14in-centred", visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945),
        window: CGRect(x: 366, y: 172.5, width: 780, height: 600)),
    ]

    func testCapReachesFromBelowTheTitleBarToTheBottomOfTheVisibleFrame() {
      let expected: [CGFloat] = [856, 756, 728]
      XCTAssertEqual(Self.placements.map(\.cap), expected)
    }

    func testCapFollowsAWindowPlacedLowerOnTheScreen() {
      let visibleFrame = CGRect(x: 0, y: 0, width: 1512, height: 945)
      let window = CGRect(x: 300, y: 100, width: 780, height: 600)
      XCTAssertEqual(
        RemovalSheetLayout.heightCap(
          parentFrame: window, titleBarHeight: 28, visibleFrame: visibleFrame),
        700 - 28 - 16)
    }

    func testCapUsesTheParentScreensOrigin() {
      let visibleFrame = CGRect(x: 1512, y: -300, width: 1920, height: 1050)
      let window = CGRect(x: 1600, y: 200, width: 780, height: 500)
      XCTAssertEqual(
        RemovalSheetLayout.heightCap(
          parentFrame: window, titleBarHeight: 28, visibleFrame: visibleFrame),
        700 - 28 - -300 - 16)
    }

    func testCapNeverExceedsTheVisibleFrameOrDropsBelowTheMinimum() {
      let visibleFrame = CGRect(x: 0, y: 0, width: 1512, height: 945)
      let aboveScreen = CGRect(x: 0, y: 500, width: 780, height: 900)
      XCTAssertEqual(
        RemovalSheetLayout.heightCap(
          parentFrame: aboveScreen, titleBarHeight: 0, visibleFrame: visibleFrame),
        945 - 16)
      let nearBottom = CGRect(x: 0, y: 0, width: 780, height: 200)
      XCTAssertEqual(
        RemovalSheetLayout.heightCap(
          parentFrame: nearBottom, titleBarHeight: 28, visibleFrame: visibleFrame),
        RemovalSheetLayout.minimumHeightCap)
      let tinyScreen = CGRect(x: 0, y: 0, width: 800, height: 300)
      XCTAssertEqual(
        RemovalSheetLayout.heightCap(
          parentFrame: tinyScreen, titleBarHeight: 28, visibleFrame: tinyScreen), 300)
    }

    func testHeadingSaysRemovingWhileRemovalRuns() {
      XCTAssertEqual(
        OmarchyRemovalSheet.heading(freeSpace: false, removing: false, completed: false),
        "Remove Omarchy")
      XCTAssertEqual(
        OmarchyRemovalSheet.heading(freeSpace: false, removing: true, completed: false),
        "Removing Omarchy")
      XCTAssertEqual(
        OmarchyRemovalSheet.heading(freeSpace: false, removing: false, completed: true),
        "Omarchy removed")
      XCTAssertEqual(
        OmarchyRemovalSheet.heading(freeSpace: true, removing: true, completed: false),
        "Returning free space")
      XCTAssertEqual(
        OmarchyRemovalSheet.heading(freeSpace: true, removing: false, completed: false),
        "Return free space")
    }

    func testBodyTakesItsContentHeightUntilTheFooterReachesTheCap() {
      XCTAssertEqual(RemovalSheetLayout.bodyHeight(content: 300, footer: 200, cap: 756), 300)
      XCTAssertEqual(RemovalSheetLayout.bodyHeight(content: 900, footer: 200, cap: 756), 556)
      XCTAssertEqual(RemovalSheetLayout.bodyHeight(content: 900, footer: 800, cap: 756), 0)
    }
  }

  #if DEBUG
    @MainActor
    final class RemovalSheetRenderingTests: XCTestCase {
      @MainActor private final class Hosted {
        let window = NSWindow(
          contentRect: CGRect(x: 0, y: 0, width: 520, height: 200), styleMask: [.borderless],
          backing: .buffered, defer: false)
        var view: NSView?
        var controls: [String: CGRect] = [:]
        var size: CGSize { view?.fittingSize ?? .zero }
      }

      private func host(
        _ scenario: RemovalPreviewScenario, cap: CGFloat, showsAccountFields: Bool = false,
        removing: Bool = false, needsAccountFirst: Bool = false
      ) -> Hosted {
        let hosted = Hosted()
        hosted.window.isReleasedWhenClosed = false
        hosted.window.appearance = NSAppearance(named: .aqua)
        let view = NSHostingView(
          rootView: OmarchyRemovalSheet(
            previewScenario: scenario, heightCap: cap, showsAccountFields: showsAccountFields,
            removing: removing, needsAccountFirst: needsAccountFirst,
            onControlFrame: { [weak hosted] id, frame in hosted?.controls[id] = frame }
          )
          .environment(\.colorScheme, .light))
        hosted.view = view
        hosted.window.contentView = view
        var previous = CGSize.zero
        for _ in 0..<20 {
          view.layoutSubtreeIfNeeded()
          RunLoop.main.run(until: Date().addingTimeInterval(0.02))
          let size = view.fittingSize
          hosted.window.setContentSize(size)
          view.layoutSubtreeIfNeeded()
          if size == previous { break }
          previous = size
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        return hosted
      }

      @discardableResult
      private func assertFits(
        _ scenario: RemovalPreviewScenario, cap: CGFloat, name: String, showsAccountFields: Bool,
        file: StaticString = #filePath, line: UInt = #line
      ) throws -> CGSize {
        let hosted = host(scenario, cap: cap, showsAccountFields: showsAccountFields)
        defer { hosted.window.close() }
        let label = "\(scenario) \(name) accountFields=\(showsAccountFields)"
        let size = hosted.size
        XCTAssertGreaterThan(size.height, 160, label, file: file, line: line)
        XCTAssertLessThanOrEqual(size.height, cap, label, file: file, line: line)
        XCTAssertEqual(hosted.view?.frame.size, size, label, file: file, line: line)
        let bounds = CGRect(origin: .zero, size: size)
        for identifier in ["removal-message", "removal-confirmation", "remove-omarchy"] {
          let control = try XCTUnwrap(
            hosted.controls[identifier], "\(label): \(identifier) not laid out", file: file,
            line: line)
          XCTAssertFalse(control.isEmpty, "\(label): \(identifier)", file: file, line: line)
          XCTAssertTrue(
            bounds.contains(control), "\(label): \(identifier) \(control) outside \(bounds)",
            file: file, line: line)
        }
        let messageFrame = try XCTUnwrap(hosted.controls["removal-message"], file: file, line: line)
        let confirmationFrame = try XCTUnwrap(
          hosted.controls["removal-confirmation"], file: file, line: line)
        XCTAssertEqual(
          messageFrame.minX, 20, accuracy: 1, "\(label): message minX", file: file, line: line)
        XCTAssertEqual(
          confirmationFrame.minX, 17, accuracy: 1.5, "\(label): confirmation minX", file: file,
          line: line)
        if showsAccountFields {
          let accountFrame = try XCTUnwrap(
            hosted.controls["removal-account"], "\(label): removal-account not laid out",
            file: file, line: line)
          XCTAssertEqual(
            accountFrame.minX, confirmationFrame.minX, accuracy: 0.5,
            "\(label): account minX matches confirmation", file: file, line: line)
          XCTAssertEqual(
            accountFrame.maxX, confirmationFrame.maxX, accuracy: 0.5,
            "\(label): account maxX matches confirmation", file: file, line: line)
        }
        if scenario != .asahi, !showsAccountFields || scenario == .success {
          let fields = showsAccountFields ? "-account" : ""
          try savePreview(hosted, name: "\(scenario)\(fields)-\(name)")
        }
        return size
      }

      private func savePreview(_ hosted: Hosted, name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["OMARCHY_REMOVAL_PREVIEW_DIR"],
          !directory.isEmpty, let view = hosted.view
        else { return }
        let representation = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: representation)
        let data = try XCTUnwrap(representation.representation(using: .png, properties: [:]))
        let url = URL(fileURLWithPath: directory).appendingPathComponent("removal-\(name).png")
        try FileManager.default.createDirectory(
          at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
      }

      func testRemovalSheetFitsA14InchAnd13InchScreen() throws {
        for scenario in [
          RemovalPreviewScenario.success, .asahi, .freeSpace, .trappedSpace, .startupDisk,
        ] {
          for placement in RemovalSheetLayoutTests.placements {
            for showsAccountFields in [false, true] {
              try assertFits(
                scenario, cap: placement.cap, name: placement.name,
                showsAccountFields: showsAccountFields)
            }
          }
        }
      }

      func testOneStepRemovalSheetShowsConfirmationAndAccountFieldsTogether() throws {
        for placement in RemovalSheetLayoutTests.placements {
          let hosted = host(
            .success, cap: placement.cap, showsAccountFields: true, needsAccountFirst: true)
          defer { hosted.window.close() }
          let size = hosted.size
          XCTAssertGreaterThan(size.height, 160, placement.name)
          XCTAssertLessThanOrEqual(size.height, placement.cap, placement.name)
          let bounds = CGRect(origin: .zero, size: size)
          for identifier in [
            "removal-message", "removal-confirmation", "removal-account", "remove-omarchy",
          ] {
            let control = try XCTUnwrap(
              hosted.controls[identifier], "\(placement.name): \(identifier)")
            XCTAssertFalse(control.isEmpty, "\(placement.name): \(identifier)")
            XCTAssertTrue(
              bounds.contains(control), "\(placement.name): \(identifier) outside \(bounds)")
          }
        }
      }

      func testRemovingShowsOnlyTheHeadingAndTheSpinnerLine() throws {
        for scenario in [
          RemovalPreviewScenario.success, .startupDisk, .freeSpace, .trappedSpace,
        ] {
          let hosted = host(scenario, cap: 756, showsAccountFields: true, removing: true)
          defer { hosted.window.close() }
          XCTAssertNil(hosted.controls["removal-message"], "\(scenario)")
          let spinner = try XCTUnwrap(hosted.controls["removal-progress"], "\(scenario)")
          XCTAssertFalse(spinner.isEmpty, "\(scenario)")
          try savePreview(hosted, name: "\(scenario)-removing")
        }
      }

      /// The live sheet, with its account fields, is the only one tall enough
      /// to cut short and still check the controls inside it.
      func testSheetScrollsWhenTheCapIsShorterThanItsContent() throws {
        let uncapped = host(.success, cap: .greatestFiniteMagnitude, showsAccountFields: true)
        uncapped.window.close()
        let cap = (uncapped.size.height - 30).rounded(.down)
        let size = try assertFits(.success, cap: cap, name: "scrolled", showsAccountFields: true)
        XCTAssertGreaterThan(size.height, cap - 1)
      }

      /// Without the plan card the sheet is shorter than any cap, which is at
      /// least `minimumHeightCap`, so under a real parent it keeps its own
      /// height. The cap arithmetic is covered by RemovalSheetLayoutTests and
      /// the scroll test above.
      func testSheetKeepsItsOwnHeightBelowItsParentWindow() throws {
        let natural = host(.success, cap: .greatestFiniteMagnitude, showsAccountFields: true)
        natural.window.close()
        let height = natural.size.height
        let screen = try XCTUnwrap(NSScreen.main)
        let visible = screen.visibleFrame
        let parent = NSWindow(
          contentRect: CGRect(x: visible.minX + 40, y: visible.minY + 180, width: 780, height: 400),
          styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false,
          screen: screen)
        parent.titlebarAppearsTransparent = true
        parent.titleVisibility = .hidden
        parent.isReleasedWhenClosed = false
        parent.setFrameTopLeftPoint(CGPoint(x: visible.minX + 40, y: visible.minY + 700))
        parent.orderFront(nil)
        defer { parent.close() }
        let cap = try XCTUnwrap(RemovalSheetLayout.heightCap(for: parent))
        XCTAssertLessThan(cap, 700)
        let expected = min(height, cap)
        let view = NSHostingView(
          rootView: OmarchyRemovalSheet(
            previewScenario: .success, heightCap: nil, showsAccountFields: true))
        let sheet = NSWindow(
          contentRect: CGRect(x: 0, y: 0, width: 340, height: 200), styleMask: [.titled],
          backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        sheet.contentView = view
        parent.beginSheet(sheet)
        defer { parent.endSheet(sheet) }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
          RunLoop.main.run(until: Date().addingTimeInterval(0.05))
          if abs(view.fittingSize.height - expected) <= 1 { break }
        }
        XCTAssertIdentical(sheet.sheetParent, parent)
        XCTAssertEqual(view.fittingSize.height, expected, accuracy: 1)
        XCTAssertLessThanOrEqual(view.fittingSize.height, cap)
        XCTAssertGreaterThanOrEqual(sheet.frame.minY, visible.minY)
        XCTAssertLessThanOrEqual(sheet.frame.maxY, parent.frame.maxY)
      }
    }
  #endif
#endif
