import XCTest
import AudioToolbox
import AVFoundation
@testable import HarmonyEngine3D

// MARK: – R8-3a Kanalzug-Fenster: Modell (ohne Audio)

final class ChannelStripModelTests: XCTestCase {

    final class FakeHost: InsertHost {
        var onInsertRetired: ((UInt64) -> Void)?
        var calls: [(channel: Int, descs: [AudioComponentDescription?], done: (InsertChain.Result) -> Void)] = []
        var specs: [[InsertChain.InsertSpec?]] = []
        func setInserts(channel: Int, specs: [InsertChain.InsertSpec?],
                        completion: @escaping (InsertChain.Result) -> Void) {
            calls.append((channel, specs.map { $0?.desc }, completion))
            self.specs.append(specs)
        }
    }

    static let delay = PluginEntry(name: "AUDelay", manufacturer: "Apple",
                                   description: AudioComponentDescription(componentType: kAudioUnitType_Effect,
                                       componentSubType: kAudioUnitSubType_Delay, componentManufacturer: kAudioUnitManufacturer_Apple,
                                       componentFlags: 0, componentFlagsMask: 0))
    static let eq = PluginEntry(name: "AUNBandEQ", manufacturer: "Apple",
                                description: AudioComponentDescription(componentType: kAudioUnitType_Effect,
                                    componentSubType: kAudioUnitSubType_NBandEQ, componentManufacturer: kAudioUnitManufacturer_Apple,
                                    componentFlags: 0, componentFlagsMask: 0))

    func test_set_submitsWholeLayout_showsLoading_thenReportedStates() {
        let host = FakeHost()
        let model = ChannelStripModel(host: host, catalog: [Self.delay, Self.eq])
        model.set(channel: 1, slot: 0, plugin: Self.delay)
        model.set(channel: 1, slot: 2, plugin: Self.eq)
        XCTAssertEqual(host.calls.count, 2)
        XCTAssertEqual(host.calls[1].channel, 1)
        XCTAssertEqual(host.calls[1].descs.map { $0?.componentSubType }, [kAudioUnitSubType_Delay, nil, kAudioUnitSubType_NBandEQ, nil])
        XCTAssertEqual(model.strips[1].slots.map(\.display), [.loading, .empty, .loading, .empty])
        host.calls[0].done(.init(slots: nil, error: nil, latency: 0))                       // überholt: ändert nichts
        XCTAssertEqual(model.strips[1].slots[0].display, .loading)
        host.calls[1].done(.init(slots: [.active(name: "AUDelay"), .empty, .unavailable(reason: "Format"), .empty], error: nil, latency: 0.002))
        XCTAssertEqual(model.strips[1].slots.map(\.display),
                       [.active(name: "AUDelay"), .empty, .unavailable(reason: "Format"), .empty])
        XCTAssertEqual(model.strips[1].latency, 0.002)
        XCTAssertEqual(model.strips[0], ChannelStripModel.Strip(), "andere Kanäle unberührt")
    }

    /// Ergebnis von A kommt nach dem Wunsch B auf Main an: verworfen.
    func test_lateResultOfOlderRequest_doesNotOverwriteNewer() {
        let host = FakeHost()
        let model = ChannelStripModel(host: host, catalog: [Self.delay, Self.eq])
        model.set(channel: 0, slot: 0, plugin: Self.delay)             // A
        model.set(channel: 0, slot: 0, plugin: Self.eq)                // B
        host.calls[0].done(.init(slots: [.unavailable(reason: "alt"), .empty, .empty, .empty],
                                 error: "alter Fehler", latency: 0.5))
        XCTAssertEqual(model.strips[0].slots[0].display, .loading, "B lädt weiter")
        XCTAssertNil(model.strips[0].error)
        XCTAssertEqual(model.strips[0].latency, 0)
        host.calls[1].done(.init(slots: [.active(name: "AUNBandEQ"), .empty, .empty, .empty], error: nil, latency: 0))
        XCTAssertEqual(model.strips[0].slots[0].display, .active(name: "AUNBandEQ"))
    }

    func test_retry_resubmitsSameLayout_remove_clearsSlot() {
        let host = FakeHost()
        let model = ChannelStripModel(host: host, catalog: [Self.delay])
        model.set(channel: 0, slot: 0, plugin: Self.delay)
        model.retry(channel: 0)
        XCTAssertEqual(host.calls.count, 2)
        XCTAssertEqual(host.calls[1].descs.first??.componentSubType, kAudioUnitSubType_Delay)
        model.set(channel: 0, slot: 0, plugin: nil)
        XCTAssertEqual(host.calls.last?.descs.compactMap { $0 }.count, 0)
        XCTAssertEqual(model.strips[0].slots[0].display, .empty)
    }

    func test_withoutHost_disabled_noCatalog_noCalls() {
        let model = ChannelStripModel(host: nil)
        XCTAssertFalse(model.isAvailable)
        model.loadCatalogIfNeeded()
        XCTAssertTrue(model.catalog.isEmpty)
        model.set(channel: 0, slot: 0, plugin: Self.delay)
        XCTAssertNil(model.strips[0].slots[0].plugin)
    }

    func test_installedEffects_containsAppleDelay_notOwnFade() {
        let all = PluginEntry.installedEffects()
        XCTAssertTrue(all.contains { $0.subType == kAudioUnitSubType_Delay && $0.manufacturerCode == kAudioUnitManufacturer_Apple })
        XCTAssertFalse(all.contains { $0.manufacturerCode == 0x4865_3344 }, "eigene Rampe nicht im Katalog")
    }

    /// Echte Engine: Modell → Steuerseite → Zustand zurück auf Main.
    func test_realEngine_roundTrip() {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let ae = AudioEngine(offlineRenderingFormat: format)
        let model = ChannelStripModel(host: ae, catalog: [Self.delay])
        model.set(channel: 3, slot: 1, plugin: Self.delay)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        let end = Date().addingTimeInterval(5)
        while model.strips[3].slots[1].display == .loading, Date() < end {
            _ = try? ae.renderOfflineForTest(frames: 256, into: buffer)
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        }
        guard case .active = model.strips[3].slots[1].display else {
            return XCTFail("\(model.strips[3].slots[1].display)")
        }
    }
}
