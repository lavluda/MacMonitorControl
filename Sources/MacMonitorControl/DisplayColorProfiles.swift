import AppKit
import ColorSync
import Combine
import CoreGraphics

struct DisplayColorProfile: Identifiable, Sendable {
    let url: URL
    let name: String

    var id: URL { url }

    static func installed() -> [DisplayColorProfile] {
        var profiles: [URL: DisplayColorProfile] = [:]
        let options = [kColorSyncWaitForCacheReply!.takeUnretainedValue() as String: true]
        withUnsafeMutablePointer(to: &profiles) { storage in
            ColorSyncIterateInstalledProfilesWithOptions({ info, context in
                guard let context, let values = info as? [String: Any],
                      values[kColorSyncProfileClass!.takeUnretainedValue() as String] as? String == "mntr",
                      let url = values[kColorSyncProfileURL!.takeUnretainedValue() as String] as? URL,
                      url.isFileURL else { return true }
                let name = values[kColorSyncProfileDescription!.takeUnretainedValue() as String] as? String
                    ?? url.deletingPathExtension().lastPathComponent
                context.assumingMemoryBound(to: [URL: DisplayColorProfile].self).pointee[url] = .init(url: url, name: name)
                return true
            }, nil, storage, options as CFDictionary, nil)
        }
        return profiles.values.sorted {
            let comparison = $0.name.localizedStandardCompare($1.name)
            return comparison == .orderedSame ? $0.url.path < $1.url.path : comparison == .orderedAscending
        }
    }
}

@MainActor
final class DisplayColorProfiles: ObservableObject {
    @Published private(set) var profiles: [DisplayColorProfile] = []
    @Published private(set) var current: URL?
    @Published private(set) var displayID: CGDirectDisplayID?
    @Published private(set) var isLoading = false
    @Published var error: String?

    private static let favoritesKey = "displayColorProfileFavorites"
    private let defaults: UserDefaults
    @Published private var favorites: [String: [String]]
    private var requestID = UUID()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        favorites = defaults.dictionary(forKey: Self.favoritesKey) as? [String: [String]] ?? [:]
    }

    func isFavorite(_ profile: DisplayColorProfile, for display: Display) -> Bool {
        guard let id = display.persistentID else { return false }
        return favorites[id]?.contains(profile.url.absoluteString) == true
    }

    func toggleFavorite(_ profile: DisplayColorProfile, for display: Display) {
        guard let id = display.persistentID else { return }
        if isFavorite(profile, for: display) {
            favorites[id]?.removeAll { $0 == profile.url.absoluteString }
        } else {
            favorites[id, default: []].append(profile.url.absoluteString)
        }
        defaults.set(favorites, forKey: Self.favoritesKey)
    }

    func load(for display: Display) async {
        let request = UUID()
        requestID = request
        error = nil
        isLoading = true
        displayID = nil
        defer { if requestID == request { isLoading = false } }
        let installed = await Task.detached(priority: .userInitiated) { DisplayColorProfile.installed() }.value
        guard requestID == request else { return }
        do {
            current = try Self.customProfile(for: display)
            profiles = installed
            if let current, !profiles.contains(where: { $0.url == current }) {
                profiles.insert(DisplayColorProfile(url: current, name: current.deletingPathExtension().lastPathComponent), at: 0)
            }
            displayID = display.id
        } catch {
            self.error = error.localizedDescription
        }
    }

    func apply(_ profile: DisplayColorProfile?, to display: Display) async {
        guard displayID == display.id, !isLoading,
              profile == nil || profiles.contains(where: { $0.url == profile?.url }) else { return }
        error = nil
        isLoading = true
        defer { isLoading = false }
        do {
            try Self.setCustomProfile(profile?.url, for: display)
            for _ in 0..<5 {
                current = try Self.customProfile(for: display)
                if current == profile?.url { return }
                try await Task.sleep(for: .milliseconds(150))
            }
            error = "macOS didn’t confirm the selected color profile."
        } catch {
            self.error = error.localizedDescription
        }
    }

    private static var deviceClass: CFString { kColorSyncDisplayDeviceClass!.takeUnretainedValue() }
    private static var defaultKey: String { kColorSyncDeviceDefaultProfileID!.takeUnretainedValue() as String }

    private static func deviceID(for display: Display) throws -> CFUUID {
        guard !display.isMirrored, CGDisplayIsActive(display.id) != 0,
              let expected = display.persistentID,
              let uuid = CGDisplayCreateUUIDFromDisplayID(display.id)?.takeRetainedValue(),
              CFUUIDCreateString(nil, uuid) as String == expected else {
            throw ProfileError.unavailable
        }
        return uuid
    }

    static func customProfile(for display: Display) throws -> URL? {
        let uuid = try deviceID(for: display)
        guard let info = ColorSyncDeviceCopyDeviceInfo(deviceClass, uuid)?.takeRetainedValue() as? [String: Any] else {
            throw ProfileError.unavailable
        }
        let factory = info[kColorSyncFactoryProfiles!.takeUnretainedValue() as String] as? NSDictionary
        let custom = info[kColorSyncCustomProfiles!.takeUnretainedValue() as String] as? NSDictionary
        if let defaultID = factory?[defaultKey], let url = custom?.object(forKey: defaultID) as? URL { return url }
        return custom?[defaultKey] as? URL
    }

    static func setCustomProfile(_ url: URL?, for display: Display) throws {
        let uuid = try deviceID(for: display)
        let value: Any
        if let url { value = url as CFURL } else { value = kCFNull! }
        guard ColorSyncDeviceSetCustomProfiles(deviceClass, uuid, [defaultKey: value] as CFDictionary) else {
            throw ProfileError.rejected
        }
    }

    private enum ProfileError: LocalizedError {
        case unavailable, rejected
        var errorDescription: String? {
            switch self {
            case .unavailable: "ColorSync couldn’t verify this display."
            case .rejected: "macOS declined the color profile change for this display."
            }
        }
    }
}
