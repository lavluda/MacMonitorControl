import AppKit
import Carbon

@MainActor
final class LocalDisplayScripting: NSObject {
    static let shared = LocalDisplayScripting()
    private var registered = false

    func register() {
        guard !registered else { return }
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handle(_:reply:)),
            forEventClass: 0x4D4D4343, andEventID: 0x65786563 // 'MMCC' / 'exec'
        )
        registered = true
    }

    @objc private func handle(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        let sender = event.attributeDescriptor(forKeyword: AEKeyword(keyEventSourceAttr))?.int32Value
        guard sender == Int32(kAELocalProcess) || sender == Int32(kAESameProcess) else {
            Self.reportError("Only local automation clients can run display commands.", in: reply)
            return
        }
        guard let direct = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)),
              direct.descriptorType == DescType(typeAEList),
              (1...3).contains(direct.numberOfItems) else {
            Self.reportError("Expected a command followed by up to two arguments.", in: reply)
            return
        }
        let arguments = (1...direct.numberOfItems).compactMap { direct.atIndex($0)?.stringValue }
        guard arguments.count == direct.numberOfItems else {
            Self.reportError("Display command arguments must be text.", in: reply)
            return
        }

        let manager = NSAppleEventManager.shared()
        guard let suspension = manager.suspendCurrentAppleEvent() else {
            Self.reportError("The display command couldn’t start.", in: reply)
            return
        }
        Task {
            let pendingReply = manager.replyAppleEvent(forSuspensionID: suspension)
            defer { manager.resume(withSuspensionID: suspension) }
            do {
                let result = try await Self.run(arguments, state: .shared)
                pendingReply.setParam(NSAppleEventDescriptor(string: result), forKeyword: AEKeyword(keyDirectObject))
            } catch {
                Self.reportError(error.localizedDescription, in: pendingReply)
            }
        }
    }

    private static func reportError(_ message: String, in reply: NSAppleEventDescriptor) {
        reply.setParam(NSAppleEventDescriptor(int32: Int32(errAEEventFailed)), forKeyword: AEKeyword(keyErrorNumber))
        reply.setParam(NSAppleEventDescriptor(string: message), forKeyword: AEKeyword(keyErrorString))
    }

    static func run(_ arguments: [String], state: MonitorAppState) async throws -> String {
        guard let command = arguments.first else { throw CommandError.usage }
        switch (command, arguments.count) {
        case ("list-layouts", 1):
            return try list(state.model.layoutPresets.map { Entry(id: $0.id, name: $0.name) })
        case ("list-groups", 1):
            return try list(state.groups.groups.map { Entry(id: $0.id, name: $0.name) })
        case ("reconnect", 1):
            return try await state.reconnect()
        case ("preview-layout", 2):
            guard let preset = lookup(arguments[1], in: state.model.layoutPresets, name: \.name) else {
                throw CommandError.notFound("layout")
            }
            try state.previewLayout(preset.id)
            return "Layout preview started. Choose Keep in MacMonitorControl within 15 seconds."
        case ("dim-group", 3):
            guard let percent = Int(arguments[2]) else { throw CommandError.usage }
            guard let group = lookup(arguments[1], in: state.groups.groups, name: \.name) else {
                throw CommandError.notFound("display group")
            }
            try state.dimGroup(group.id, percent: percent)
            return "Set display group dimming to \(percent)%."
        default:
            throw CommandError.usage
        }
    }

    private struct Entry: Encodable {
        let id: UUID
        let name: String
    }

    private static func list(_ entries: [Entry]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(entries), as: UTF8.self)
    }

    private static func lookup<Item: Identifiable>(
        _ argument: String, in items: [Item], name: KeyPath<Item, String>
    ) -> Item? where Item.ID == UUID {
        if let id = UUID(uuidString: argument), let match = items.first(where: { $0.id == id }) {
            return match
        }
        return items.first { $0[keyPath: name].localizedCaseInsensitiveCompare(argument) == .orderedSame }
    }

    private enum CommandError: LocalizedError {
        case usage
        case notFound(String)

        var errorDescription: String? {
            switch self {
            case .usage: "Unknown command or invalid arguments. Run macmonitorcontrol --help."
            case .notFound(let kind): "No saved \(kind) matches that name or ID."
            }
        }
    }
}
