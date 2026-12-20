import CoreGraphics
import XCTest
@testable import MacMonitorControl

private final class FakeDDC: MonitorDDC {
    var isAvailable = true
    var uuids: [CGDirectDisplayID: String?] = [:]
    var values: [CGDirectDisplayID: [VCPCode: VCPReading]] = [:]
    var writes: [(code: VCPCode, value: UInt16, display: CGDirectDisplayID)] = []
    var reloads = 0
    var acceptsBrightness = true

    func reloadPorts(for displays: [CGDirectDisplayID]) async -> [CGDirectDisplayID: String?] {
        reloads += 1
        return uuids.filter { displays.contains($0.key) }
    }

    func read(_ code: VCPCode, display: CGDirectDisplayID) async -> VCPReading? { values[display]?[code] }

    func write(_ code: VCPCode, value: UInt16, display: CGDirectDisplayID) async -> Bool {
        writes.append((code, value, display))
        await Task.yield()
        if code == .brightness, acceptsBrightness, let reading = values[display]?[code] {
            values[display]?[code] = VCPReading(current: value, maximum: reading.maximum)
        }
        return true
    }
}

@MainActor
private final class FakeKeys: VolumeKeySource {
    var handler: ((VolumeKey, Bool) -> Bool)?
    var canStart = true
    private(set) var running = false

    func start() -> Bool {
        running = canStart
        return canStart
    }

    func stop() { running = false }
}

