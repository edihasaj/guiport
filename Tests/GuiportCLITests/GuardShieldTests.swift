#if os(macOS)
import AppKit
import XCTest

@testable import GuiportMacAdapter

final class GuardShieldTests: XCTestCase {
    /// Behind a solid window macOS stops redrawing apps, and a stream of them
    /// delivered one frame. The cover must still hide everything.
    @MainActor
    func testTheCoverHidesEverythingButLetsAppsRedraw() throws {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let window = GuardShield().makeWindow(for: screen)
        XCTAssertFalse(window.isVisible, "tests must not cover the screen")
        XCTAssertFalse(window.isOpaque)
        XCTAssertLessThan(window.alphaValue, 1)
        XCTAssertEqual(window.backgroundColor.alphaComponent, 1)
        // White behind the cover changes a shade by less than half a step, also
        // with 12 bits per colour.
        XCTAssertLessThan((1 - window.alphaValue) * 4095, 0.5)
        XCTAssertEqual(window.frame, screen.frame)
    }
}
#endif
