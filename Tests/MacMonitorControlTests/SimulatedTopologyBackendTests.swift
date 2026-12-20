import CoreGraphics
import XCTest
@testable import MacMonitorControl

/// Uses only `SimulatedTopologyBackend`; never touches a real display.
@MainActor
final class SimulatedTopologyBackendTests: XCTestCase {
    private func makeBackend() -> SimulatedTopologyBackend {
        SimulatedTopologyBackend(displays: [
            SimulatedTopologyBackend.display(id: 1, uuid: "A", isMain: true),
            SimulatedTopologyBackend.display(id: 2, uuid: "B", origin: CGPoint(x: 1000, y: 0))
        ])
    }

    func testAppOnlyChangesAreDiscardedByRestorePermanentConfiguration() throws {
        let backend = makeBackend()
        try backend.apply([.origin(2, CGPoint(x: -1000, y: 0))], scope: .forAppOnly)
        XCTAssertEqual(backend.displays().first { $0.id == 2 }?.bounds.origin, CGPoint(x: -1000, y: 0))

        try backend.restorePermanentConfiguration()
        XCTAssertEqual(backend.displays().first { $0.id == 2 }?.bounds.origin, CGPoint(x: 1000, y: 0))
        XCTAssertEqual(backend.restoreCalls, 1)
    }

    func testPermanentChangesSurviveRestore() throws {
        let backend = makeBackend()
        try backend.apply([.mirror(2, of: 1)], scope: .permanently)
        try backend.restorePermanentConfiguration()
        XCTAssertEqual(backend.mirrorSource(of: 2), 1)
    }

    func testScriptedApplyFailureChangesNothing() {
        let backend = makeBackend()
        backend.applyError = { _, _ in DisplayChangeError.quartz(.failure) }
        XCTAssertThrowsError(try backend.apply([.origin(2, .zero)], scope: .forAppOnly))
        XCTAssertEqual(backend.displays().first { $0.id == 2 }?.bounds.origin, CGPoint(x: 1000, y: 0))
        XCTAssertEqual(backend.applyCalls.count, 1)
    }

    func testHotPlugAndIDReassignment() {
        let backend = makeBackend()
        backend.removeDisplay(2)
        XCTAssertEqual(backend.displays().map(\.id), [1])

        backend.addDisplay(SimulatedTopologyBackend.display(id: 2, uuid: "B"))
        backend.reassignID(from: 2, to: 9)
        XCTAssertEqual(backend.displays().map(\.id), [1, 9])
        XCTAssertEqual(backend.displays().last?.persistentID, "B")
        XCTAssertFalse(DisplayTopology(backend.displays()).matches(DisplayTopology([1: "A", 2: "B"])))
    }

    func testKeepAwakeFollowsChosenDisplayAcrossDisconnectAndReconnect() throws {
        let suite = "MacMonitorControl-keep-awake-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let backend = makeBackend()
        let model = DisplayModel(backend: backend, defaults: defaults)
        let display = try XCTUnwrap(model.displays.first { $0.id == 2 })
        defer { model.keepAwakeWhileConnected(to: nil) }

        model.keepAwakeWhileConnected(to: display)
        XCTAssertTrue(model.isKeepingMacAwake)
        let identity = backend.identity(for: display.id)
        try backend.setConnected(false, identity: identity, expectedID: display.id)
        model.refresh()
        XCTAssertFalse(model.isKeepingMacAwake)
        XCTAssertEqual(model.keepAwakeDisplayID, display.persistentID)
        try backend.setConnected(true, identity: identity, expectedID: nil)
        model.refresh()
        XCTAssertTrue(model.isKeepingMacAwake)
        model.keepAwakeWhileConnected(to: nil)
        XCTAssertFalse(model.isKeepingMacAwake)
    }

