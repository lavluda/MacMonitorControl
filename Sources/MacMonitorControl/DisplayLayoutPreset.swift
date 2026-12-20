import CoreGraphics
import Foundation

struct DisplayLayoutPreset: Codable, Identifiable {
    struct Screen: Codable {
        let uuid: String
        let origin: CGPoint
        let mirrorSource: String?
        let mode: ModeSignature?
    }

    let id: UUID
    let name: String
    let main: String
    let screens: [Screen]

    init(name: String, displays: [Display]) throws {
        guard DisplayTopology(displays).isFullyVerified,
              let main = displays.first(where: \.isMain)?.persistentID else {
            throw LayoutPresetError.unidentifiedDisplays
        }

        let uuids = Dictionary(uniqueKeysWithValues: displays.compactMap { display in
            display.persistentID.map { (display.id, $0) }
        })
        self.id = UUID()
        self.name = name
        self.main = main
        self.screens = try displays.map { display in
            guard let uuid = uuids[display.id] else { throw LayoutPresetError.unidentifiedDisplays }
            let source = uuids[display.mirrorSource]
            guard !display.isMirrored || source != nil else { throw LayoutPresetError.unidentifiedDisplays }
            return Screen(
                uuid: uuid, origin: display.bounds.origin, mirrorSource: source,
                mode: display.isMirrored ? nil : display.currentMode?.signature
            )
        }
    }

    func changes(for displays: [Display], modes: (Display) -> [DisplayMode]) throws -> [DisplayChange] {
        guard DisplayTopology(displays).isFullyVerified else { throw LayoutPresetError.unidentifiedDisplays }
        let displaysByUUID = Dictionary(uniqueKeysWithValues: displays.compactMap { display in
            display.persistentID.map { ($0, display) }
        })
        let uuids = Set(screens.map(\.uuid))
        guard screens.count == uuids.count, uuids == Set(displaysByUUID.keys),
              let mainDisplay = displaysByUUID[main],
              let mainScreen = screens.first(where: { $0.uuid == main }),
              mainScreen.mirrorSource == nil, mainScreen.origin == .zero else {
            throw LayoutPresetError.differentDisplays
        }

        let extended = Set(screens.filter { $0.mirrorSource == nil }.map(\.uuid))
        var unmirrors: [DisplayChange] = []
        var modeChanges: [DisplayChange] = []
        var origins: [CGDirectDisplayID: CGPoint] = [:]
        var mirrors: [DisplayChange] = []
        let coordinateRange = CGFloat(Int32.min)...CGFloat(Int32.max)
        for screen in screens {
            guard let display = displaysByUUID[screen.uuid] else { throw LayoutPresetError.differentDisplays }
            if let source = screen.mirrorSource {
                guard extended.contains(source), let target = displaysByUUID[source] else {
                    throw LayoutPresetError.differentDisplays
                }
                if display.mirrorSource != target.id { mirrors.append(.mirror(display.id, of: target.id)) }
            } else {
                guard coordinateRange.contains(screen.origin.x), coordinateRange.contains(screen.origin.y) else {
                    throw LayoutPresetError.differentDisplays
                }
                if display.isMirrored { unmirrors.append(.mirror(display.id, of: nil)) }
                if let savedMode = screen.mode, display.isMirrored || display.currentMode?.signature != savedMode {
                    guard let availableMode = modes(display).first(where: { $0.signature == savedMode }) else {
                        throw LayoutPresetError.unavailableMode(display.name, savedMode)
                    }
                    modeChanges.append(.mode(display.id, availableMode))
                }
                origins[display.id] = screen.origin
            }
        }
        return unmirrors + modeChanges + DisplayChange.origins(origins, main: mainDisplay.id) + mirrors
    }
}

enum LayoutPresetError: LocalizedError {
    case unidentifiedDisplays, differentDisplays, unreadableStore, duplicateName
    case unavailableMode(String, ModeSignature)

    var errorDescription: String? {
        switch self {
        case .unidentifiedDisplays: return "macOS couldn’t uniquely identify every display in this layout."
        case .differentDisplays: return "Reconnect the same set of displays before applying this layout."
        case .unreadableStore: return "Saved layouts couldn’t be read. The original data was kept."
        case .duplicateName: return "A layout already uses that name. Choose a different name."
        case .unavailableMode(let display, let mode):
            let rate = mode.refreshRate > 0
                ? "\(mode.refreshRate.formatted(.number.precision(.fractionLength(0...2)))) Hz" : "system refresh"
            return "\(display) no longer offers the saved mode (\(mode.width) × \(mode.height), \(rate)). Choose an available mode and save a new layout."
        }
    }
}
