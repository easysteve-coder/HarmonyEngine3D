import XCTest
import AppKit
import SwiftUI
@testable import HarmonyEngine3D

// MARK: – Tests: Werkzeugfenster unter macOS 12 (R8-UI-2)

final class ToolWindowsTests: XCTestCase {

    func test_mixerWindow_isSingleton_closeHides_reopenSameWindow() throws {
        let tw = ToolWindows()
        tw.content[.mixer] = { close in AnyView(AudioMixerPanel(onClose: close)) }
        tw.show(.mixer)
        let w = try XCTUnwrap(tw.windowForTest(.mixer))
        XCTAssertTrue(w.contentViewController is NSHostingController<AnyView> || w.contentViewController != nil)
        XCTAssertGreaterThan(w.contentView?.fittingSize.width ?? 0, 100, "Mixer-Inhalt hat Größe")
        tw.show(.mixer)
        XCTAssertTrue(tw.windowForTest(.mixer) === w, "höchstens ein Fenster je Art")
        w.close()
        XCTAssertFalse(tw.isVisible(.mixer))
        tw.show(.mixer)
        XCTAssertTrue(tw.windowForTest(.mixer) === w, "Schließen versteckt nur")
        XCTAssertTrue(tw.isVisible(.mixer))
        w.close()
    }

    func test_noContent_noWindow() {
        let tw = ToolWindows()
        tw.show(.settings)
        XCTAssertNil(tw.windowForTest(.settings))
    }
}
