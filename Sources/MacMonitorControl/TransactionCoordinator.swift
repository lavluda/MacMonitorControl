import CoreGraphics
import Foundation

/// Time source for the preview countdown. Injected so tests can run the 15 s timer instantly.
@MainActor
protocol TransactionClock {
    var now: Date { get }
    func sleep(for duration: Duration) async throws
}

struct SystemTransactionClock: TransactionClock {
    var now: Date { Date() }
    func sleep(for duration: Duration) async throws { try await Task.sleep(for: duration) }
}

/// Owns the preview / keep / revert state machine for display configuration changes.
///
/// A change is first applied `.forAppOnly` (a preview). The user then keeps it (applied `.permanently`) or it is reverted,
/// automatically after `timeout`. Invariants:
/// - Only one preview exists at a time.
/// - The preview is cleared only after a restore actually succeeded. If the exact restore fails (or no display can be
///   verified), the coordinator falls back to `restorePermanentConfiguration()`. If that fails too, the preview stays
///   active, the countdown restarts and the revert is retried.
/// - If a display from the preview is gone, the saved configuration for the remaining displays is restored instead.
/// - Every failure is reported in the returned outcome; nothing is dropped silently.
@MainActor
final class TransactionCoordinator {
    static let defaultTimeout: Duration = .seconds(15)

    struct Preview {
        let topology: DisplayTopology
        let before: [Display]
        let changes: [DisplayChange]
    }

    enum StartResult {
        case started
        case busy
        case rejected(Error)
    }

    struct RevertOutcome {
        /// The pre-preview configuration is back and the preview was cleared.
        let restored: Bool
        /// The exact restore was not possible or no longer applies, and `restorePermanentConfiguration()` was used (or attempted).
        let usedFallback: Bool
        /// User-facing description of what went wrong, nil when the restore did what was intended.
        let error: String?
    }

    enum KeepResult {
        case noPreview
        case kept
        case reverted(RevertOutcome, message: String)
    }

    private let backend: DisplayTopologyBackend
    private let clock: TransactionClock
    private let timeout: Duration
    private let visibleDisplays: () -> [Display]
    var onAutoRevert: ((RevertOutcome) -> Void)?

    private(set) var preview: Preview?
    private(set) var deadline: Date?
    private var timer: Task<Void, Never>?
    private var timerGeneration = 0
    private var reconcileFailed = false

    var isActive: Bool { preview != nil }

    init(
        backend: DisplayTopologyBackend,
        clock: TransactionClock? = nil,
        timeout: Duration = TransactionCoordinator.defaultTimeout,
        visibleDisplays: @escaping () -> [Display]
    ) {
        self.backend = backend
        self.clock = clock ?? SystemTransactionClock()
        self.timeout = timeout
        self.visibleDisplays = visibleDisplays
    }

    // MARK: Start

    /// Applies `changes` as an app-only preview. `known` is the display list the user was looking at when they acted.
    func start(targets: [Display], known: [Display], changes: [DisplayChange]) -> StartResult {
        guard preview == nil else { return .busy }
        let before = visibleDisplays()
        let topology = DisplayTopology(before)
        guard topology.isFullyVerified else { return .rejected(DisplayChangeError.unverifiedIdentity) }
        let targetTopology = DisplayTopology(targets)
        guard topology.matches(DisplayTopology(known)),
              targetTopology.verifiedIDs(in: topology) == targetTopology.ids else {
            return .rejected(DisplayChangeError.topologyChanged)
        }
        do {
            try backend.apply(changes, scope: .forAppOnly)
        } catch {
            return .rejected(error)
        }
        preview = Preview(topology: topology, before: before, changes: changes)
        reconcileFailed = false
        armTimer()
        return .started
    }

    // MARK: Keep

