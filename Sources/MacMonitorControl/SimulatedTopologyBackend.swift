import CoreGraphics

/// Scriptable in-memory backend. Never touches a real display. Used by unit tests (and later by a debug launch mode).
///
/// Semantics mirror CoreGraphics: `.forAppOnly` changes affect the live topology only, `.permanently` also updates the
/// saved topology, and `restorePermanentConfiguration()` returns the live topology to the saved one.
/// Display modes cannot be fabricated (they wrap `CGDisplayMode`), so mode steps are recorded but do not change state.
@MainActor
final class SimulatedTopologyBackend: DisplayTopologyBackend {
    struct ApplyCall {
        let changes: [DisplayChange]
        let scope: ConfigScope
    }

    private(set) var live: [Display]
    private(set) var saved: [Display]
    private(set) var applyCalls: [ApplyCall] = []
    private(set) var restoreCalls = 0
    private(set) var connectCalls: [Bool] = []
    private var softDisconnected: Set<CGDirectDisplayID> = []

    /// Return an error to make the n-th (1-based) `apply` call fail. The call then changes nothing.
    var applyError: ((_ call: Int, _ scope: ConfigScope) -> Error?)?
    var restoreError: Error?
    var connectError: Error?

    init(displays: [Display]) {
        live = displays
        saved = displays
    }

    // MARK: Scripting

    func setDisplays(_ displays: [Display]) { live = displays }

    func removeDisplay(_ id: CGDirectDisplayID) { live.removeAll { $0.id == id } }

    func addDisplay(_ display: Display) { live.append(display) }

    /// Simulates macOS handing the same monitor a new runtime ID.
    func reassignID(from old: CGDirectDisplayID, to new: CGDirectDisplayID) {
        live = live.map { $0.id == old ? $0.copy(id: new) : $0 }
    }

    static func display(
        id: CGDirectDisplayID, name: String = "Simulated", uuid: String?, origin: CGPoint = .zero,
        size: CGSize = CGSize(width: 1000, height: 600), isMain: Bool = false, mirrorSource: CGDirectDisplayID = kCGNullDirectDisplay
    ) -> Display {
        Display(
            id: id, name: name, persistentID: uuid, bounds: CGRect(origin: origin, size: size),
            isMain: isMain, isBuiltIn: false, mirrorSource: mirrorSource, currentMode: nil
        )
    }

    // MARK: DisplayTopologyBackend

    func displays() -> [Display] { live.filter { !softDisconnected.contains($0.id) } }

    func modes(for display: Display) -> [DisplayMode] { [] }

    var mainDisplayID: CGDirectDisplayID { live.first(where: \.isMain)?.id ?? kCGNullDirectDisplay }

    func mirrorSource(of id: CGDirectDisplayID) -> CGDirectDisplayID {
        live.first { $0.id == id }?.mirrorSource ?? kCGNullDirectDisplay
    }

    func apply(_ changes: [DisplayChange], scope: ConfigScope) throws {
        applyCalls.append(ApplyCall(changes: changes, scope: scope))
        if let error = applyError?(applyCalls.count, scope) { throw error }
        var next = live
        for change in changes {
            switch change {
            case .mode:
                break
            case .mirror(let id, let source):
                next = next.map { $0.id == id ? $0.copy(mirrorSource: source ?? kCGNullDirectDisplay) : $0 }
            case .origin(let id, let point):
                next = next.map { $0.id == id ? $0.copy(origin: point) : $0 }
            }
        }
        live = next
        if scope == .permanently { saved = next }
    }

    func restorePermanentConfiguration() throws {
        restoreCalls += 1
        if let restoreError { throw restoreError }
        live = saved
    }

    func identity(for id: CGDirectDisplayID) -> DisplayConnection.Identity {
        let display = live.first { $0.id == id }
        return DisplayConnection.Identity(
            uuid: display?.persistentID, vendor: 0, model: 0, serial: 0, isBuiltIn: display?.isBuiltIn ?? false
        )
    }

    func registeredDisplays() throws -> [CGDirectDisplayID: DisplayConnection.Identity] {
        Dictionary(uniqueKeysWithValues: live.map { ($0.id, identity(for: $0.id)) })
    }

    func isConnected(_ id: CGDirectDisplayID) -> Bool {
        live.contains { $0.id == id } && !softDisconnected.contains(id)
    }

    func setConnected(_ connected: Bool, identity: DisplayConnection.Identity, expectedID: CGDirectDisplayID?) throws {
        connectCalls.append(connected)
        if let connectError { throw connectError }
        guard let id = identity.resolve(in: try registeredDisplays()), expectedID == nil || expectedID == id else {
            throw ConnectionError.couldNotLocate
        }
        if connected { softDisconnected.remove(id) } else { softDisconnected.insert(id) }
    }
}

extension Display {
    fileprivate func copy(
        id: CGDirectDisplayID? = nil, origin: CGPoint? = nil, mirrorSource: CGDirectDisplayID? = nil
    ) -> Display {
        Display(
            id: id ?? self.id, name: name, persistentID: persistentID,
            bounds: origin.map { CGRect(origin: $0, size: bounds.size) } ?? bounds,
            isMain: isMain, isBuiltIn: isBuiltIn, mirrorSource: mirrorSource ?? self.mirrorSource, currentMode: currentMode
        )
    }
}
