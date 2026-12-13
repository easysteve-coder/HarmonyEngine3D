import XCTest
import AVFoundation
import AppKit
import SwiftUI
@testable import HarmonyEngine3D

// MARK: – Bildprobe ohne Bildschirm (nur mit HE3D_SNAPSHOT_DIR)
//
// Rendert Oberflächen offscreen in PNG-Dateien — Sichtprüfung, ohne
// Fenster nach vorn zu holen.

final class ViewSnapshotProbe: XCTestCase {

    static let noSources = ChannelSourceModel(host: nil, flow: nil, strips: nil, catalog: [])

    private func write<V: View>(_ view: V, size: CGSize, to url: URL) throws {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height).background(Color.black))
        host.frame = CGRect(origin: .zero, size: size)
        host.appearance = NSAppearance(named: .darkAqua)   // wie die Werkzeugfenster (Codex c1b4e2b)
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
    }

    func test_gridSection_snapshot() throws {
        guard let dir = ProcessInfo.processInfo.environment["HE3D_SNAPSHOT_DIR"] else {
            throw XCTSkip("nur mit HE3D_SNAPSHOT_DIR")
        }
        try write(GridSettingsSection().padding(12).environment(\.locale, Locale(identifier: "de")),
                  size: CGSize(width: 420, height: 170), to: URL(fileURLWithPath: dir).appendingPathComponent("grid.png"))
    }

    func test_channelStrips_snapshots() throws {
        guard let dir = ProcessInfo.processInfo.environment["HE3D_SNAPSHOT_DIR"] else {
            throw XCTSkip("nur mit HE3D_SNAPSHOT_DIR")
        }
        let host = ChannelStripModelTests.FakeHost()
        let model = ChannelStripModel(host: host, catalog: [ChannelStripModelTests.delay, ChannelStripModelTests.eq])
        model.set(channel: 0, slot: 0, plugin: ChannelStripModelTests.delay)
        model.set(channel: 0, slot: 1, plugin: ChannelStripModelTests.eq)
        // Verbundene Instanz (echtes AU) → Bedienfeld-Knopf sichtbar.
        let unit = try Self.loadEffect(kAudioUnitSubType_Delay)
        var result = InsertChain.Result(slots: [.active(name: "AUDelay"), .unavailable(reason: "Format nicht unterstützt (Stereo 48000 Hz)"), .empty, .empty], error: nil, latency: 0.0015)
        result.editors[0] = InsertChain.EditorTarget(instance: 1, component: unit.audioComponentDescription, owner: PluginHandle(unit), liveness: .init())
        host.calls.last?.done(result)
        model.set(channel: 2, slot: 0, plugin: ChannelStripModelTests.eq)             // bleibt „lädt“
        let size = CGSize(width: 880, height: 360)
        try write(ChannelStripPanel(model: model, sources: Self.noSources).padding(12), size: size,
                  to: URL(fileURLWithPath: dir).appendingPathComponent("strips.png"))
        try write(ChannelStripPanel(model: ChannelStripModel(host: nil), sources: Self.noSources).padding(12), size: size,
                  to: URL(fileURLWithPath: dir).appendingPathComponent("strips-midi.png"))
        // Quelle (R8-3d): CH0 aktiv mit Bedienfeld, CH1 lädt, CH2 nicht verfügbar.
        let ledger = NoteLedger(output: SilentOutput())
        let planner = ScenePlanner(ledger: ledger, clock: FakePlanClock(current: 0), runsTimer: false, uptime: FakeUptime().now)
        let load = ChannelSourceModelTests.LoadHost(), sw = ChannelSourceModelTests.SwitchHost()
        let srcs = ChannelSourceModel(host: load, flow: SourceSwitchFlow(ledger: ledger, planner: planner, host: sw),
                                      strips: nil, catalog: [ChannelSourceModelTests.impulse])
        srcs.choose(channel: 0, plugin: ChannelSourceModelTests.impulse)
        load.pending[0].1(.success(try ChannelSourceModelTests.binding()))
        sw.calls[0].2(InsertChain.Result(slots: [.empty, .empty, .empty, .empty], error: nil, latency: 0))
        srcs.choose(channel: 1, plugin: ChannelSourceModelTests.impulse)
        srcs.choose(channel: 2, plugin: ChannelSourceModelTests.impulse)
        load.pending[2].1(.failure(.init("Format nicht unterstützt (Stereo 48000 Hz)")))
        try write(ChannelStripPanel(model: model, sources: srcs).padding(12), size: CGSize(width: 880, height: 420),
                  to: URL(fileURLWithPath: dir).appendingPathComponent("strips-sources.png"))
        // Projekt-Übernahme wartet über die Wächterfrist.
        let waiting = ChannelStripModel(host: ChannelStripModelTests.FakeHost(), catalog: [])
        var racks = ProjectDocument.emptyRacks
        racks[0][0] = .init(type: kAudioUnitType_Effect, subType: kAudioUnitSubType_Delay,
                            manufacturer: kAudioUnitManufacturer_Apple, name: "AUDelay", version: 1, state: nil)
        waiting.beginProjectCommit(racks)
        waiting.markCommitStalled()
        try write(ChannelStripPanel(model: waiting, sources: Self.noSources).padding(12), size: size,
                  to: URL(fileURLWithPath: dir).appendingPathComponent("strips-stalled.png"))
        // Hauptfenster-Hinweis: gesetzt und wieder leer.
        let status = WorldStatus()
        status.updateNotice(AppLanguage.text("project.stalled"))
        try write(WorldNoticeLine(status: status).padding(12).background(Color.black), size: CGSize(width: 520, height: 50),
                  to: URL(fileURLWithPath: dir).appendingPathComponent("notice-stalled.png"))
        status.updateNotice(nil)
        try write(WorldNoticeLine(status: status).padding(12).background(Color.black), size: CGSize(width: 520, height: 50),
                  to: URL(fileURLWithPath: dir).appendingPathComponent("notice-cleared.png"))
    }

    func test_pluginParameterList_snapshot() throws {
        guard let dir = ProcessInfo.processInfo.environment["HE3D_SNAPSHOT_DIR"] else {
            throw XCTSkip("nur mit HE3D_SNAPSHOT_DIR")
        }
        let model = PluginParameterModel(owner: PluginHandle(try Self.loadEffect(kAudioUnitSubType_Reverb2)), liveness: .init())
        try write(PluginParameterView(model: model).environment(\.locale, Locale(identifier: "de")),
                  size: CGSize(width: 420, height: 520), to: URL(fileURLWithPath: dir).appendingPathComponent("plugin-params.png"))
        model.stop()
    }

    private static func loadEffect(_ sub: OSType) throws -> AVAudioUnit {
        let d = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: sub,
                                          componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        var unit: AVAudioUnit?
        AVAudioUnit.instantiate(with: d, options: []) { u, _ in unit = u }
        let end = Date().addingTimeInterval(3)
        while unit == nil, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        return try XCTUnwrap(unit)
    }

    func test_controlsOverlay_snapshot() throws {
        guard let dir = ProcessInfo.processInfo.environment["HE3D_SNAPSHOT_DIR"] else {
            throw XCTSkip("nur mit HE3D_SNAPSHOT_DIR")
        }
        try write(ControlsOverlay().environment(\.locale, Locale(identifier: "de")),
                  size: CGSize(width: 1280, height: 800), to: URL(fileURLWithPath: dir).appendingPathComponent("controls.png"))
    }

    func test_mixer_snapshot() throws {
        guard let dir = ProcessInfo.processInfo.environment["HE3D_SNAPSHOT_DIR"] else {
            throw XCTSkip("nur mit HE3D_SNAPSHOT_DIR")
        }
        try write(AudioMixerPanel(onClose: {}).environment(\.locale, Locale(identifier: "de")),
                  size: CGSize(width: 1064, height: 1000), to: URL(fileURLWithPath: dir).appendingPathComponent("mixer.png"))
    }

    func test_settingsPanel_snapshot() throws {
        guard let dir = ProcessInfo.processInfo.environment["HE3D_SNAPSHOT_DIR"] else {
            throw XCTSkip("nur mit HE3D_SNAPSHOT_DIR")
        }
        let input = MIDIInputManager(ledger: NoteLedger(output: SnapshotSilentOutput()))
        try write(SettingsPanel(midiInput: input, world: WorldStatus(), onClose: {}).environment(\.locale, Locale(identifier: "de")),
                  size: CGSize(width: 460, height: 1600), to: URL(fileURLWithPath: dir).appendingPathComponent("settings.png"))
    }
}

private final class SnapshotSilentOutput: AudioOutput {
    func noteOn(channel: Int, note: UInt8, velocity: UInt8) {}
    func noteOff(channel: Int, note: UInt8) {}
    func allNotesOff(channel: Int) {}
    func allNotesOff() {}
    func applyFXConfig(_ cfg: ChannelFXConfig, channel: Int) {}
}
