import AppIntents
import Foundation

@MainActor
final class MonitorAppState {
    static let shared = MonitorAppState()

    let model: DisplayModel
    let controls: MonitorControls
    let groups: DisplayGroups

    init(model: DisplayModel? = nil, controls: MonitorControls? = nil, defaults: UserDefaults = .standard) {
        let displayModel = model ?? DisplayModel(defaults: defaults)
        let monitorControls = controls ?? MonitorControls(defaults: defaults)
        self.model = displayModel
        self.controls = monitorControls
        groups = DisplayGroups(model: displayModel, controls: monitorControls, defaults: defaults)
    }

    private func checkReady() throws {
        guard model.confirmationDeadline == nil, !model.changingConnection, !controls.switchingInput else {
            throw DisplayShortcutError("Finish the current display change before running this action.")
        }
    }

    func reconnect() async throws -> String {
        try checkReady()
        model.error = nil
        model.reconnectAll()
        await model.waitForConnectionChange()
        if let error = model.error { throw DisplayShortcutError(error) }
        return model.connectionNotice ?? "Finished reconnecting displays."
    }

    func previewLayout(_ id: UUID) throws {
        try checkReady()
        guard let preset = model.layoutPresets.first(where: { $0.id == id }) else {
            throw DisplayShortcutError("This saved layout no longer exists.")
        }
        model.refresh()
        try checkReady()
        model.applyLayout(preset)
        guard model.confirmationDeadline != nil else {
            throw DisplayShortcutError(model.error ?? "The layout preview couldn’t start.")
        }
    }

    func dimGroup(_ id: UUID, percent: Int) throws {
        try checkReady()
        guard (0...75).contains(percent) else {
            throw DisplayShortcutError("Enter a dimming percentage between 0 and 75.")
        }
        guard let group = groups.groups.first(where: { $0.id == id }) else {
            throw DisplayShortcutError("This display group no longer exists.")
        }
        model.refresh()
        try checkReady()
        guard groups.setDimming(Double(percent) / 100, for: group) else {
            throw DisplayShortcutError("None of this group’s desktop displays are connected.")
        }
    }
}

private struct DisplayShortcutError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct SavedLayoutShortcutEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Saved Display Layout"
    static let defaultQuery = SavedLayoutQuery()

    let id: UUID
    let name: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }

    struct SavedLayoutQuery: EntityQuery {
        @MainActor
        func suggestedEntities() async throws -> [SavedLayoutShortcutEntity] {
            MonitorAppState.shared.model.layoutPresets.map { SavedLayoutShortcutEntity(id: $0.id, name: $0.name) }
        }

        func entities(for identifiers: [UUID]) async throws -> [SavedLayoutShortcutEntity] {
            try await suggestedEntities().filter { identifiers.contains($0.id) }
        }
    }
}

struct DisplayGroupShortcutEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Display Group"
    static let defaultQuery = DisplayGroupQuery()

    let id: UUID
    let name: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }

    struct DisplayGroupQuery: EntityQuery {
        @MainActor
        func suggestedEntities() async throws -> [DisplayGroupShortcutEntity] {
            MonitorAppState.shared.groups.groups.map { DisplayGroupShortcutEntity(id: $0.id, name: $0.name) }
        }

        func entities(for identifiers: [UUID]) async throws -> [DisplayGroupShortcutEntity] {
            try await suggestedEntities().filter { identifiers.contains($0.id) }
        }
    }
}

struct ReconnectDisplaysIntent: AppIntent {
    static let title: LocalizedStringResource = "Reconnect Displays"
    static let description = IntentDescription("Reconnect external displays that are available to the Mac.")

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let message = try await MonitorAppState.shared.reconnect()
        return .result(dialog: "\(message)")
    }
}

struct PreviewDisplayLayoutIntent: AppIntent {
    static let title: LocalizedStringResource = "Preview Saved Display Layout"
    static let description = IntentDescription("Preview a saved display layout. Keep it in the menu bar panel within 15 seconds.")

    @Parameter(title: "Layout")
    var layout: SavedLayoutShortcutEntity

    static var parameterSummary: some ParameterSummary { Summary("Preview \(\.$layout)") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        try MonitorAppState.shared.previewLayout(layout.id)
        return .result(dialog: "Open MacMonitorControl in the menu bar and choose Keep within 15 seconds.")
    }
}

struct DimDisplayGroupIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Display Group Dimming"
    static let description = IntentDescription("Set software dimming from 0 to 75 percent for a saved display group.")

    @Parameter(title: "Group")
    var group: DisplayGroupShortcutEntity

    @Parameter(title: "Dimming Percent", default: 25)
    var percent: Int

    static var parameterSummary: some ParameterSummary { Summary("Dim \(\.$group) to \(\.$percent) percent") }

    @MainActor
    func perform() async throws -> some IntentResult {
        try MonitorAppState.shared.dimGroup(group.id, percent: percent)
        return .result()
    }
}

struct MonitorAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ReconnectDisplaysIntent(),
            phrases: ["Reconnect displays with \(.applicationName)"],
            shortTitle: "Reconnect Displays",
            systemImageName: "display"
        )
    }
}