    func keep() -> KeepResult {
        guard let preview else { return .noPreview }
        guard preview.topology.matches(DisplayTopology(visibleDisplays())) else {
            let outcome = revert() ?? RevertOutcome(restored: true, usedFallback: false, error: nil)
            return .reverted(outcome, message: outcome.error ?? DisplayChangeError.topologyChanged.localizedDescription)
        }
        do {
            try backend.apply(preview.changes, scope: .permanently)
        } catch {
            let outcome = revert() ?? RevertOutcome(restored: true, usedFallback: false, error: nil)
            return .reverted(outcome, message: outcome.error ?? error.localizedDescription)
        }
        finishPreview()
        return .kept
    }

    // MARK: Revert

    /// Restores the configuration from before the preview. Returns nil when there is no preview.
    @discardableResult
    func revert() -> RevertOutcome? {
        guard let preview else { return nil }
        stopTimer()

        let verified = preview.topology.verifiedIDs(in: DisplayTopology(visibleDisplays()))
        let previous = preview.before.filter { verified.contains($0.id) }

        var primaryFailure: String?
        if previous.isEmpty {
            primaryFailure = "No display could be verified after the change, so the saved display configuration was restored instead."
        } else if verified == preview.topology.ids {
            // With a display gone, the old modes and origins no longer apply: macOS has a saved setup for what is left.
            do {
                try backend.apply(restoreChanges(for: previous, verified: verified), scope: .forAppOnly)
                finishPreview()
                return RevertOutcome(restored: true, usedFallback: false, error: nil)
            } catch {
                primaryFailure = "The preview could not be restored exactly (\(error.localizedDescription)) so the saved display configuration was restored instead."
            }
        }

        do {
            try backend.restorePermanentConfiguration()
            finishPreview()
            return RevertOutcome(restored: true, usedFallback: true, error: primaryFailure)
        } catch {
            armTimer()
            return RevertOutcome(
                restored: false, usedFallback: true,
                error: "The preview could not be restored. Quit Mac Monitor Control to end its temporary configuration."
            )
        }
    }

    /// Call after the display topology changed. Reverts once if it no longer matches the preview.
    /// Returns nil when nothing needed to happen. A failed revert is not retried here (the countdown retries it).
    func reconcile() -> RevertOutcome? {
        guard let preview, !reconcileFailed else { return nil }
        let topology = DisplayTopology(visibleDisplays())
        guard !topology.ids.isEmpty, !preview.topology.matches(topology) else { return nil }
        let outcome = revert()
        if outcome?.restored == false { reconcileFailed = true }
        return outcome
    }

    // MARK: Internals

    private func restoreChanges(for previous: [Display], verified: Set<CGDirectDisplayID>) -> [DisplayChange] {
        let extended = previous.filter { !$0.isMirrored || !verified.contains($0.mirrorSource) }
        let main = extended.first(where: \.isMain) ?? extended.first
        let originalFrames = Dictionary(uniqueKeysWithValues: extended.map { ($0.id, $0.bounds) })
        let origins = main.map { DisplayLayout.rebase(originalFrames, main: $0.id) } ?? [:]

        var changes: [DisplayChange] = []
        for display in previous where backend.mirrorSource(of: display.id) != kCGNullDirectDisplay {
            changes.append(.mirror(display.id, of: nil))
        }
        for display in extended {
            if let mode = display.currentMode { changes.append(.mode(display.id, mode)) }
        }
        changes += DisplayChange.origins(origins, main: main?.id)
        for display in previous where display.isMirrored && verified.contains(display.mirrorSource) {
            changes.append(.mirror(display.id, of: display.mirrorSource))
        }
        return changes
    }

    private func armTimer() {
        timer?.cancel()
        timerGeneration += 1
        let generation = timerGeneration
        let clock = clock
        let timeout = timeout
        deadline = clock.now.addingTimeInterval(Double(timeout.components.seconds))
        timer = Task { [weak self] in
            try? await clock.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            self?.timerFired(generation)
        }
    }

    private func timerFired(_ generation: Int) {
        guard generation == timerGeneration, preview != nil, let outcome = revert() else { return }
        onAutoRevert?(outcome)
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
        timerGeneration += 1
    }

    private func finishPreview() {
        stopTimer()
        deadline = nil
        preview = nil
        reconcileFailed = false
    }
}
