import CoreGraphics
import XCTest
@testable import MacMonitorControl

/// Deterministic clock: `sleep` suspends until `advance(by:)` moves time past its deadline.
@MainActor
final class FakeClock: TransactionClock {
    private struct Sleeper {
        let id: Int
        let deadline: Date
        let continuation: CheckedContinuation<Void, Error>
    }

    private(set) var now = Date(timeIntervalSince1970: 1_000)
    private var sleepers: [Sleeper] = []
    private var nextID = 0

    var sleeperCount: Int { sleepers.count }

    func sleep(for duration: Duration) async throws {
        try Task.checkCancellation()
        nextID += 1
        let id = nextID
        let deadline = now.addingTimeInterval(Double(duration.components.seconds))
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                sleepers.append(Sleeper(id: id, deadline: deadline, continuation: continuation))
            }
        } onCancel: {
            Task { @MainActor in self.cancel(id) }
        }
    }

    private func cancel(_ id: Int) {
        guard let index = sleepers.firstIndex(where: { $0.id == id }) else { return }
        sleepers.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    /// Lets timer tasks run until exactly `count` sleepers are registered.
    func waitForSleepers(_ count: Int, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<50 { await Task.yield() }  // let cancellations and new timer tasks settle first
        for _ in 0..<500 where sleepers.count != count { await Task.yield() }
        XCTAssertEqual(sleepers.count, count, file: file, line: line)
    }

    func advance(by seconds: Double) async {
        for _ in 0..<50 { await Task.yield() }
        now = now.addingTimeInterval(seconds)
        let due = sleepers.filter { $0.deadline <= now }
        sleepers.removeAll { sleeper in due.contains { $0.id == sleeper.id } }
        due.forEach { $0.continuation.resume() }
        for _ in 0..<50 { await Task.yield() }
    }
}

/// Uses only `SimulatedTopologyBackend` and `FakeClock`; never touches a real display.
@MainActor
final class TransactionCoordinatorTests: XCTestCase {
    private let moveB: [DisplayChange] = [.origin(2, CGPoint(x: -1000, y: 0))]
    private let savedOriginB = CGPoint(x: 1000, y: 0)
    private let quartzFailure = DisplayChangeError.quartz(.failure)

    private var backend: SimulatedTopologyBackend!
    private var clock: FakeClock!
    private var coordinator: TransactionCoordinator!
    private var autoReverts: [TransactionCoordinator.RevertOutcome] = []

    override func setUp() {
        super.setUp()
        backend = SimulatedTopologyBackend(displays: [
            SimulatedTopologyBackend.display(id: 1, uuid: "A", isMain: true),
            SimulatedTopologyBackend.display(id: 2, uuid: "B", origin: CGPoint(x: 1000, y: 0))
        ])
        clock = FakeClock()
        autoReverts = []
        let backend = backend!
        coordinator = TransactionCoordinator(backend: backend, clock: clock) { backend.displays() }
        coordinator.onAutoRevert = { [unowned self] in autoReverts.append($0) }
    }

    private func start(_ changes: [DisplayChange]? = nil) -> TransactionCoordinator.StartResult {
        let known = backend.displays()
        return coordinator.start(targets: known.filter { $0.id == 2 }, known: known, changes: changes ?? moveB)
    }

    private func liveOriginB() -> CGPoint? { backend.displays().first { $0.id == 2 }?.bounds.origin }

    private func assertStarted(_ result: TransactionCoordinator.StartResult, file: StaticString = #filePath, line: UInt = #line) {
        guard case .started = result else { return XCTFail("Expected .started, got \(result)", file: file, line: line) }
    }

    // MARK: Start

    func testStartAppliesAppOnlyPreviewAndSetsDeadline() {
        assertStarted(start())
        XCTAssertEqual(backend.applyCalls.map(\.scope), [.forAppOnly])
        XCTAssertEqual(liveOriginB(), CGPoint(x: -1000, y: 0))
        XCTAssertTrue(coordinator.isActive)
        XCTAssertEqual(coordinator.deadline, clock.now.addingTimeInterval(15))
    }

    func testDoubleStartIsRejectedWithoutTouchingBackend() async {
        assertStarted(start())
        let deadline = coordinator.deadline
        guard case .busy = start([.origin(2, CGPoint(x: 5, y: 5))]) else { return XCTFail("Expected .busy") }
        XCTAssertEqual(backend.applyCalls.count, 1)
        XCTAssertEqual(coordinator.deadline, deadline)
        await clock.waitForSleepers(1)
    }