    func testSoftDisconnectHidesDisplayFromOnlineList() throws {
        let backend = makeBackend()
        let identity = backend.identity(for: 2)
        try backend.setConnected(false, identity: identity, expectedID: 2)
        XCTAssertEqual(backend.displays().map(\.id), [1])
        XCTAssertFalse(backend.isConnected(2))
        try backend.setConnected(true, identity: identity, expectedID: nil)
        XCTAssertEqual(backend.displays().map(\.id), [1, 2])
    }

    func testOriginStepsPutMainLast() {
        let steps = DisplayChange.origins([1: .zero, 2: CGPoint(x: 5, y: 0), 3: CGPoint(x: 9, y: 0)], main: 2)
        let ids = steps.compactMap { step -> CGDirectDisplayID? in
            if case .origin(let id, _) = step { return id }
            return nil
        }
        XCTAssertEqual(ids, [1, 3, 2])
    }
}

extension SimulatedTopologyBackendTests {
    @MainActor
    func testRestartedModelFindsInactiveExternalDisplay() async throws {
        let active = SimulatedTopologyBackend.display(id: 1, uuid: "main", isMain: true)
        let external = SimulatedTopologyBackend.display(id: 2, uuid: "external")
        let backend = SimulatedTopologyBackend(displays: [active, external])
        try backend.setConnected(false, identity: backend.identity(for: 2), expectedID: 2)

        let model = DisplayModel(backend: backend)
        XCTAssertEqual(model.disconnectedDisplays.map(\.originalID), [2])
        model.reconnect(try XCTUnwrap(model.disconnectedDisplays.first))
        for _ in 0..<20 where model.changingConnection {
            try await Task.sleep(for: .milliseconds(5))
        }

        XCTAssertFalse(model.changingConnection)
        XCTAssertTrue(backend.isConnected(2))
        XCTAssertTrue(model.disconnectedDisplays.isEmpty)
        XCTAssertEqual(model.selectedID, 2)
        XCTAssertEqual(model.connectionNotice, "Reconnected External Display 2.")
    }

    func testRejectedReconnectNamesDisplayAndLeavesItAvailableToRetry() async throws {
        let backend = makeBackend()
        try backend.setConnected(false, identity: backend.identity(for: 2), expectedID: 2)
        let model = DisplayModel(backend: backend)
        let display = try XCTUnwrap(model.disconnectedDisplays.first)
        backend.connectError = ConnectionError.reconnectRejected

        model.reconnect(display)
        for _ in 0..<20 where model.changingConnection {
            try await Task.sleep(for: .milliseconds(5))
        }

        XCTAssertFalse(model.changingConnection)
        XCTAssertTrue(model.error?.contains(display.name) == true)
        XCTAssertTrue(model.error?.contains("cable state is unknown") == true)
        XCTAssertEqual(model.disconnectedDisplays.first?.canReconnect, true)
    }
}


extension SimulatedTopologyBackendTests {
    @MainActor
    func testUnavailableDisplayCanReturnOrBeForgotten() throws {
        let active = SimulatedTopologyBackend.display(id: 1, uuid: "main", isMain: true)
        let external = SimulatedTopologyBackend.display(id: 2, uuid: "external")
        let backend = SimulatedTopologyBackend(displays: [active, external])
        try backend.setConnected(false, identity: backend.identity(for: 2), expectedID: 2)
        let model = DisplayModel(backend: backend)
        let original = try XCTUnwrap(model.disconnectedDisplays.first)

        model.forgetUnavailableDisplay(original)
        XCTAssertEqual(model.disconnectedDisplays.count, 1)

        backend.removeDisplay(2)
        model.refresh()
        let unavailable = try XCTUnwrap(model.disconnectedDisplays.first)
        XCTAssertFalse(unavailable.canReconnect)
        model.reconnect(original)
        XCTAssertFalse(model.changingConnection)
        XCTAssertEqual(backend.connectCalls, [false])

        backend.addDisplay(external)
        model.refresh()
        XCTAssertEqual(model.disconnectedDisplays.map(\.id), [original.id])
        XCTAssertEqual(model.disconnectedDisplays.first?.canReconnect, true)

        backend.removeDisplay(2)
        model.refresh()
        model.forgetUnavailableDisplay(unavailable)
        XCTAssertTrue(model.disconnectedDisplays.isEmpty)
        XCTAssertEqual(backend.connectCalls, [false])
    }

