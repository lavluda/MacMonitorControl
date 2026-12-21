import AppKit
import Carbon
import Combine

struct DisplayGroup: Codable, Identifiable {
    let id: UUID
    let name: String
    let members: Set<String>
}

@MainActor
final class DisplayGroups: ObservableObject {
    @Published private(set) var groups: [DisplayGroup] = []
    @Published private(set) var selectedID: UUID?
    @Published private(set) var shortcutsEnabled = false
    @Published var error: String?

    private let model: DisplayModel
    private let controls: MonitorControls
    private let defaults: UserDefaults
    private var storeReadable = true
    private static let storeKey = "displayGroups.v1"
    private static let selectedKey = "selectedDisplayGroup"
    private static let shortcutsKey = "displayGroupShortcuts"
    private lazy var shortcuts = GlobalShortcuts(
        signature: 0x4D4D4347,
        codes: [kVK_LeftArrow, kVK_RightArrow, kVK_DownArrow, kVK_UpArrow],
        modifiers: controlKey | optionKey | cmdKey
    ) { [weak self] key in
        guard let self, self.shortcutsEnabled else { return }
        self.handleShortcut(key)
    }

    init(model: DisplayModel, controls: MonitorControls, defaults: UserDefaults = .standard) {
        self.model = model
        self.controls = controls
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storeKey) {
            do {
                groups = try JSONDecoder().decode([DisplayGroup].self, from: data)
            } catch {
                storeReadable = false
                self.error = "Saved display groups couldn’t be read. The original data was kept."
            }
        }
        if let value = defaults.string(forKey: Self.selectedKey),
           let id = UUID(uuidString: value), groups.contains(where: { $0.id == id }) {
            selectedID = id
        }
        if defaults.bool(forKey: Self.shortcutsKey) { setShortcutsEnabled(true) }
    }

    var selected: DisplayGroup? { groups.first { $0.id == selectedID } }
    var eligibleDisplays: [Display] { model.displays.filter(model.canRename) }
    var onlineMembers: [Display] {
        guard let selected else { return [] }
        return onlineMembers(of: selected)
    }

    private func onlineMembers(of group: DisplayGroup) -> [Display] {
        eligibleDisplays.filter { $0.persistentID.map(group.members.contains) == true }
    }
    var brightnessMembers: [Display] {
        onlineMembers.filter { controls.videoLevels[.brightness]?[$0.id] != nil }
    }
    var dimmingMembers: [Display] { onlineMembers.filter { !$0.isMirrored } }

    private var isBusy: Bool {
        model.confirmationDeadline != nil || model.changingConnection || controls.switchingInput
    }

    func select(_ group: DisplayGroup?) {
        selectedID = group?.id
        defaults.set(selectedID?.uuidString, forKey: Self.selectedKey)
    }

    @discardableResult
    func save(name: String, members: Set<String>, editing id: UUID? = nil) -> Bool {
        let name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        let existing = groups.first { $0.id == id }
        let eligibleIDs = Set(eligibleDisplays.compactMap(\.persistentID))
        let members = members.intersection(eligibleIDs.union(existing?.members ?? []))
        guard !name.isEmpty, !members.isEmpty else {
            error = "Enter a group name and choose at least one display."
            return false
        }
        guard !groups.contains(where: { $0.id != id && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
            error = "A display group already uses that name."
            return false
        }
        let group = DisplayGroup(id: existing?.id ?? UUID(), name: name, members: members)
        guard persist(groups.filter { $0.id != group.id } + [group]) else { return false }
        select(group)
        return true
    }

    func delete(_ group: DisplayGroup) {
        if persist(groups.filter { $0.id != group.id }), selectedID == group.id { select(nil) }
    }

    private func persist(_ updated: [DisplayGroup]) -> Bool {
        guard storeReadable else {
            error = "Saved display groups couldn’t be read. The original data was kept."
            return false
        }
        let sorted = updated.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        do {
            defaults.set(try JSONEncoder().encode(sorted), forKey: Self.storeKey)
            groups = sorted
            error = nil
            return true
        } catch {
            self.error = "Couldn’t save the display groups."
            return false
        }
    }

    var brightness: Double {
        let levels = brightnessMembers.compactMap { display -> Double? in
            guard let level = controls.videoLevels[.brightness]?[display.id] else { return nil }
            return Double(controls.videoValue(.brightness, display: display.id)) / Double(level.maximum)
        }
        return levels.isEmpty ? 0 : levels.reduce(0, +) / Double(levels.count)
    }

    var dimming: Double {
        let members = dimmingMembers
        return members.isEmpty ? 0 : members.reduce(0) { $0 + model.dimming[$1.id, default: 0] } / Double(members.count)
    }

    func setBrightness(_ amount: Double) {
        guard !isBusy else { return }
        let fraction = min(max(amount, 0), 1)
        for display in brightnessMembers {
            guard let level = controls.videoLevels[.brightness]?[display.id] else { continue }
            controls.setVideoValue(.brightness, to: Int((fraction * Double(level.maximum)).rounded()), display: display.id)
        }
    }

    func setDimming(_ amount: Double) {
        if let selected { setDimming(amount, for: selected) }
    }

    @discardableResult
    func setDimming(_ amount: Double, for group: DisplayGroup) -> Bool {
        guard !isBusy else { return false }
        let ids = Set(onlineMembers(of: group).filter { !$0.isMirrored }.map(\.id))
        guard !ids.isEmpty else { return false }
        model.setDimming(amount, displays: ids)
        return true
    }

    func setShortcutsEnabled(_ enabled: Bool) {
        if enabled {
            guard shortcuts.register() else {
                error = "The display group shortcuts are already in use or unavailable."
                return
            }
        } else {
            shortcuts.unregister()
        }
        shortcutsEnabled = enabled
        defaults.set(enabled, forKey: Self.shortcutsKey)
    }

    func handleShortcut(_ key: UInt32) {
        switch key {
        case 1: setBrightness(brightness - 0.05)
        case 2: setBrightness(brightness + 0.05)
        case 3: setDimming(dimming - 0.05)
        case 4: setDimming(dimming + 0.05)
        default: break
        }
    }
}
