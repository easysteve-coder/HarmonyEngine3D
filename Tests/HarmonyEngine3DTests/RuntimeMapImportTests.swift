import XCTest
@testable import HarmonyEngine3D

// MARK: – Tests: Karte über das Menü importieren (R8-UI-1)

final class RuntimeMapImportTests: XCTestCase {

    private func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private func bundledMap() throws -> URL {
        // Mitgelieferte Karte aus dem Quellbaum (HarmonyShared-Ressource).
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/HarmonyShared/Resources/maps/reference-core.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        return url
    }

    func test_import_copiesValidMap_neverOverwrites() throws {
        let source = try bundledMap(), dir = try tempDir()
        let first = try RuntimeMapImportStore.importMap(from: source, into: dir).get()
        let second = try RuntimeMapImportStore.importMap(from: source, into: dir).get()
        XCTAssertNotEqual(first, second, "gleicher Name: neue Datei, keine Überschreibung")
        XCTAssertEqual(RuntimeMapImportStore.listImportedMaps(in: dir).filter(\.isLoadable).count, 2)
    }

    func test_import_rejectsBrokenAndNonJSON_copiesNothing() throws {
        let src = try tempDir(), dir = try tempDir()
        let broken = src.appendingPathComponent("broken.json")
        try Data("kein json".utf8).write(to: broken)
        let txt = src.appendingPathComponent("map.txt")
        try Data("{}".utf8).write(to: txt)
        if case .success = RuntimeMapImportStore.importMap(from: broken, into: dir) { XCTFail("defekt angenommen") }
        XCTAssertEqual(RuntimeMapImportStore.importMap(from: txt, into: dir), .failure(.notJSON))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])
    }
}
