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
