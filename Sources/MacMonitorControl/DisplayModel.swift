import AppKit
import ApplicationServices
import Combine

@MainActor
final class DisplayModel: ObservableObject {
    @Published private(set) var displays: [Display] = []
    @Published private(set) var modes: [DisplayMode] = []
    @Published var selectedID: CGDirectDisplayID? {
        didSet { if selectedID != oldValue { reloadModes() } }
    }
    @Published private(set) var dimming: [CGDirectDisplayID: Double] = [:]
    @Published private(set) var confirmationDeadline: Date?
    @Published var error: String?
    @Published private(set) var shortcutsEnabled = false
    @Published private(set) var disconnectedDisplays: [DisconnectedDisplay] = []
    @Published private(set) var changingConnection = false
    @Published private var aliases = UserDefaults.standard.dictionary(forKey: "displayAliases") as? [String: String] ?? [:]

    struct DisconnectedDisplay: Identifiable {
        let id = UUID()
        let originalID: CGDirectDisplayID
        let name: String
        let identity: DisplayConnection.Identity
        var dimming: Double?
    }

    private struct Preview {
        let topology: DisplayTopology
        let before: [Display]
        let changes: [DisplayChange]
    }

    private let backend: DisplayTopologyBackend
    private let overlays = DisplayOverlays()
    private lazy var shortcuts = GlobalDimmingShortcuts { [weak self] amount in
        self?.changeDimmingForAll(by: amount)
    }
    private var observers = Set<AnyCancellable>()
    private var preview: Preview?
    private var revertTimer: Task<Void, Never>?
    private let dimmingLimit = 0.75

    var selectedDisplay: Display? { displays.first { $0.id == selectedID } }
    var extendedDisplays: [Display] { displays.filter { !$0.isMirrored } }

