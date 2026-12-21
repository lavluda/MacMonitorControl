import AppKit
import ApplicationServices
import Carbon
import Combine
import IOKit.pwr_mgt
import OSLog

@MainActor
final class DisplayModel: ObservableObject {
    static let connectionLog = Logger(subsystem: "local.macmonitorcontrol.app", category: "DisplayConnection")
    @Published private(set) var displays: [Display] = []
    @Published private(set) var modes: [DisplayMode] = []
    @Published var selectedID: CGDirectDisplayID? {
        didSet { if selectedID != oldValue { reloadModes() } }
    }
    @Published private(set) var dimming: [CGDirectDisplayID: Double] = [:]
    @Published private(set) var confirmationDeadline: Date?
    @Published var error: String?
    @Published private(set) var shortcutsEnabled = false
    @Published private(set) var reconnectShortcutEnabled = false
    @Published private(set) var disconnectedDisplays: [DisconnectedDisplay] = []
    @Published private(set) var connectionProgress: String?
    @Published var connectionNotice: String?
    var changingConnection: Bool { connectionProgress != nil }
    @Published private(set) var layoutPresets: [DisplayLayoutPreset] = []
    @Published private(set) var layoutShortcutPresetID: UUID?
    @Published private(set) var keepAwakeDisplayID: String?
    private var idleSleepAssertion: IOPMAssertionID?
    private let defaults: UserDefaults
    private var connectionTask: Task<Void, Never>?
    private var canSavePresets = true
    @Published private var aliases = UserDefaults.standard.dictionary(forKey: "displayAliases") as? [String: String] ?? [:]

    struct DisconnectedDisplay: Identifiable {
        let id = UUID()
        let originalID: CGDirectDisplayID
        let name: String
        let identity: DisplayConnection.Identity
        var dimming: Double?
        var canReconnect = true
    }

    private let backend: DisplayTopologyBackend
    private let clock: TransactionClock
    private lazy var coordinator: TransactionCoordinator = {
        let coordinator = TransactionCoordinator(backend: backend, clock: clock) { [weak self] in
            self?.displaySnapshot().displays ?? []
        }
        coordinator.onAutoRevert = { [weak self] outcome in self?.finishRevert(outcome) }
        return coordinator
    }()
    private let overlays = DisplayOverlays()
    private lazy var shortcuts = GlobalShortcuts(
        signature: 0x4D4D4354, codes: [kVK_ANSI_LeftBracket, kVK_ANSI_RightBracket], modifiers: controlKey | optionKey
    ) { [weak self] key in
        self?.changeDimmingForAll(by: key == 1 ? 0.1 : -0.1)
    }
    private lazy var reconnectShortcut = GlobalShortcuts(
        signature: 0x4D4D4352, codes: [kVK_ANSI_R], modifiers: controlKey | optionKey | cmdKey
    ) { [weak self] _ in
        self?.reconnectAll()
    }
    private lazy var layoutShortcut = GlobalShortcuts(
        signature: 0x4D4D434C, codes: [kVK_ANSI_L], modifiers: controlKey | optionKey | cmdKey
    ) { [weak self] _ in
        self?.applyShortcutLayout()
    }
    private var observers = Set<AnyCancellable>()
    private let dimmingLimit = 0.75

    var selectedDisplay: Display? { displays.first { $0.id == selectedID } }
    var extendedDisplays: [Display] { displays.filter { !$0.isMirrored } }