    @MainActor
    func testSelectionAndDimmingFollowMonitorWhenRuntimeIDIsReused() {
        let main = SimulatedTopologyBackend.display(id: 40000, uuid: "main", isMain: true)
        let external = SimulatedTopologyBackend.display(id: 40001, uuid: "external")
        let backend = SimulatedTopologyBackend(displays: [main, external])
        let model = DisplayModel(backend: backend)
        model.selectedID = external.id
        model.setDimming(0.3, display: external.id)

        backend.reassignID(from: external.id, to: 40002)
        backend.addDisplay(SimulatedTopologyBackend.display(id: external.id, uuid: "replacement"))
        model.refresh()

        XCTAssertEqual(model.selectedID, 40002)
        XCTAssertEqual(model.dimming, [40002: 0.3])
    }


    @MainActor
    func testUnidentifiedDisplayKeepsStateOnlyAtItsCurrentRuntimeID() {
        let main = SimulatedTopologyBackend.display(id: 40000, uuid: "main", isMain: true)
        let external = SimulatedTopologyBackend.display(id: 40001, uuid: nil)
        let backend = SimulatedTopologyBackend(displays: [main, external])
        let model = DisplayModel(backend: backend)
        model.selectedID = external.id
        model.setDimming(0.3, display: external.id)

        model.refresh()
        XCTAssertEqual(model.selectedID, external.id)
        XCTAssertEqual(model.dimming, [external.id: 0.3])

        backend.reassignID(from: external.id, to: 40002)
        model.refresh()
        XCTAssertEqual(model.selectedID, main.id)
        XCTAssertTrue(model.dimming.isEmpty)
    }

}

extension SimulatedTopologyBackendTests {
    func testPresetResolvesSavedModeBeforeApplyingOrigins() throws {
        guard let quartzMode = CGDisplayCopyDisplayMode(CGMainDisplayID()) else {
            throw XCTSkip("A display mode is required for this test.")
        }
        let mode = DisplayMode(value: quartzMode)
        let live = SimulatedTopologyBackend.display(id: 40000, uuid: "main", isMain: true)
        let saved = Display(
            id: live.id, name: live.name, persistentID: live.persistentID, bounds: live.bounds,
            isMain: true, isBuiltIn: false, mirrorSource: live.mirrorSource, currentMode: mode
        )
        let preset = try DisplayLayoutPreset(name: "Desk", displays: [saved])
        let decoded = try JSONDecoder().decode(DisplayLayoutPreset.self, from: JSONEncoder().encode(preset))
        XCTAssertEqual(decoded.screens.first?.mode, mode.signature)

        let changes = try decoded.changes(for: [live]) { _ in [mode] }
        XCTAssertEqual(changes.count, 2)
        guard case .mode(let target, let resolved) = changes.first else {
            return XCTFail("Expected a mode change before placement.")
        }
        XCTAssertEqual(target, live.id)
        XCTAssertEqual(resolved.signature, mode.signature)
        XCTAssertThrowsError(try decoded.changes(for: [live]) { _ in [] }) { error in
            guard case LayoutPresetError.unavailableMode(let name, let signature) = error else {
                return XCTFail("Expected the unavailable saved mode, got \(error).")
            }
            XCTAssertEqual(name, live.name)
            XCTAssertEqual(signature, mode.signature)
        }
    }