    init(backend: DisplayTopologyBackend? = nil) {
        self.backend = backend ?? CoreGraphicsBackend()
        refresh()
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &observers)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &observers)
        if UserDefaults.standard.bool(forKey: "globalDimmingShortcuts") {
            setShortcutsEnabled(true)
        }
    }

    func refresh() {
        let previousIDs = Dictionary(uniqueKeysWithValues: displays.map { ($0.id, $0.persistentID) })
        let snapshot = displaySnapshot()
        displays = snapshot.displays
        let topology = DisplayTopology(displays)
        if !displays.contains(where: { $0.id == selectedID }) {
            selectedID = displays.first?.id
        }
        reloadModes()
        dimming = dimming.filter { id, _ in
            displays.contains { $0.id == id && previousIDs[id] == .some($0.persistentID) }
        }
        if !changingConnection {
            disconnectedDisplays.removeAll { display in
                guard let id = display.identity.resolve(in: snapshot.registered),
                      displays.contains(where: { $0.id == id }),
                      backend.isConnected(id) else { return false }
                if dimming[id] == nil, let previous = display.dimming { dimming[id] = previous }
                return true
            }
        }
        updateDimming()

        if let preview, !topology.ids.isEmpty, !preview.topology.matches(topology) {
            revert()
            if error == nil { error = DisplayChangeError.topologyChanged.localizedDescription }
        }
    }

    private func displaySnapshot() -> (displays: [Display], registered: [CGDirectDisplayID: DisplayConnection.Identity]) {
        let online = backend.displays()
        guard !disconnectedDisplays.isEmpty,
              let registered = try? backend.registeredDisplays() else { return (online, [:]) }
        let inactiveIDs = DisplayConnection.softwareDisconnectedIDs(
            disconnectedDisplays.map(\.identity), registered: registered, isConnected: backend.isConnected
        )
        return (online.filter { !inactiveIDs.contains($0.id) }, registered)
    }

    func identify() {
        overlays.showNotices(Dictionary(uniqueKeysWithValues: displays.enumerated().compactMap { index, display in
            guard !display.isMirrored else { return nil }
            return (display.id, "\(index + 1)  \(name(for: display))")
        }))
    }

    func name(for display: Display) -> String {
        let alias = alias(for: display)
        return alias.isEmpty ? display.name : alias
    }

    func alias(for display: Display) -> String {
        aliasKey(for: display).flatMap { aliases[$0] } ?? ""
    }

    func canRename(_ display: Display) -> Bool { aliasKey(for: display) != nil }

    func rename(_ display: Display, to name: String) {
        guard let key = aliasKey(for: display) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        aliases[key] = trimmed.isEmpty ? nil : String(trimmed.prefix(64))
        UserDefaults.standard.set(aliases, forKey: "displayAliases")
    }

    func setShortcutsEnabled(_ enabled: Bool) {
        if enabled {
            guard shortcuts.register() else {
                error = "The dimming shortcuts are already in use or unavailable."
                return
            }
        } else {
            shortcuts.unregister()
        }
        shortcutsEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "globalDimmingShortcuts")
    }

    func resetDimming() {
        dimming.removeAll()
        for index in disconnectedDisplays.indices { disconnectedDisplays[index].dimming = nil }
        updateDimming()
    }

    private func updateDimming() {
        let extendedIDs = Set(extendedDisplays.map(\.id))
        overlays.updateDimming(dimming.filter { extendedIDs.contains($0.key) })
    }

    private func aliasKey(for display: Display) -> String? {
        guard let key = display.persistentID,
              displays.filter({ $0.persistentID == key }).count == 1 else { return nil }
        return key
    }

    func setDimming(_ amount: Double, display id: CGDirectDisplayID) {
        guard extendedDisplays.contains(where: { $0.id == id }) else { return }
        dimming[id] = min(max(amount, 0), dimmingLimit)
        updateDimming()
    }

    func changeDimmingForAll(by amount: Double) {
        guard !extendedDisplays.isEmpty else { return }
        var messages: [CGDirectDisplayID: String] = [:]
        for display in extendedDisplays {
            let level = min(max(dimming[display.id, default: 0] + amount, 0), dimmingLimit)
            dimming[display.id] = level
            messages[display.id] = "Software dimming  \(level.formatted(.percent.precision(.fractionLength(0))))"
        }
        updateDimming()
        overlays.showNotices(messages)
    }

    func selectMode(_ mode: DisplayMode, for display: Display) {
        startPreview(targets: [display], changes: [.mode(display.id, mode)])
    }

    func makeMain(_ display: Display) {
        let origins = DisplayLayout.rebase(frames, main: display.id)
        applyOrigins(origins, main: display.id, targets: [display])
    }

    func arrange(_ display: Display, beside anchor: Display, position: DisplayPosition) {
        do {
            let main = backend.mainDisplayID
            let origins = try DisplayLayout.origins(frames, moving: display.id, beside: anchor.id, position: position, main: main)
            applyOrigins(origins, main: main, targets: [display, anchor])
        } catch {
            self.error = error.localizedDescription
        }
    }

    func mirror(_ display: Display, source: Display?) {
        let targets = [display, source].compactMap { $0 }
        startPreview(targets: targets, changes: [.mirror(display.id, of: source?.id)])
    }

    func disconnect(_ display: Display) {
        let identity = backend.identity(for: display.id)
        guard let uuid = display.persistentID, identity.uuid == uuid else {
            error = ConnectionError.couldNotLocate.localizedDescription
            refresh()
            return
        }
        let device = DisconnectedDisplay(
            originalID: display.id, name: name(for: display), identity: identity, dimming: dimming[display.id]
        )
        changeConnection(of: device, connected: false)
    }

    func reconnect(_ display: DisconnectedDisplay) {
        changeConnection(of: display, connected: true)
    }

    private func changeConnection(of display: DisconnectedDisplay, connected: Bool) {
        guard preview == nil, !changingConnection else { return }
        changingConnection = true
        error = nil

        Task {
            defer {
                changingConnection = false
                refresh()
            }

            do {
                try backend.setConnected(
                    connected, identity: display.identity, expectedID: connected ? nil : display.originalID
                )
                if !connected { disconnectedDisplays.append(display) }

                for attempt in 0...8 {
                    let candidates = try backend.registeredDisplays()
                    let currentID = display.identity.resolve(in: candidates)
                    if connected, let currentID, backend.isConnected(currentID) {
                        selectedID = currentID
                        return
                    }
                    if !connected, !backend.isConnected(currentID ?? display.originalID) { return }
                    if attempt < 8 { try await Task.sleep(for: .milliseconds(250)) }
                }
                throw ConnectionError.stateUnchanged(connected: connected)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func keep() {
        guard let preview else { return }
        guard preview.topology.matches(DisplayTopology(displaySnapshot().displays)) else {
            revert()
            if error == nil { error = DisplayChangeError.topologyChanged.localizedDescription }
            return
        }
        do {
            try backend.apply(preview.changes, scope: .permanently)
            finishPreview()
            refresh()
        } catch {
            revert()
            if self.error == nil { self.error = error.localizedDescription }
        }
    }

    func revert() {
        guard let preview else { return }
        finishPreview()
        let verified = preview.topology.verifiedIDs(in: DisplayTopology(displaySnapshot().displays))
        let previous = preview.before.filter { verified.contains($0.id) }
        let extended = previous.filter { !$0.isMirrored || !verified.contains($0.mirrorSource) }
        let main = extended.first(where: \.isMain) ?? extended.first
        let originalFrames = Dictionary(uniqueKeysWithValues: extended.map { ($0.id, $0.bounds) })
        let origins = main.map { DisplayLayout.rebase(originalFrames, main: $0.id) } ?? [:]
        guard !previous.isEmpty else { return }

        do {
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
            try backend.apply(changes, scope: .forAppOnly)
        } catch {
            self.error = "The preview could not be restored. Quit Mac Monitor Control to end its temporary configuration."
        }
        refresh()
    }

    private var frames: [CGDirectDisplayID: CGRect] {
        Dictionary(uniqueKeysWithValues: extendedDisplays.map { ($0.id, $0.bounds) })
    }

    private func reloadModes() {
        modes = selectedDisplay.map(backend.modes(for:)) ?? []
    }

    private func applyOrigins(_ origins: [CGDirectDisplayID: CGPoint], main: CGDirectDisplayID, targets: [Display]) {
        guard !origins.isEmpty else { return }
        startPreview(targets: targets, changes: DisplayChange.origins(origins, main: main))
    }

    private func startPreview(targets: [Display], changes: [DisplayChange]) {
        guard preview == nil, !changingConnection else { return }
        error = nil
        let before = displaySnapshot().displays
        let topology = DisplayTopology(before)
        guard topology.isFullyVerified else {
            error = DisplayChangeError.unverifiedIdentity.localizedDescription
            refresh()
            return
        }
        let targetTopology = DisplayTopology(targets)
        guard topology.matches(DisplayTopology(displays)),
              targetTopology.verifiedIDs(in: topology) == targetTopology.ids else {
            error = DisplayChangeError.topologyChanged.localizedDescription
            refresh()
            return
        }

        do {
            try backend.apply(changes, scope: .forAppOnly)
            preview = Preview(topology: topology, before: before, changes: changes)
            confirmationDeadline = Date().addingTimeInterval(15)
            revertTimer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled else { return }
                self?.revert()
            }
            refresh()
        } catch {
            self.error = error.localizedDescription
            refresh()
        }
    }

    private func finishPreview() {
        revertTimer?.cancel()
        revertTimer = nil
        confirmationDeadline = nil
        preview = nil
    }
}
