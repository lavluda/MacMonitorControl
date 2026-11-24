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
    }
}
