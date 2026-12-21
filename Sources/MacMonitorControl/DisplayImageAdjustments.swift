import AppKit
import Combine
import CoreGraphics

struct DisplayImageSettings: Equatable {
    var contrast = 0.0
    var warmth = 0.0
}

struct DisplayGammaTable: Equatable {
    let red: [CGGammaValue]
    let green: [CGGammaValue]
    let blue: [CGGammaValue]

    static func read(_ display: CGDirectDisplayID) -> DisplayGammaTable? {
        let capacity = CGDisplayGammaTableCapacity(display)
        guard capacity > 1 else { return nil }
        var red = [CGGammaValue](repeating: 0, count: Int(capacity))
        var green = red
        var blue = red
        var count: UInt32 = 0
        guard CGGetDisplayTransferByTable(display, capacity, &red, &green, &blue, &count) == .success,
              count > 1, count <= capacity else { return nil }
        return DisplayGammaTable(red: Array(red.prefix(Int(count))),
                                 green: Array(green.prefix(Int(count))),
                                 blue: Array(blue.prefix(Int(count))))
    }

    func write(_ display: CGDirectDisplayID) -> Bool {
        CGSetDisplayTransferByTable(display, UInt32(red.count), red, green, blue) == .success
    }

    func applying(_ settings: DisplayImageSettings) -> DisplayGammaTable {
        let contrast = Float(settings.contrast)
        let warmth = Float(settings.warmth)
        func adjusted(_ channel: [Float], gain: Float) -> [Float] {
            channel.map { x in
                // Keep contrast anchored at black, gray and white, then tint by lowering channel gains.
                min(max((x + contrast * x * (1 - x) * (2 * x - 1)) * gain, 0), 1)
            }
        }
        return DisplayGammaTable(
            red: adjusted(red, gain: 1 - max(-warmth, 0) * 0.18),
            green: adjusted(green, gain: 1 - abs(warmth) * 0.06),
            blue: adjusted(blue, gain: 1 - max(warmth, 0) * 0.20)
        )
    }

    func approximatelyMatches(_ other: DisplayGammaTable) -> Bool {
        func matches(_ a: [Float], _ b: [Float]) -> Bool {
            a.count == b.count && zip(a, b).allSatisfy { abs($0 - $1) <= 0.0005 }
        }
        return matches(red, other.red) && matches(green, other.green) && matches(blue, other.blue)
    }
}

@MainActor
final class DisplayImageAdjustments: ObservableObject {
    private struct Session {
        let display: CGDirectDisplayID
        let original: DisplayGammaTable
        var applied: DisplayGammaTable
    }

    @Published private var settings: [String: DisplayImageSettings] = [:]
    @Published var error: String?
    private var sessions: [String: Session] = [:]
    private var observers = Set<AnyCancellable>()

    init() {
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in self?.restoreAll() }
            .store(in: &observers)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.discardReplacedTables() }
            .store(in: &observers)
    }

    func value(for display: Display) -> DisplayImageSettings {
        display.persistentID.flatMap { settings[$0] } ?? DisplayImageSettings()
    }

    func apply(_ requested: DisplayImageSettings, to display: Display) {
        guard let id = display.persistentID, !display.isMirrored, verified(id, on: display.id),
              let current = DisplayGammaTable.read(display.id) else {
            error = "macOS doesn’t expose a color transfer table for this display."
            return
        }
        let desired = DisplayImageSettings(contrast: min(max(requested.contrast, -1), 1),
                                           warmth: min(max(requested.warmth, -1), 1))
        if desired == DisplayImageSettings() { reset(display); return }

        if let previous = sessions[id],
           previous.display != display.id || current != previous.applied {
            forget(id)
            error = "The display’s color settings changed elsewhere. Adjust again to use the new settings."
            return
        }
        let baseline = sessions[id]?.original ?? current
        let target = baseline.applying(desired)
        guard target.write(display.id) else {
            error = "macOS rejected the image adjustment."
            return
        }
        guard let applied = DisplayGammaTable.read(display.id), applied.approximatelyMatches(target) else {
            if current.write(display.id),
               DisplayGammaTable.read(display.id)?.approximatelyMatches(current) == true {
                error = "macOS couldn’t confirm the adjustment. The previous color settings were restored."
            } else {
                // Keep the last observable table so Reset can retry without overwriting another app’s settings.
                if let actual = DisplayGammaTable.read(display.id) {
                    sessions[id] = Session(display: display.id, original: baseline, applied: actual)
                }
                error = "macOS couldn’t confirm or restore the adjustment. Try Reset Image Adjustments."
            }
            return
        }
        sessions[id] = Session(display: display.id, original: baseline, applied: applied)
        settings[id] = desired
        error = nil
    }

    func hasAdjustments(for display: Display) -> Bool {
        display.persistentID.map { sessions[$0] != nil } ?? false
    }

    @discardableResult
    func reset(_ display: Display) -> Bool {
        guard let id = display.persistentID else { return true }
        return restore(id)
    }

    private func restoreAll() {
        for id in Array(sessions.keys) { restore(id) }
    }

    @discardableResult
    private func restore(_ id: String) -> Bool {
        guard let session = sessions[id] else { return true }
        guard verified(id, on: session.display), let current = DisplayGammaTable.read(session.display) else {
            error = "The display must be active to restore its original color settings."
            return false
        }
        if current == session.applied {
            guard session.original.write(session.display),
                  DisplayGammaTable.read(session.display)?.approximatelyMatches(session.original) == true else {
                error = "macOS couldn’t restore the original color settings."
                return false
            }
        }
        forget(id)
        error = nil
        return true
    }

    private func discardReplacedTables() {
        for (id, session) in sessions where verified(id, on: session.display) {
            if let current = DisplayGammaTable.read(session.display), current != session.applied { forget(id) }
        }
    }

    private func forget(_ id: String) {
        sessions[id] = nil
        settings[id] = nil
    }

    private func verified(_ identity: String, on display: CGDirectDisplayID) -> Bool {
        CGDisplayIsActive(display) != 0 && DisplaySystem.persistentID(for: display) == identity
    }
}