    func testStartIsRejectedWhenIdentityIsNotVerified() {
        backend.setDisplays([
            SimulatedTopologyBackend.display(id: 1, uuid: "A", isMain: true),
            SimulatedTopologyBackend.display(id: 2, uuid: nil)
        ])
        guard case .rejected = start() else { return XCTFail("Expected .rejected") }
        XCTAssertTrue(backend.applyCalls.isEmpty)
        XCTAssertFalse(coordinator.isActive)
    }

    func testStartIsRejectedWhenKnownTopologyIsStale() {
        let stale = backend.displays()
        backend.reassignID(from: 2, to: 9)
        let result = coordinator.start(targets: [stale[1]], known: stale, changes: moveB)
        guard case .rejected = result else { return XCTFail("Expected .rejected") }
        XCTAssertTrue(backend.applyCalls.isEmpty)
    }

    func testStartApplyFailureLeavesNoPreviewAndNoTimer() async {
        backend.applyError = { [quartzFailure] _, _ in quartzFailure }
        guard case .rejected = start() else { return XCTFail("Expected .rejected") }
        XCTAssertFalse(coordinator.isActive)
        XCTAssertNil(coordinator.deadline)
        await clock.waitForSleepers(0)
    }

    // MARK: Timer

    func testPreviewRevertsAtExactly15Seconds() async {
        assertStarted(start())
        await clock.waitForSleepers(1)

        await clock.advance(by: 14.5)
        XCTAssertTrue(coordinator.isActive, "must not revert before 15 s")
        XCTAssertTrue(autoReverts.isEmpty)

        await clock.advance(by: 0.5)
        XCTAssertFalse(coordinator.isActive)
        XCTAssertEqual(autoReverts.count, 1)
        XCTAssertTrue(autoReverts.first?.restored == true)
        XCTAssertEqual(liveOriginB(), savedOriginB)
        XCTAssertNil(coordinator.deadline)
    }

    func testKeepCancelsTheTimer() async {
        assertStarted(start())
        await clock.waitForSleepers(1)
        guard case .kept = coordinator.keep() else { return XCTFail("Expected .kept") }
        await clock.waitForSleepers(0)
        await clock.advance(by: 30)
        XCTAssertTrue(autoReverts.isEmpty)
        XCTAssertEqual(backend.applyCalls.count, 2)
    }

    // MARK: Keep

    func testKeepAppliesPermanently() {
        assertStarted(start())
        guard case .kept = coordinator.keep() else { return XCTFail("Expected .kept") }
        XCTAssertEqual(backend.applyCalls.map(\.scope), [.forAppOnly, .permanently])
        XCTAssertFalse(coordinator.isActive)
        XCTAssertNil(coordinator.deadline)
        XCTAssertEqual(backend.saved.first { $0.id == 2 }?.bounds.origin, CGPoint(x: -1000, y: 0))
    }

    func testKeepFailureRevertsAndReportsTheKeepError() {
        assertStarted(start())
        backend.applyError = { [quartzFailure] call, _ in call == 2 ? quartzFailure : nil }
        guard case .reverted(let outcome, let message) = coordinator.keep() else { return XCTFail("Expected .reverted") }
        XCTAssertTrue(outcome.restored)
        XCTAssertEqual(message, quartzFailure.localizedDescription)
        XCTAssertFalse(coordinator.isActive)
        XCTAssertEqual(liveOriginB(), savedOriginB)
        XCTAssertEqual(backend.saved.first { $0.id == 2 }?.bounds.origin, savedOriginB, "failed keep must not save anything")
    }

    func testKeepAfterTopologyChangeRevertsInsteadOfSaving() {
        assertStarted(start())
        backend.reassignID(from: 2, to: 9)
        guard case .reverted(_, let message) = coordinator.keep() else { return XCTFail("Expected .reverted") }
        XCTAssertEqual(message, DisplayChangeError.topologyChanged.localizedDescription)
        XCTAssertFalse(backend.applyCalls.contains { $0.scope == .permanently })
        XCTAssertFalse(coordinator.isActive)
    }

    func testKeepWithoutPreviewIsNoOp() {
        guard case .noPreview = coordinator.keep() else { return XCTFail("Expected .noPreview") }
        XCTAssertTrue(backend.applyCalls.isEmpty)
    }

    // MARK: Revert (P0-1)