/// Never touches real displays, DDC, audio devices or the event tap.
@MainActor
final class MonitorSpeakersTests: XCTestCase {
    private let ddc = FakeDDC()
    private let keys = FakeKeys()
    private var displays: [CGDirectDisplayID] = [2, 3]
    private var output: AudioOutput?
    private var monitorControlRunning = false
    private var defaults: UserDefaults!

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: "MonitorSpeakersTests")!
        defaults.removePersistentDomain(forName: "MonitorSpeakersTests")
        ddc.uuids = [2: "EDID-2", 3: "EDID-3"]
        ddc.values = [
            2: [.speakerVolume: VCPReading(current: 25, maximum: 100), .speakerMute: VCPReading(current: 2, maximum: 2)],
            3: [.speakerVolume: VCPReading(current: 17, maximum: 100)]
        ]
    }

    private func makeSpeakers() async -> MonitorControls {
        let speakers = MonitorControls(
            ddc: ddc, keySource: keys, defaults: defaults,
            externalDisplays: { [unowned self] in displays },
            currentAudioOutput: { [unowned self] in output },
            isMonitorControlRunning: { [unowned self] in monitorControlRunning },
            observeSystem: false
        )
        await speakers.waitForProbe()
        return speakers
    }

    // MARK: DDC replies and port matching

    func testParsesVolumeReplyCapturedFromViewSonic() {
        let reply: [UInt8] = [0x6E, 0x88, 0x02, 0x00, 0x62, 0x00, 0x00, 0x64, 0x00, 0x19, 0xAB]
        XCTAssertEqual(VCPReading(reply: reply, code: .speakerVolume), VCPReading(current: 25, maximum: 100))
        XCTAssertNil(VCPReading(reply: reply, code: .speakerMute), "reply for another code")
    }

    func testRejectsUnsupportedCodeAndBadChecksum() {
        var unsupported: [UInt8] = [0x6E, 0x88, 0x02, 0x01, 0x62, 0x00, 0x00, 0x64, 0x00, 0x19, 0]
        unsupported[10] = unsupported.dropLast().reduce(0x50, ^)
        XCTAssertNil(VCPReading(reply: unsupported, code: .speakerVolume))
        XCTAssertNil(VCPReading(reply: [0x6E, 0x88, 0x02, 0x00, 0x62, 0x00, 0x00, 0x64, 0x00, 0x19, 0x00], code: .speakerVolume))
    }

    func testPairsPortsByVendorModelSerialAndSkipsIdenticalMonitors() {
        let qhd = DDCPortIdentity(vendor: 23139, model: 58933, serial: 16843009)
        let twoK = DDCPortIdentity(vendor: 23139, model: 12942, serial: 16843009)
        XCTAssertEqual(DDCPortIdentity.pair(ports: [twoK, qhd], displays: [2: qhd, 3: twoK]), [2: 1, 3: 0])
        XCTAssertEqual(DDCPortIdentity.pair(ports: [qhd, qhd], displays: [2: qhd, 3: qhd]), [:])
    }

    // MARK: Capability handling

    func testProbeCachesSupportPerDisplay() async {
        ddc.uuids[3] = nil
        let speakers = await makeSpeakers()
        XCTAssertEqual(speakers.support[2], .supported(.init(volume: 25, maximum: 100, muted: false)))
        XCTAssertEqual(speakers.support[3], .unsupported, "no DDC port matched")

        speakers.refresh()
        await speakers.waitForProbe()
        XCTAssertEqual(ddc.reloads, 1, "known displays are not probed again")
    }

    func testMonitorWithoutVolumeIsUnsupportedAndWithoutMuteHasNoToggle() async {
        ddc.values[2]?[.speakerVolume] = nil
        let speakers = await makeSpeakers()
        XCTAssertEqual(speakers.support[2], .unsupported)
        XCTAssertEqual(speakers.support[3], .supported(.init(volume: 17, maximum: 100, muted: nil)))
        XCTAssertEqual(speakers.unsupportedReason, "This monitor doesn’t report volume over DDC.")
    }

    func testReconnectedAndWokenDisplaysAreProbedAgain() async {
        let speakers = await makeSpeakers()
        displays = [3]
        speakers.refresh()
        XCTAssertNil(speakers.support[2])

        ddc.values[2]?[.speakerVolume] = VCPReading(current: 40, maximum: 100)
        displays = [2, 3]
        speakers.refresh()
        await speakers.waitForProbe()
        XCTAssertEqual(speakers.support[2], .supported(.init(volume: 40, maximum: 100, muted: false)))

        ddc.values[3]?[.speakerVolume] = VCPReading(current: 60, maximum: 100)
        speakers.refresh(reprobeAll: true)
        await speakers.waitForProbe()
        XCTAssertEqual(speakers.support[3], .supported(.init(volume: 60, maximum: 100, muted: nil)))
    }

    func testSliderDragIsCoalescedToTheLatestValue() async {
        let speakers = await makeSpeakers()
        for volume in 30...60 { speakers.setVolume(volume, display: 2) }
        speakers.setMuted(true, display: 2)
        await speakers.waitForWrites()
        XCTAssertEqual(ddc.writes.filter { $0.code == .speakerVolume }.map(\.value), [60])
        XCTAssertEqual(ddc.writes.filter { $0.code == .speakerMute }.map(\.value), [1])
    }

    func testBrightnessIsIndependentOfAudioSupportAndUsesReportedRange() async {
        ddc.uuids.updateValue(nil, forKey: 2)
        ddc.values[2] = [.brightness: VCPReading(current: 30, maximum: 80)]
        ddc.values[3]?[.brightness] = VCPReading(current: 100, maximum: 80)
        let controls = await makeSpeakers()
        XCTAssertEqual(controls.support[2], .unsupported)
        XCTAssertEqual(controls.brightness[2], VCPReading(current: 30, maximum: 80))
        XCTAssertNil(controls.brightness[3])

        controls.setBrightness(45, display: 2)
        controls.setBrightness(100, display: 2)
        controls.setBrightness(50, display: 3)
        await controls.waitForWrites()
        XCTAssertEqual(ddc.writes.map(\.code), [.brightness])
        XCTAssertEqual(ddc.writes.map(\.value), [80])
        XCTAssertEqual(controls.brightnessValue(for: 2), 80)

        ddc.acceptsBrightness = false
        controls.setBrightness(55, display: 2)
        await controls.waitForWrites()
        XCTAssertEqual(controls.brightnessValue(for: 2), 80)
        XCTAssertNotNil(controls.notice)
    }

    // MARK: Volume keys

    func testKeysRouteOnlyToTheMonitorPlayingAudio() {
        let states: [CGDirectDisplayID: MonitorControls.State] = [
            2: .init(volume: 25, maximum: 100, muted: false), 3: .init(volume: 17, maximum: 100, muted: nil)
        ]
        let uuids: [CGDirectDisplayID: String] = [2: "EDID-2", 3: "EDID-3"]
        func target(_ output: AudioOutput?, _ key: VolumeKey = .up) -> CGDirectDisplayID? {
            VolumeKey.target(output: output, edidUUIDs: uuids, supported: states, key: key)
        }
        XCTAssertEqual(target(AudioOutput(uid: "EDID-2", isDisplayConnection: true)), 2)
        XCTAssertEqual(target(AudioOutput(uid: "EDID-3", isDisplayConnection: true)), 3)
        XCTAssertNil(target(AudioOutput(uid: "EDID-3", isDisplayConnection: true), .mute), "mute unsupported")
        XCTAssertNil(target(AudioOutput(uid: "BuiltInSpeakerDevice", isDisplayConnection: false)))
        XCTAssertNil(target(AudioOutput(uid: "EDID-2", isDisplayConnection: false)), "not HDMI or DisplayPort")
        XCTAssertNil(target(AudioOutput(uid: "EDID-9", isDisplayConnection: true)), "monitor without DDC volume")
        XCTAssertNil(target(nil))
        XCTAssertNil(VolumeKey.target(output: AudioOutput(uid: "EDID-2", isDisplayConnection: true),
                                      edidUUIDs: [2: "EDID-2", 3: "EDID-2"], supported: states, key: .up), "ambiguous")
    }

    func testKeysStepInSixteenths() {
        XCTAssertEqual(VolumeKey.stepped(25, maximum: 100, up: true), 31)
        XCTAssertEqual(VolumeKey.stepped(25, maximum: 100, up: false), 19)
        XCTAssertEqual(VolumeKey.stepped(100, maximum: 100, up: true), 100)
        XCTAssertEqual(VolumeKey.stepped(3, maximum: 100, up: false), 0)
    }

    func testKeysAdjustMonitorOrPassThrough() async {
        let speakers = await makeSpeakers()
        speakers.setVolumeKeysEnabled(true)
        output = AudioOutput(uid: "BuiltInSpeakerDevice", isDisplayConnection: false)
        XCTAssertEqual(keys.handler?(.up, true), false)

        output = AudioOutput(uid: "EDID-2", isDisplayConnection: true)
        XCTAssertEqual(keys.handler?(.up, true), true)
        XCTAssertEqual(keys.handler?(.up, false), true, "key up is consumed with its key down")
        XCTAssertEqual(keys.handler?(.mute, true), true)
        XCTAssertEqual(speakers.support[2], .supported(.init(volume: 31, maximum: 100, muted: true)))
        XCTAssertEqual(keys.handler?(.down, true), true)
        XCTAssertEqual(speakers.support[2], .supported(.init(volume: 25, maximum: 100, muted: false)), "volume keys unmute")
    }

    func testVolumeKeysSettingIsSavedAndOffByDefault() async {
        var speakers = await makeSpeakers()
        XCTAssertFalse(speakers.volumeKeysEnabled)
        XCTAssertFalse(keys.running)

        speakers.setVolumeKeysEnabled(true)
        XCTAssertTrue(keys.running)
        keys.stop()
        speakers = await makeSpeakers()
        XCTAssertTrue(speakers.volumeKeysEnabled)
        XCTAssertTrue(keys.running, "restored setting starts the keys at launch")

        speakers.setVolumeKeysEnabled(false)
        XCTAssertFalse(keys.running)
        XCTAssertFalse(defaults.bool(forKey: "monitorSpeakerVolumeKeys"))
    }

    func testDefersToMonitorControlAndExplainsMissingAccess() async {
        monitorControlRunning = true
        defaults.set(true, forKey: "monitorSpeakerVolumeKeys")
        let speakers = await makeSpeakers()
        XCTAssertFalse(keys.running)
        XCTAssertNotNil(speakers.volumeKeysNotice)

        monitorControlRunning = false
        keys.canStart = false
        speakers.refresh()
        XCTAssertTrue(speakers.volumeKeysNotice?.contains("Accessibility") == true)

        keys.canStart = true
        speakers.refresh()
        XCTAssertTrue(keys.running)
        XCTAssertNil(speakers.volumeKeysNotice)
    }
}
