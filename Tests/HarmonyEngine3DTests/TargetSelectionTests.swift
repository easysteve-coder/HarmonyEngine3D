import XCTest
@testable import HarmonyEngine3D

final class TargetSelectionTests: XCTestCase {
    private func t(_ id: String, _ d: Float, ap: Bool = false) -> ScreenTarget {
        ScreenTarget(id: id, name: id, screenPos: .zero, distance: d, isAutopilotTarget: ap)
    }

    func test_nearestIsTheOnlyTarget() {
        XCTAssertEqual(TargetSelection.primary([t("a", 90), t("b", 30), t("c", 50)])?.id, "b")
    }

    func test_autopilotTargetWinsOverNearer() {
        XCTAssertEqual(TargetSelection.primary([t("a", 10), t("b", 80, ap: true)])?.id, "b")
    }

    func test_noCandidates_noTarget() {
        XCTAssertNil(TargetSelection.primary([]))
    }
}
