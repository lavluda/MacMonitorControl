import CoreGraphics
import Foundation

struct DisplayLayoutPreset: Codable, Identifiable {
    struct Screen: Codable {
        let uuid: String
        let origin: CGPoint
        let mirrorSource: String?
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
            return Screen(uuid: uuid, origin: display.bounds.origin, mirrorSource: source)
        }
    }

    func changes(for displays: [Display]) throws -> [DisplayChange] {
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
                origins[display.id] = screen.origin
            }
        }
        return unmirrors + DisplayChange.origins(origins, main: mainDisplay.id) + mirrors
    }
}

enum LayoutPresetError: LocalizedError {
    case unidentifiedDisplays, differentDisplays, unreadableStore, duplicateName

    var errorDescription: String? {
        switch self {
        case .unidentifiedDisplays: "macOS couldn’t uniquely identify every display in this layout."
        case .differentDisplays: "Reconnect the same set of displays before applying this layout."
        case .unreadableStore: "Saved layouts couldn’t be read. The original data was kept."
        case .duplicateName: "A layout already uses that name. Choose a different name."
        }
    }
}
