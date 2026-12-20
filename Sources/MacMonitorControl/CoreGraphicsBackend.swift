import CoreGraphics

/// Real backend: talks to WindowServer through CoreGraphics (and SkyLight for software disconnect).
@MainActor
final class CoreGraphicsBackend: DisplayTopologyBackend {
    func displays() -> [Display] { DisplaySystem.displays() }

    func modes(for display: Display) -> [DisplayMode] { DisplaySystem.modes(for: display) }

    var mainDisplayID: CGDirectDisplayID { CGMainDisplayID() }

    func mirrorSource(of id: CGDirectDisplayID) -> CGDirectDisplayID { CGDisplayMirrorsDisplay(id) }

    func apply(_ changes: [DisplayChange], scope: ConfigScope) throws {
        try DisplaySystem.configure(scope == .permanently ? .permanently : .forAppOnly) { config in
            for change in changes {
                let result: CGError
                switch change {
                case .mode(let id, let mode):
                    result = CGConfigureDisplayWithDisplayMode(config, id, mode.value, nil)
                case .mirror(let id, let source):
                    result = CGConfigureDisplayMirrorOfDisplay(config, id, source ?? kCGNullDirectDisplay)
                case .origin(let id, let point):
                    result = DisplaySystem.origin(point, display: id, in: config)
                }
                if result != .success { return result }
            }
            return .success
        }
    }

    func restorePermanentConfiguration() throws {
        CGRestorePermanentDisplayConfiguration()
    }

    func identity(for id: CGDirectDisplayID) -> DisplayConnection.Identity { .init(id: id) }

    func registeredDisplays() throws -> [CGDirectDisplayID: DisplayConnection.Identity] {
        try DisplayConnection.registeredDisplays()
    }

    func isConnected(_ id: CGDirectDisplayID) -> Bool { DisplayConnection.isConnected(id) }

    func setConnected(_ connected: Bool, identity: DisplayConnection.Identity, expectedID: CGDirectDisplayID?) throws {
        try DisplayConnection.setConnected(connected, identity: identity, expectedID: expectedID)
    }
}