    init(backend: DisplayTopologyBackend? = nil, clock: TransactionClock? = nil, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.backend = backend ?? CoreGraphicsBackend()
        self.clock = clock ?? SystemTransactionClock()
        keepAwakeDisplayID = defaults.string(forKey: "keepAwakeDisplayID")
        if let data = defaults.data(forKey: "displayLayoutPresets.v1") {
            do {
                layoutPresets = try JSONDecoder().decode([DisplayLayoutPreset].self, from: data)
            } catch {
                canSavePresets = false
                self.error = LayoutPresetError.unreadableStore.localizedDescription
            }
        }
        refresh()
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &observers)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &observers)
        if defaults.bool(forKey: "globalDimmingShortcuts") { setShortcutsEnabled(true) }
        if defaults.bool(forKey: "globalReconnectShortcut") { setReconnectShortcutEnabled(true) }
        if let storedID = defaults.string(forKey: "layoutShortcutPresetID"),
           let id = UUID(uuidString: storedID),
           let preset = layoutPresets.first(where: { $0.id == id }) {
            setLayoutShortcut(preset)
        }
    }

    deinit {
        if let idleSleepAssertion { IOPMAssertionRelease(idleSleepAssertion) }
    }

    func refresh() { refresh(reconcile: true) }

    /// `reconcile: false` is used right after a revert so a failed revert cannot re-enter itself.
    private func refresh(reconcile: Bool) {
        let previous = displays
        let snapshot = displaySnapshot()
        displays = snapshot.displays
        updateIdleSleepAssertion()
        var currentIDs = DisplayTopology(previous).reidentifiedIDs(in: DisplayTopology(displays))
        let previousUUIDs = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0.persistentID) })
        for display in displays where previousUUIDs[display.id] == .some(display.persistentID) {
            currentIDs[display.id] = display.id
        }
        let nextSelection = selectedID.flatMap { currentIDs[$0] } ?? displays.first?.id
        if selectedID != nextSelection {
            selectedID = nextSelection
        } else {
            reloadModes()
        }
        dimming = Dictionary(uniqueKeysWithValues: dimming.compactMap { id, amount in
            currentIDs[id].map { ($0, amount) }
        })
        if !changingConnection {
            disconnectedDisplays.removeAll { display in
                guard let id = display.identity.matches(in: snapshot.registered).first(where: { id in
                    displays.contains(where: { $0.id == id }) && backend.isConnected(id)
                }) else { return false }
                if dimming[id] == nil, let previous = display.dimming { dimming[id] = previous }
                return true
            }
            var trackedIDs = Set<CGDirectDisplayID>()
            for index in disconnectedDisplays.indices {
                let ids = disconnectedDisplays[index].identity.matches(in: snapshot.registered)
                trackedIDs.formUnion(ids)
                disconnectedDisplays[index].canReconnect = ids.contains(where: snapshot.inactiveIDs.contains)
            }
            for id in snapshot.inactiveIDs.sorted() where !trackedIDs.contains(id) {
                guard let identity = snapshot.registered[id] else { continue }
                let name = identity.uuid.flatMap { aliases[$0] } ?? "External Display \(id)"
                disconnectedDisplays.append(DisconnectedDisplay(
                    originalID: id, name: name, identity: identity, dimming: nil
                ))
            }
        }
        updateDimming()

        if reconcile, let outcome = coordinator.reconcile() {
            finishRevert(outcome, fallbackMessage: DisplayChangeError.topologyChanged.localizedDescription)
        }
    }

    var keepAwakeDisplays: [Display] {
        displays.filter { !$0.isBuiltIn && aliasKey(for: $0) != nil }
    }

    var isKeepingMacAwake: Bool { idleSleepAssertion != nil }

    func keepAwakeWhileConnected(to display: Display?) {
        if let display {
            guard keepAwakeDisplays.contains(where: { $0.id == display.id && $0.persistentID == display.persistentID }) else { return }
        }
        keepAwakeDisplayID = display?.persistentID
        defaults.set(keepAwakeDisplayID, forKey: "keepAwakeDisplayID")
        updateIdleSleepAssertion()
    }

    private func updateIdleSleepAssertion() {
        let shouldKeepAwake = keepAwakeDisplays.contains { $0.persistentID == keepAwakeDisplayID }
        if shouldKeepAwake, idleSleepAssertion == nil {
            var assertion: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "MacMonitorControl: keep awake while display is connected" as CFString,
                &assertion
            )
            if result == kIOReturnSuccess {
                idleSleepAssertion = assertion
            } else {
                error = "macOS couldn’t prevent idle sleep."
            }
        } else if !shouldKeepAwake, let assertion = idleSleepAssertion {
            if IOPMAssertionRelease(assertion) == kIOReturnSuccess {
                idleSleepAssertion = nil
            } else {
                error = "macOS couldn’t release the keep-awake request."
            }
        }
    }

    private func displaySnapshot() -> (
        displays: [Display],
        registered: [CGDirectDisplayID: DisplayConnection.Identity],
        inactiveIDs: Set<CGDirectDisplayID>
    ) {
        let online = backend.displays()
        guard let registered = try? backend.registeredDisplays() else { return (online, [:], []) }
        let inactiveIDs = DisplayConnection.recoverableDisconnectedIDs(
            registered: registered, isConnected: backend.isConnected
        )
        return (online.filter { !inactiveIDs.contains($0.id) }, registered, inactiveIDs)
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
        defaults.set(enabled, forKey: "globalDimmingShortcuts")
    }

    func setReconnectShortcutEnabled(_ enabled: Bool) {
        if enabled {
            guard reconnectShortcut.register() else {
                error = "⌃⌥⌘R is already in use or unavailable."
                return
            }
        } else {
            reconnectShortcut.unregister()
        }
        reconnectShortcutEnabled = enabled
        defaults.set(enabled, forKey: "globalReconnectShortcut")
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
        setDimming(amount, displays: [id])
    }

    func setDimming(_ amount: Double, displays ids: Set<CGDirectDisplayID>) {
        let targets = Set(extendedDisplays.map(\.id)).intersection(ids)
        guard !targets.isEmpty else { return }
        let level = min(max(amount, 0), dimmingLimit)
        for id in targets { dimming[id] = level }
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

    func saveLayout(named name: String) {
        guard !coordinator.isActive, !changingConnection else { return }
        let name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        guard !name.isEmpty else { return }
        do {
            guard !layoutPresets.contains(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
                throw LayoutPresetError.duplicateName
            }
            let preset = try DisplayLayoutPreset(name: name, displays: displaySnapshot().displays)
            try persistLayouts(layoutPresets + [preset])
        } catch {
            self.error = error.localizedDescription
        }
    }

    func applyLayout(_ preset: DisplayLayoutPreset) {
        guard !coordinator.isActive, !changingConnection else { return }
        do {
            let changes = try preset.changes(for: displays, modes: backend.modes(for:))
            startPreview(targets: displays, changes: changes)
        } catch {
            self.error = error.localizedDescription
        }
    }

    func deleteLayout(_ preset: DisplayLayoutPreset) {
        do {
            try persistLayouts(layoutPresets.filter { $0.id != preset.id })
            if preset.id == layoutShortcutPresetID { setLayoutShortcut(nil) }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func setLayoutShortcut(_ preset: DisplayLayoutPreset?) {
        if let preset {
            guard layoutPresets.contains(where: { $0.id == preset.id }) else { return }
            guard layoutShortcut.register() else {
                error = "⌃⌥⌘L is already in use or unavailable."
                return
            }
        } else {
            layoutShortcut.unregister()
        }
        layoutShortcutPresetID = preset?.id
        defaults.set(preset?.id.uuidString, forKey: "layoutShortcutPresetID")
    }

    private func applyShortcutLayout() {
        guard !coordinator.isActive, !changingConnection,
              let preset = layoutPresets.first(where: { $0.id == layoutShortcutPresetID }) else { return }
        refresh()
        applyLayout(preset)
        let message = confirmationDeadline != nil
            ? "Open MacMonitorControl in the menu bar to keep or revert the layout."
            : "Couldn’t apply the layout. Open MacMonitorControl for details."
        overlays.showNotices(Dictionary(uniqueKeysWithValues: extendedDisplays.map { ($0.id, message) }))
    }

    private func persistLayouts(_ updated: [DisplayLayoutPreset]) throws {
        guard canSavePresets else { throw LayoutPresetError.unreadableStore }
        let sorted = updated.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        defaults.set(try JSONEncoder().encode(sorted), forKey: "displayLayoutPresets.v1")
        layoutPresets = sorted
        error = nil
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

    /// `offset` is in display points, from a drag in the display map.
    func move(_ display: Display, by offset: CGSize) {
        guard let frame = frames[display.id] else { return }
        let main = backend.mainDisplayID
        let point = CGPoint(x: frame.minX + offset.width, y: frame.minY + offset.height)
        do {
            let origins = try DisplayLayout.origins(frames, moving: display.id, to: point, main: main)
            guard origins != DisplayLayout.rebase(frames, main: main) else { return }
            applyOrigins(origins, main: main, targets: [display])
        } catch {
            self.error = error.localizedDescription
        }
    }

    func mirror(_ display: Display, source: Display?) {
        let targets = [display, source].compactMap { $0 }
        startPreview(targets: targets, changes: [.mirror(display.id, of: source?.id)])
    }

    func applyScreenMode(_ mode: ScreenMode) {
        let changes = mode.changes(for: displays)
        guard !changes.isEmpty else { return }
        startPreview(targets: displays, changes: changes)
    }

    func disconnect(_ display: Display) {
        Self.connectionLog.notice("Display \(display.id): macOS disconnect requested")
        guard !coordinator.isActive, !changingConnection else {
            Self.connectionLog.notice("Display \(display.id): disconnect skipped because another display change is active")
            return
        }
        guard backend.isConnected(display.id) else {
            Self.connectionLog.notice("Display \(display.id): disconnect skipped because macOS already reports it inactive")
            refresh()
            return
        }
        let identity = backend.identity(for: display.id)
        guard let uuid = display.persistentID, identity.uuid == uuid else {
            Self.connectionLog.notice("Display \(display.id): disconnect refused because the display identity could not be verified")
            error = ConnectionError.couldNotLocate.localizedDescription
            refresh()
            return
        }
        let device = DisconnectedDisplay(
            originalID: display.id, name: name(for: display), identity: identity, dimming: dimming[display.id]
        )
        changeConnection(of: [device], connected: false)
    }

    func reconnect(_ display: DisconnectedDisplay) {
        guard !coordinator.isActive, !changingConnection else { return }
        refresh()
        guard let current = disconnectedDisplays.first(where: { $0.id == display.id }) else {
            connectionNotice = "\(display.name) is already connected."
            return
        }
        guard current.canReconnect else {
            connectionNotice = ConnectionError.couldNotLocate.localizedDescription
            return
        }
        changeConnection(of: [current], connected: true)
    }

    func forgetUnavailableDisplay(_ display: DisconnectedDisplay) {
        disconnectedDisplays.removeAll { $0.id == display.id && !$0.canReconnect }
    }

    func reconnectAll() {
        guard !coordinator.isActive, !changingConnection else { return }
        refresh()
        let available = disconnectedDisplays.filter(\.canReconnect)
        guard !available.isEmpty else {
            connectionNotice = disconnectedDisplays.isEmpty
                ? "No disconnected displays found."
                : "No displays are available to reconnect. Check their cables and inputs, then try again."
            return
        }
        changeConnection(of: available, connected: true)
    }

    func waitForConnectionChange() async {
        await connectionTask?.value
    }

    private func changeConnection(of devices: [DisconnectedDisplay], connected: Bool) {
        guard !devices.isEmpty, !coordinator.isActive, !changingConnection else { return }
        connectionNotice = nil
        connectionProgress = connected ? "Reconnecting displays…" : "Disconnecting displays…"
        error = nil

        connectionTask = Task {
            defer { connectionTask = nil }
            var reconnectedID: CGDirectDisplayID?
            var reconnectedCount = 0
            var failures: [String] = []
            for device in devices {
                connectionProgress = connected ? "Reconnecting \(device.name)…" : "Disconnecting \(device.name)…"
                do {
                    if let id = try await changeConnection(of: device, connected: connected) {
                        reconnectedID = id
                        reconnectedCount += 1
                    }
                } catch {
                    if !connected {
                        Self.connectionLog.error("Display \(device.originalID): macOS disconnect failed: \(error.localizedDescription, privacy: .public)")
                    }
                    failures.append("\(device.name) — \(error.localizedDescription)")
                }
            }
            connectionProgress = nil
            refresh()
            if let reconnectedID, displays.contains(where: { $0.id == reconnectedID }) { selectedID = reconnectedID }
            if !failures.isEmpty { error = failures.joined(separator: "\n") }
            if reconnectedCount > 0 {
                connectionNotice = devices.count == 1
                    ? "Reconnected \(devices[0].name)."
                    : "Reconnected \(reconnectedCount) of \(devices.count) displays."
            }
        }
    }

    func displayDiagnostics() -> String {
        let online = backend.displays()
        var lines = [
            "MacMonitorControl display diagnostics",
            "macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "Display IDs are temporary. Serial numbers, UUIDs and display names are omitted.",
            "Online display IDs: \(online.map(\.id).sorted())",
            "Main display ID: \(backend.mainDisplayID)"
        ]
        do {
            let registered = try backend.registeredDisplays()
            lines.append("Registered displays: \(registered.count)")
            lines += DisplayConnection.diagnosticLines(registered: registered, isConnected: backend.isConnected)
            for display in disconnectedDisplays {
                let ids = display.identity.matches(in: registered)
                lines.append("Tracked disconnected display \(display.originalID): matching registration IDs \(ids)")
            }
        } catch DisplayChangeError.quartz(let code) {
            lines.append("Display registration query failed (macOS error \(code.rawValue)).")
        } catch {
            lines.append("Display registration data is unavailable.")
        }
        return lines.joined(separator: "\n")
    }

    private func changeConnection(of display: DisconnectedDisplay, connected: Bool) async throws -> CGDirectDisplayID? {
        try backend.setConnected(connected, identity: display.identity, expectedID: connected ? nil : display.originalID)
        if !connected {
            Self.connectionLog.notice("Display \(display.originalID): macOS accepted the disconnect configuration")
            disconnectedDisplays.append(display)
        }

        for attempt in 0...8 {
            let ids = display.identity.matches(in: try backend.registeredDisplays())
            if connected, let currentID = ids.first(where: backend.isConnected) { return currentID }
            if !connected, !backend.isConnected(ids.count == 1 ? ids[0] : display.originalID) {
                let online = backend.displays().map(\.id).sorted()
                Self.connectionLog.notice("Display \(display.originalID): macOS reports display inactive; online IDs: \(String(describing: online), privacy: .public)")
                return nil
            }
            if attempt < 8 { try await clock.sleep(for: .milliseconds(250)) }
        }
        throw ConnectionError.stateUnchanged(connected: connected)
    }

    func keep() {
        switch coordinator.keep() {
        case .noPreview:
            return
        case .kept:
            confirmationDeadline = coordinator.deadline
            refresh()
        case .reverted(let outcome, let message):
            finishRevert(outcome, fallbackMessage: message)
        }
    }

    func revert() {
        guard let outcome = coordinator.revert() else { return }
        finishRevert(outcome)
    }

    /// Publishes the result of a revert. A failed or inexact restore is always surfaced as an error.
    private func finishRevert(_ outcome: TransactionCoordinator.RevertOutcome, fallbackMessage: String? = nil) {
        confirmationDeadline = coordinator.deadline
        if let message = outcome.error ?? (error == nil ? fallbackMessage : nil) { error = message }
        refresh(reconcile: false)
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
        guard !coordinator.isActive, !changingConnection else { return }
        error = nil
        switch coordinator.start(targets: targets, known: displays, changes: changes) {
        case .started:
            confirmationDeadline = coordinator.deadline
        case .busy:
            return
        case .rejected(let failure):
            error = failure.localizedDescription
        }
        refresh()
    }
}