    func testRevertRestoresExactConfigurationWithoutFallback() throws {
        assertStarted(start())
        let outcome = try XCTUnwrap(coordinator.revert())
        XCTAssertTrue(outcome.restored)
        XCTAssertFalse(outcome.usedFallback)
        XCTAssertNil(outcome.error)
        XCTAssertEqual(backend.restoreCalls, 0)
        XCTAssertEqual(liveOriginB(), savedOriginB)
        XCTAssertFalse(coordinator.isActive)
    }

    func testRevertWithEmptyVerifiedSetFallsBackToPermanentRestore() throws {
        assertStarted(start())
        // Every UUID changes, so no display can be verified.
        backend.setDisplays([
            SimulatedTopologyBackend.display(id: 1, uuid: "X", isMain: true),
            SimulatedTopologyBackend.display(id: 2, uuid: "Y", origin: CGPoint(x: -1000, y: 0))
        ])
        let outcome = try XCTUnwrap(coordinator.revert())
        XCTAssertTrue(outcome.restored)
        XCTAssertTrue(outcome.usedFallback)
        XCTAssertNotNil(outcome.error, "the problem must be surfaced")
        XCTAssertEqual(backend.restoreCalls, 1)
        XCTAssertEqual(backend.applyCalls.count, 1, "no exact restore is attempted with nothing verified")
        XCTAssertFalse(coordinator.isActive)
    }

    func testRevertThatThrowsFallsBackToPermanentRestoreAndSurfacesTheError() throws {
        assertStarted(start())
        backend.applyError = { [quartzFailure] call, _ in call == 2 ? quartzFailure : nil }
        let outcome = try XCTUnwrap(coordinator.revert())
        XCTAssertTrue(outcome.restored)
        XCTAssertTrue(outcome.usedFallback)
        XCTAssertNotNil(outcome.error)
        XCTAssertEqual(backend.restoreCalls, 1)
        XCTAssertEqual(liveOriginB(), savedOriginB)
        XCTAssertFalse(coordinator.isActive)
    }

    func testPreviewIsKeptAndRetriedWhenEveryRestoreFails() async throws {
        assertStarted(start())
        await clock.waitForSleepers(1)
        backend.applyError = { [quartzFailure] call, _ in call >= 2 ? quartzFailure : nil }
        backend.restoreError = quartzFailure

        let outcome = try XCTUnwrap(coordinator.revert())
        XCTAssertFalse(outcome.restored)
        XCTAssertNotNil(outcome.error)
        XCTAssertTrue(coordinator.isActive, "preview must not be cleared when nothing was restored")
        XCTAssertNotNil(coordinator.deadline)
        await clock.waitForSleepers(1)

        backend.applyError = nil
        backend.restoreError = nil
        await clock.advance(by: 15)
        XCTAssertFalse(coordinator.isActive)
        XCTAssertEqual(autoReverts.count, 1)
        XCTAssertTrue(autoReverts.first?.restored == true)
        XCTAssertEqual(liveOriginB(), savedOriginB)
    }

    func testRevertWithoutPreviewIsNoOp() {
        XCTAssertNil(coordinator.revert())
        XCTAssertEqual(backend.restoreCalls, 0)
    }

    // MARK: Topology change during preview

    func testReconcileRevertsOnceWhenADisplayDisappears() throws {
        assertStarted(start())
        XCTAssertNil(coordinator.reconcile(), "unchanged topology needs no action")

        backend.removeDisplay(2)
        let outcome = try XCTUnwrap(coordinator.reconcile())
        XCTAssertTrue(outcome.restored)
        XCTAssertFalse(coordinator.isActive)
        XCTAssertNil(coordinator.reconcile())
        XCTAssertEqual(backend.applyCalls.count, 1, "the remaining display must not get its old mode or origin back")
        XCTAssertEqual(backend.restoreCalls, 1)
        XCTAssertNil(outcome.error, "an unplugged display is not a failed restore")
    }

    func testReconcileDoesNotRetryAFailedRevertInALoop() throws {
        assertStarted(start())
        backend.removeDisplay(2)
        backend.applyError = { [quartzFailure] call, _ in call >= 2 ? quartzFailure : nil }
        backend.restoreError = quartzFailure

        let first = try XCTUnwrap(coordinator.reconcile())
        XCTAssertFalse(first.restored)
        XCTAssertNil(coordinator.reconcile())
        XCTAssertEqual(backend.restoreCalls, 1)
        XCTAssertTrue(coordinator.isActive)
    }

    func testReconcileIgnoresAnEmptyTopology() {
        assertStarted(start())
        backend.setDisplays([])
        XCTAssertNil(coordinator.reconcile())
        XCTAssertTrue(coordinator.isActive)
    }
}
