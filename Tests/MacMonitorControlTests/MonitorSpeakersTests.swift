import CoreGraphics
import XCTest
@testable import MacMonitorControl

private final class FakeDDC: MonitorDDC {
    var isAvailable = true
    var uuids: [CGDirectDisplayID: String?] = [:]
    var values: [CGDirectDisplayID: [VCPCode: VCPReading]] = [:]
    var capabilityStrings: [CGDirectDisplayID: String] = [:]
    var writes: [(code: VCPCode, value: UInt16, display: CGDirectDisplayID)] = []
    var reloads = 0
    var acceptsBrightness = true
    var acceptsInput = true

    func reloadPorts(for displays: [CGDirectDisplayID]) async -> [CGDirectDisplayID: String?] {
        reloads += 1
        return uuids.filter { displays.contains($0.key) }
    }

    func read(_ code: VCPCode, display: CGDirectDisplayID) async -> VCPReading? { values[display]?[code] }
    func capabilities(display: CGDirectDisplayID) async -> String? { capabilityStrings[display] }

    func write(_ code: VCPCode, value: UInt16, display: CGDirectDisplayID) async -> Bool {
        writes.append((code, value, display))
        await Task.yield()
        if (code == .brightness && acceptsBrightness || code == .contrast), let reading = values[display]?[code] {
            values[display]?[code] = VCPReading(current: value, maximum: reading.maximum)
        }
        if code == .inputSource, acceptsInput {
            values[display]?[code] = VCPReading(current: value, maximum: 0)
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
    private var desktopDisplays: Set<CGDirectDisplayID> = [1, 2, 3]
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
            desktopDisplays: { [unowned self] in desktopDisplays },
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
        XCTAssertEqual(controls.videoLevels[.brightness]?[2], VCPReading(current: 30, maximum: 80))
        XCTAssertNil(controls.videoLevels[.brightness]?[3])

        controls.setVideoValue(.brightness, to: 45, display: 2)
        controls.setVideoValue(.brightness, to: 100, display: 2)
        controls.setVideoValue(.brightness, to: 50, display: 3)
        await controls.waitForWrites()
        XCTAssertEqual(ddc.writes.map(\.code), [.brightness])
        XCTAssertEqual(ddc.writes.map(\.value), [80])
        XCTAssertEqual(controls.videoValue(.brightness, display: 2), 80)

        ddc.acceptsBrightness = false
        controls.setVideoValue(.brightness, to: 55, display: 2)
        await controls.waitForWrites()
        XCTAssertEqual(controls.videoValue(.brightness, display: 2), 80)
        XCTAssertNotNil(controls.notice)
    }

    func testInputCapabilitiesUseOnlyTheTopLevelInputList() {
        XCTAssertEqual(
            MonitorInput.advertised(in: "(model(TEST)vcp(14(01 60 02) 60(11 0f 11 FF) 62))"),
            [.displayPort1, .hdmi1]
        )
        XCTAssertTrue(MonitorInput.advertised(in: "(vcp(14(60) 60 62))").isEmpty)
        XCTAssertTrue(MonitorInput.advertised(in: "(vcp(60(11 12)").isEmpty)
    }

    func testContrastUsesItsOwnRangeAndLeavesBrightnessAlone() async {
        ddc.values[2]?[.brightness] = VCPReading(current: 22, maximum: 100)
        ddc.values[2]?[.contrast] = VCPReading(current: 30, maximum: 60)
        let controls = await makeSpeakers()
        controls.setVideoValue(.contrast, to: 90, display: 2)
        controls.setVideoValue(.contrast, to: 20, display: 3)
        await controls.waitForWrites()

        XCTAssertEqual(ddc.writes.map(\.code), [.contrast])
        XCTAssertEqual(ddc.writes.map(\.value), [60])
        XCTAssertEqual(controls.videoValue(.contrast, display: 2), 60)
        XCTAssertEqual(controls.videoValue(.brightness, display: 2), 22)
    }

    func testInputSwitchRequiresAnAdvertisedInputAndAnotherDesktopDisplay() async throws {
        ddc.capabilityStrings[2] = "(vcp(60(11 12)))"
        ddc.values[2]?[.inputSource] = VCPReading(current: 0x11, maximum: 0)
        let controls = await makeSpeakers()
        guard case .supported(let initial) = controls.inputSupport[2] else {
            return XCTFail("Expected HDMI inputs.")
        }

        await controls.switchInput(to: .displayPort1, display: 2, expected: initial)
        desktopDisplays = [2]
        await controls.switchInput(to: .hdmi2, display: 2, expected: initial)
        XCTAssertTrue(ddc.writes.isEmpty)

        desktopDisplays.insert(1)
        ddc.acceptsInput = false
        let unconfirmed = await controls.switchInput(to: .hdmi2, display: 2, expected: initial)
        XCTAssertFalse(unconfirmed, "An unconfirmed switch must leave the Mac desktop connected.")
        XCTAssertEqual(controls.inputSupport[2], .supported(initial))
        XCTAssertEqual(ddc.writes.map(\.value), [0x12, 0x12])
        XCTAssertTrue(controls.inputNotice[2]?.contains("still reports HDMI 1") == true)

        ddc.acceptsInput = true
        ddc.writes.removeAll()
        let confirmed = await controls.switchInput(to: .hdmi2, display: 2, expected: initial)
        XCTAssertTrue(confirmed)
        XCTAssertEqual(ddc.writes.map(\.code), [.inputSource])
        XCTAssertEqual(ddc.writes.map(\.value), [0x12])
        XCTAssertEqual(controls.inputSupport[2], .supported(.init(
            current: .hdmi2, choices: initial.choices, generation: initial.generation
        )))
        XCTAssertNil(controls.notice)
        XCTAssertEqual(controls.inputNotice[2], "The monitor reports HDMI 2.")
    }

    func testStaleDisplayedInputDoesNotBlockConfirmedDestination() async {
        ddc.capabilityStrings[2] = "(vcp(60(0F 10 11)))"
        ddc.values[2]?[.inputSource] = VCPReading(current: 0x0F, maximum: 0)
        let controls = await makeSpeakers()
        guard case .supported(let shown) = controls.inputSupport[2] else {
            return XCTFail("Expected supported monitor inputs.")
        }
        ddc.values[2]?[.inputSource] = VCPReading(current: 0x10, maximum: 0)

        await controls.switchInput(to: .hdmi1, display: 2, expected: shown)

        XCTAssertEqual(ddc.writes.map(\.value), [0x11])
        XCTAssertEqual(controls.inputNotice[2], "The monitor reports HDMI 1.")
    }

    func testAlreadyActiveInputDoesNotAuthorizeDisconnect() async {
        ddc.capabilityStrings[2] = "(vcp(60(0F 11)))"
        ddc.values[2]?[.inputSource] = VCPReading(current: 0x0F, maximum: 0)
        let controls = await makeSpeakers()
        guard case .supported(let stale) = controls.inputSupport[2] else {
            return XCTFail("Expected advertised inputs.")
        }
        ddc.values[2]?[.inputSource] = VCPReading(current: 0x11, maximum: 0)

        let changed = await controls.switchInput(to: .hdmi1, display: 2, expected: stale)

        XCTAssertFalse(changed)
        XCTAssertTrue(ddc.writes.isEmpty)
        XCTAssertEqual(controls.inputSupport[2], .supported(.init(
            current: .hdmi1, choices: stale.choices, generation: stale.generation
        )))
    }

    // MARK: Volume keys

    func testGroupLevelsLinkEligibleMembersAndSurviveDisplayIDChanges() async throws {
        let builtIn = SimulatedTopologyBackend.display(id: 40001, uuid: "built-in", isMain: true)
        let external = SimulatedTopologyBackend.display(id: 2, uuid: "external")
        let other = SimulatedTopologyBackend.display(id: 3, uuid: "other")
        let backend = SimulatedTopologyBackend(displays: [builtIn, external, other])
        ddc.values[2]?[.brightness] = VCPReading(current: 50, maximum: 80)
        ddc.values[3]?[.brightness] = VCPReading(current: 60, maximum: 100)
        // Use real DDC fixture IDs but avoid putting dimming overlays on real screens.
        let model = DisplayModel(backend: backend, defaults: defaults)
        let controls = await makeSpeakers()
        var groups = DisplayGroups(model: model, controls: controls, defaults: defaults)
        XCTAssertTrue(groups.save(name: "Desk", members: ["built-in", "external", "other"]))
        XCTAssertTrue(groups.save(name: "Solo", members: ["external"]))
        groups.select(try XCTUnwrap(groups.groups.first { $0.name == "Desk" }))
        groups.setBrightness(0.5)
        await controls.waitForWrites()
        let values = Dictionary(uniqueKeysWithValues: ddc.writes.map { ($0.display, $0.value) })
        XCTAssertEqual(values, [2: 40, 3: 50])

        backend.reassignID(from: 2, to: 40002)
        backend.reassignID(from: 3, to: 40003)
        model.refresh()
        groups = DisplayGroups(model: model, controls: controls, defaults: defaults)
        XCTAssertEqual(groups.selected?.name, "Desk")
        XCTAssertTrue(groups.brightnessMembers.isEmpty)
        groups.handleShortcut(4)
        XCTAssertEqual(model.dimming, [40001: 0.05, 40002: 0.05, 40003: 0.05])

        backend.removeDisplay(40002)
        model.refresh()
        XCTAssertEqual(groups.onlineMembers.count, 2)
        XCTAssertEqual(groups.selected?.members.count, 3)
        groups.handleShortcut(3)
        XCTAssertEqual(model.dimming, [40001: 0, 40003: 0])
    }

    func testShortcutActionsTargetNamedGroupsAndPreserveLayoutPreview() async throws {
        let main = SimulatedTopologyBackend.display(id: 40021, uuid: "main", isMain: true)
        let external = SimulatedTopologyBackend.display(id: 40022, uuid: "external", origin: CGPoint(x: 1000, y: 0))
        let backend = SimulatedTopologyBackend(displays: [main, external])
        let model = DisplayModel(backend: backend, defaults: defaults)
        let state = MonitorAppState(model: model, controls: await makeSpeakers(), defaults: defaults)
        XCTAssertTrue(state.groups.save(name: "Shortcut Target", members: ["external"]))
        let target = try XCTUnwrap(state.groups.selected)
        XCTAssertTrue(state.groups.save(name: "Selected in Menu", members: ["main"]))
        let selected = state.groups.selectedID
        let json = try await LocalDisplayScripting.run(["list-groups"], state: state)
        let entries = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: String]])
        XCTAssertTrue(entries.contains(["id": target.id.uuidString, "name": "Shortcut Target"]))
        XCTAssertThrowsError(try state.dimGroup(target.id, percent: 90))
        let resultMessage = try await LocalDisplayScripting.run(["dim-group", "shortcut target", "25"], state: state)
        XCTAssertEqual(resultMessage, "Set display group dimming to 25%.")
        XCTAssertEqual(model.dimming, [external.id: 0.25])
        XCTAssertEqual(state.groups.selectedID, selected)

        model.saveLayout(named: "Desk")
        let layout = try XCTUnwrap(model.layoutPresets.first)
        _ = try await LocalDisplayScripting.run(["preview-layout", layout.id.uuidString], state: state)
        XCTAssertNotNil(model.confirmationDeadline)
        XCTAssertThrowsError(try state.dimGroup(target.id, percent: 10))
        model.revert()

        try backend.setConnected(false, identity: backend.identity(for: external.id), expectedID: external.id)
        let result = try await LocalDisplayScripting.run(["reconnect"], state: state)
        XCTAssertTrue(result.hasPrefix("Reconnected "))
        XCTAssertTrue(backend.isConnected(external.id))
        XCTAssertFalse(model.changingConnection)
    }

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

    func testKeysAlwaysMoveOnMonitorsWithFewVolumeLevels() {
        for maximum in 1...100 {
            for volume in 0...maximum {
                let up = VolumeKey.stepped(volume, maximum: maximum, up: true)
                let down = VolumeKey.stepped(volume, maximum: maximum, up: false)
                XCTAssertTrue(volume == maximum ? up == maximum : (volume + 1...maximum).contains(up), "\(volume)/\(maximum) up: \(up)")
                XCTAssertTrue(volume == 0 ? down == 0 : (0..<volume).contains(down), "\(volume)/\(maximum) down: \(down)")
            }
        }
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
