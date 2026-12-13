import XCTest
import HarmonyShared
@testable import HarmonyAuthoring

// MARK: – 1.0-Dokument bekommt 1.1-Inhalt (Codex-Review R8-1c, Befund 1)

final class Schema11UpgradeTests: XCTestCase {

    func test_addingACuratedLayer_upgradesTheDocumentAndKeepsItExportable() throws {
        var doc = HarmonyMapDocumentStore.newDocument()
        XCTAssertEqual(doc.draft.schemaVersion, "1.0")
        try doc.perform(AddLayerCommand(layer: HarmonyLayer(id: "hand", name: "Hand", relationTypes: [.curated])))
        XCTAssertEqual(doc.draft.schemaVersion, "1.1")
        XCTAssertFalse(doc.diagnostics.errors.contains { $0.code == "schema11FeatureIn10" })
        XCTAssertNotNil(doc.validatedSnapshot())

        try doc.undo()
        XCTAssertEqual(doc.draft.schemaVersion, "1.0", "Undo nimmt die Hochstufung mit zurück")
        XCTAssertNotNil(doc.validatedSnapshot())
    }

    func test_plain10Edits_stay10() throws {
        var doc = HarmonyMapDocumentStore.newDocument()
        try doc.perform(AddLayerCommand(layer: HarmonyLayer(id: "modal", name: "Modal", relationTypes: [.relMajMin])))
        XCTAssertEqual(doc.draft.schemaVersion, "1.0")
    }
}
