import CoreGraphics

/// How long a display configuration lasts. `forAppOnly` ends when the app quits; `permanently` is saved for the user.
enum ConfigScope: Equatable {
    case forAppOnly
    case permanently
}

/// One step of a display configuration transaction. Steps are applied in order inside a single transaction.
enum DisplayChange {
    case mode(CGDirectDisplayID, DisplayMode)
    case mirror(CGDirectDisplayID, of: CGDirectDisplayID?)
    case origin(CGDirectDisplayID, CGPoint)

    /// Origin steps with the main display last, so the main origin is never moved before the others.
    static func origins(_ origins: [CGDirectDisplayID: CGPoint], main: CGDirectDisplayID?) -> [DisplayChange] {
        var steps = origins.keys.sorted().filter { $0 != main }.compactMap { id in
            origins[id].map { DisplayChange.origin(id, $0) }
        }
        if let main, let origin = origins[main] { steps.append(.origin(main, origin)) }
        return steps
    }
}

enum ScreenMode: String, CaseIterable {
    case extend = "Extend"
    case mirror = "Mirror"

    static func current(for displays: [Display]) -> ScreenMode? {
        guard displays.count > 1 else { return nil }
        if displays.allSatisfy({ !$0.isMirrored }) { return .extend }
        let independent = displays.filter { !$0.isMirrored }
        if independent.count == 1, let source = independent.first,
           displays.allSatisfy({ $0.id == source.id || $0.mirrorSource == source.id }) {
            return .mirror
        }
        return nil
    }

    func changes(for displays: [Display]) -> [DisplayChange] {
        switch self {
        case .extend:
            return displays.filter(\.isMirrored).map { .mirror($0.id, of: nil) }
        case .mirror:
            let source = displays.first { $0.isMain && !$0.isMirrored } ?? displays.first { !$0.isMirrored }
            guard let source else { return [] }
            return displays.filter { $0.id != source.id && $0.mirrorSource != source.id }
                .map { .mirror($0.id, of: source.id) }
        }
    }
}

/// Everything DisplayModel and TransactionCoordinator need from the display system.
/// The real implementation is `CoreGraphicsBackend`; tests use `SimulatedTopologyBackend`.
@MainActor
protocol DisplayTopologyBackend: AnyObject {
    // Topology
    func displays() -> [Display]
    func modes(for display: Display) -> [DisplayMode]
    var mainDisplayID: CGDirectDisplayID { get }
    func mirrorSource(of id: CGDirectDisplayID) -> CGDirectDisplayID

    // Configuration
    func apply(_ changes: [DisplayChange], scope: ConfigScope) throws
    /// Discards app-only configuration and returns to the saved (permanent) configuration.
    func restorePermanentConfiguration() throws

    // Software connection (private API on the real backend)
    func identity(for id: CGDirectDisplayID) -> DisplayConnection.Identity
    func registeredDisplays() throws -> [CGDirectDisplayID: DisplayConnection.Identity]
    func isConnected(_ id: CGDirectDisplayID) -> Bool
    func setConnected(_ connected: Bool, identity: DisplayConnection.Identity, expectedID: CGDirectDisplayID?) throws
}
