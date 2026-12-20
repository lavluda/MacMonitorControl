import ApplicationServices
import Darwin

enum DisplayConnection {
    struct Identity {
        let uuid: String?
        let vendor: UInt32
        let model: UInt32
        let serial: UInt32
        let isBuiltIn: Bool

        init(id: CGDirectDisplayID) {
            self.init(
                uuid: DisplaySystem.persistentID(for: id),
                vendor: CGDisplayVendorNumber(id),
                model: CGDisplayModelNumber(id),
                serial: CGDisplaySerialNumber(id),
                isBuiltIn: CGDisplayIsBuiltin(id) != 0
            )
        }

        init(uuid: String?, vendor: UInt32, model: UInt32, serial: UInt32, isBuiltIn: Bool = false) {
            self.uuid = uuid
            self.vendor = vendor
            self.model = model
            self.serial = serial
            self.isBuiltIn = isBuiltIn
        }

        func resolve(in candidates: [CGDirectDisplayID: Identity]) -> CGDirectDisplayID? {
            let found = matches(in: candidates)
            return found.count == 1 ? found.first : nil
        }

        /// Every candidate this identity could be, in ID order. macOS can keep stale registrations of a
        /// re-plugged monitor that has no UUID, so one monitor may match several IDs.
        func matches(in candidates: [CGDirectDisplayID: Identity]) -> [CGDirectDisplayID] {
            if let uuid {
                let found = candidates.filter { $0.value.uuid == uuid }.keys.sorted()
                if !found.isEmpty { return found }
            }

            guard vendor != 0, model != 0, serial != 0 else { return [] }
            return candidates.filter {
                $0.value.vendor == vendor && $0.value.model == model && $0.value.serial == serial
            }.keys.sorted()
        }
    }

    private typealias GetDisplayList = @convention(c) (
        UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?
    ) -> CGError
    private typealias ConfigureEnabled = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError

    private static let api: (list: GetDisplayList, configure: ConfigureEnabled)? = {
        let path = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
        guard let library = dlopen(path, RTLD_LAZY | RTLD_LOCAL) else { return nil }
        guard let list = dlsym(library, "CGSGetDisplayList"),
              let configure = dlsym(library, "CGSConfigureDisplayEnabled") else {
            dlclose(library)
            return nil
        }
        return (unsafeBitCast(list, to: GetDisplayList.self), unsafeBitCast(configure, to: ConfigureEnabled.self))
    }()

    static var isAvailable: Bool { api != nil }

    static func canDisconnect(_ id: CGDirectDisplayID, desktopIDs: Set<CGDirectDisplayID>) -> Bool {
        desktopIDs.contains { $0 != id }
    }

    static func isConnected(_ id: CGDirectDisplayID) -> Bool {
        CGDisplayIsActive(id) != 0 || CGDisplayIsInMirrorSet(id) != 0
    }

    static func diagnosticLines(
        registered: [CGDirectDisplayID: Identity],
        isConnected: (CGDirectDisplayID) -> Bool
    ) -> [String] {
        registered.sorted { $0.key < $1.key }.map { id, identity in
            let kind = identity.isBuiltIn ? "built-in" : "external"
            let state = isConnected(id) ? "active or mirrored" : "registered, inactive"
            let matches = identity.matches(in: registered).count
            return "Display \(id) (\(kind)): \(state); vendor \(identity.vendor), model \(identity.model), matching registrations \(matches)"
        }
    }

    static func recoverableDisconnectedIDs(
        registered: [CGDirectDisplayID: Identity],
        isConnected: (CGDirectDisplayID) -> Bool
    ) -> Set<CGDirectDisplayID> {
        // One entry per monitor: the lowest ID of a group of matches, and only while none of them is connected.
        Set(registered.compactMap { id, identity -> CGDirectDisplayID? in
            let group = identity.matches(in: registered)
            guard !identity.isBuiltIn, group.first == id, !group.contains(where: isConnected) else { return nil }
            return id
        })
    }

    static func setConnected(_ connected: Bool, identity: Identity, expectedID: CGDirectDisplayID? = nil) throws {
        guard let api else { throw ConnectionError.unavailable }
        // Quartz's online list omits displays that have been disconnected in software.
        let ids = identity.matches(in: try registeredDisplays()).filter {
            (expectedID == nil || expectedID == $0) && CGDisplayIsBuiltin($0) == 0
        }
        guard !ids.isEmpty else { throw ConnectionError.couldNotLocate }

        if connected {
            guard !ids.contains(where: isConnected) else { return }
            // Stale registrations of the same monitor fail to enable, so try each until one does.
            var lastError: Error = ConnectionError.couldNotLocate
            for id in ids {
                do {
                    return try DisplaySystem.configure(.forAppOnly) { config in api.configure(config, id, true) }
                } catch DisplayChangeError.quartz(.illegalArgument) {
                    lastError = ConnectionError.reconnectRejected
                } catch {
                    lastError = error
                }
            }
            throw lastError
        }

        guard ids.count == 1, let id = ids.first else { throw ConnectionError.couldNotLocate }
        guard isConnected(id) else { return }
        let desktopIDs = Set(DisplaySystem.onlineIDs().filter {
            CGDisplayIsActive($0) != 0 && CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay
        })
        guard canDisconnect(id, desktopIDs: desktopIDs) else { throw ConnectionError.lastDisplay }

        try DisplaySystem.configure(.forAppOnly) { config in
            api.configure(config, id, false)
        }
    }

    static func registeredDisplays() throws -> [CGDirectDisplayID: Identity] {
        guard let api else { throw ConnectionError.unavailable }
        var count: UInt32 = 0
        let queried = api.list(0, nil, &count)
        guard queried == .success else { throw DisplayChangeError.quartz(queried) }
        guard count > 0 else { return [:] }

        var ids = [CGDirectDisplayID](repeating: kCGNullDirectDisplay, count: Int(count))
        let read = api.list(count, &ids, &count)
        guard read == .success else { throw DisplayChangeError.quartz(read) }

        let uniqueIDs = Set(ids.prefix(Int(count))).subtracting([kCGNullDirectDisplay])
        return Dictionary(uniqueKeysWithValues: uniqueIDs.map { ($0, Identity(id: $0)) })
    }
}

enum ConnectionError: LocalizedError {
    case unavailable
    case couldNotLocate
    case reconnectRejected
    case lastDisplay
    case stateUnchanged(connected: Bool)

    var errorDescription: String? {
        switch self {
        case .unavailable: "Software disconnect and reconnect are unavailable on this version of macOS."
        case .couldNotLocate: "macOS couldn’t identify the display. Check its cable and input, then refresh the display list."
        case .reconnectRejected: "macOS rejected the reconnect request (1001). The cable state is unknown. Check the cable and monitor input, then try again."
        case .lastDisplay: "Connect another usable display before disconnecting this one."
        case .stateUnchanged(let connected):
            connected ? "macOS didn’t confirm the connection in time. Check the monitor input, then refresh the display list."
                : "The display is still connected to the Mac."
        }
    }
}