    @MainActor
    func testSavedLayoutSurvivesRelaunchAndPreviewsOnNewRuntimeIDs() throws {
        let suite = "MacMonitorControl-layout-test-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let main = SimulatedTopologyBackend.display(id: 40000, uuid: "main", isMain: true)
        let external = SimulatedTopologyBackend.display(id: 40001, uuid: "external", origin: CGPoint(x: 1000, y: 0))
        let backend = SimulatedTopologyBackend(displays: [main, external])

        let original = DisplayModel(backend: backend, defaults: defaults)
        original.saveLayout(named: " Desk ")
        original.saveLayout(named: "desk")
        XCTAssertEqual(original.layoutPresets.count, 1)
        XCTAssertNotNil(original.error)
        backend.reassignID(from: 40001, to: 40002)
        try backend.apply([.origin(40002, CGPoint(x: -1000, y: 0))], scope: .permanently)

        let relaunched = DisplayModel(backend: backend, defaults: defaults)
        let preset = try XCTUnwrap(relaunched.layoutPresets.first)
        XCTAssertEqual(preset.name, "Desk")
        XCTAssertTrue(preset.screens.allSatisfy { $0.mode == nil })
        relaunched.applyLayout(preset)
        XCTAssertNotNil(relaunched.confirmationDeadline)
        XCTAssertEqual(backend.live.first { $0.id == 40002 }?.bounds.origin, CGPoint(x: 1000, y: 0))
        relaunched.revert()
        XCTAssertEqual(backend.live.first { $0.id == 40002 }?.bounds.origin, CGPoint(x: -1000, y: 0))

        backend.removeDisplay(40002)
        relaunched.refresh()
        let calls = backend.applyCalls.count
        relaunched.applyLayout(preset)
        XCTAssertEqual(backend.applyCalls.count, calls)
        XCTAssertNotNil(relaunched.error)
    }

    @MainActor
    func testReconnectAllSkipsAnUnavailableDisplay() async throws {
        let main = SimulatedTopologyBackend.display(id: 40000, uuid: "main", isMain: true)
        let first = SimulatedTopologyBackend.display(id: 40001, uuid: "first")
        let second = SimulatedTopologyBackend.display(id: 40002, uuid: "second")
        let unavailable = SimulatedTopologyBackend.display(id: 40003, uuid: "unavailable")
        let backend = SimulatedTopologyBackend(displays: [main, first, second, unavailable])
        for id in [first.id, second.id, unavailable.id] {
            try backend.setConnected(false, identity: backend.identity(for: id), expectedID: id)
        }
        let model = DisplayModel(backend: backend)
        backend.removeDisplay(unavailable.id)
        model.reconnectAll()
        for _ in 0..<20 where model.changingConnection {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(Array(backend.connectCalls.dropFirst(3)), [true, true])
        XCTAssertTrue(backend.isConnected(first.id))
        XCTAssertTrue(backend.isConnected(second.id))
        XCTAssertEqual(model.disconnectedDisplays.map(\.originalID), [unavailable.id])
    }
}

extension SimulatedTopologyBackendTests {
    @MainActor
    func testScreenModesSwitchAllConnectedDisplays() throws {
        let external = SimulatedTopologyBackend.display(id: 40001, uuid: "external")
        let main = SimulatedTopologyBackend.display(id: 40000, uuid: "main", isMain: true)
        let secondExternal = SimulatedTopologyBackend.display(id: 40002, uuid: "second")
        let backend = SimulatedTopologyBackend(displays: [external, main, secondExternal])
        let model = DisplayModel(backend: backend)

        XCTAssertEqual(ScreenMode.current(for: model.displays), .extend)
        model.applyScreenMode(.mirror)
        XCTAssertEqual(ScreenMode.current(for: model.displays), .mirror)
        XCTAssertEqual(backend.mirrorSource(of: external.id), main.id)
        XCTAssertEqual(backend.mirrorSource(of: secondExternal.id), main.id)
        XCTAssertNotNil(model.confirmationDeadline)
        model.keep()

        model.applyScreenMode(.extend)
        XCTAssertEqual(ScreenMode.current(for: model.displays), .extend)
        XCTAssertNotNil(model.confirmationDeadline)
        model.revert()
        XCTAssertEqual(ScreenMode.current(for: model.displays), .mirror)
        XCTAssertNil(model.confirmationDeadline)
    }
}
