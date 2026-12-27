import AppKit
import ApplicationServices
import Combine
import CoreAudio
import IOKit.hidsystem
import OSLog

/// External monitor controls over DDC/CI.
@MainActor
final class MonitorControls: ObservableObject {
    struct State: Equatable {
        var volume: Int
        var maximum: Int
        /// `nil` when the monitor doesn't report mute (VCP 0x8D).
        var muted: Bool?
    }

    enum Support: Equatable {
        case probing
        case supported(State)
        case unsupported
    }

    struct InputState: Equatable {
        let current: MonitorInput
        let choices: [MonitorInput]
        let generation: UUID
    }

    enum InputSupport: Equatable {
        case probing
        case supported(InputState)
        case unsupported
    }

    @Published private(set) var support: [CGDirectDisplayID: Support] = [:]
    @Published private(set) var videoLevels: [VCPCode: [CGDirectDisplayID: VCPReading]] = [:]
    @Published private(set) var inputSupport: [CGDirectDisplayID: InputSupport] = [:]
    @Published private(set) var switchingInput = false
    @Published private(set) var inputNotice: [CGDirectDisplayID: String] = [:]
    @Published private var requestedVideoLevels: [VCPCode: [CGDirectDisplayID: UInt16]] = [:]
    @Published private(set) var volumeKeysEnabled = false
    /// A failed write. Dismissable.
    @Published var notice: String?
    /// Why enabled volume keys aren't active right now.
    @Published private(set) var volumeKeysNotice: String?

    static let monitorControlBundleID = "app.monitorcontrol.MonitorControl"
    private static let volumeKeysDefault = "monitorSpeakerVolumeKeys"
    private static let inputLog = Logger(subsystem: "local.macmonitorcontrol.app", category: "MonitorInput")

    private let ddc: MonitorDDC
    private let keySource: VolumeKeySource
    private let defaults: UserDefaults
    private let externalDisplays: () -> [CGDirectDisplayID]
    private let desktopDisplays: () -> Set<CGDirectDisplayID>
    private let currentAudioOutput: () -> AudioOutput?
    private let isMonitorControlRunning: () -> Bool
    private let overlays = DisplayOverlays()
    private var edidUUIDs: [CGDirectDisplayID: String] = [:]
    private var probe: Task<Void, Never>?
    private var portGenerations: [CGDirectDisplayID: UUID] = [:]
    private var pendingWrites: [CGDirectDisplayID: [VCPCode: UInt16]] = [:]
    private var writers: [CGDirectDisplayID: Task<Void, Never>] = [:]
    private var observers = Set<AnyCancellable>()

    var unsupportedReason: String {
        ddc.isAvailable ? "This monitor doesn’t report volume over DDC."
                        : "Monitor volume control is unavailable on this Mac or version of macOS."
    }

    init(
        ddc: MonitorDDC = IOAVServiceDDC(),
        keySource: VolumeKeySource? = nil,
        defaults: UserDefaults = .standard,
        externalDisplays: @escaping () -> [CGDirectDisplayID] = {
            DisplaySystem.onlineIDs().filter { CGDisplayIsBuiltin($0) == 0 && DisplayConnection.isConnected($0) }
        },
        desktopDisplays: @escaping () -> Set<CGDirectDisplayID> = {
            Set(DisplaySystem.onlineIDs().filter {
                CGDisplayIsActive($0) != 0 && CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay
            })
        },
        currentAudioOutput: @escaping () -> AudioOutput? = AudioOutput.current,
        isMonitorControlRunning: @escaping () -> Bool = {
            !NSRunningApplication.runningApplications(withBundleIdentifier: MonitorControls.monitorControlBundleID).isEmpty
        },
        observeSystem: Bool = true
    ) {
        self.ddc = ddc
        let keySource = keySource ?? VolumeKeyTap()
        self.keySource = keySource
        self.defaults = defaults
        self.externalDisplays = externalDisplays
        self.desktopDisplays = desktopDisplays
        self.currentAudioOutput = currentAudioOutput
        self.isMonitorControlRunning = isMonitorControlRunning
        keySource.handler = { [weak self] key, isDown in self?.handleKey(key, isDown: isDown) ?? false }
        volumeKeysEnabled = defaults.bool(forKey: Self.volumeKeysDefault)
        refresh()
        guard observeSystem else { return }

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &observers)
        // Monitors often ignore DDC for a few seconds after wake, so wait before probing them again.
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .debounce(for: .seconds(3), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh(reprobeAll: true) }
            .store(in: &observers)
        let center = NSWorkspace.shared.notificationCenter
        center.publisher(for: NSWorkspace.didLaunchApplicationNotification)
            .merge(with: center.publisher(for: NSWorkspace.didTerminateApplicationNotification))
            .filter { ($0.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
                == Self.monitorControlBundleID }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateVolumeKeys() }
            .store(in: &observers)
    }

    /// Rematch all ports when the display set changes, since an identical monitor can make a match ambiguous.
    func refresh(reprobeAll: Bool = false) {
        updateVolumeKeys()
        let ids = Set(externalDisplays())
        guard reprobeAll || ids != Set(support.keys) else { return }
        let generations = Dictionary(uniqueKeysWithValues: ids.map { ($0, UUID()) })
        support = generations.mapValues { _ in .probing }
        inputSupport = generations.mapValues { _ in .probing }
        videoLevels.removeAll()
        requestedVideoLevels.removeAll()
        pendingWrites.removeAll()
        portGenerations = generations
        edidUUIDs.removeAll()

        let previous = probe
        probe = Task { [ddc] in
            await previous?.value
            guard portGenerations == generations else { return }
            let ports = await ddc.reloadPorts(for: Array(ids))
            guard portGenerations == generations else { return }
            edidUUIDs = ports.compactMapValues { $0 }
            for id in ids.sorted() where portGenerations[id] == generations[id] {
                guard ports.keys.contains(id) else {
                    support[id] = .unsupported
                    inputSupport[id] = .unsupported
                    continue
                }
                for code in [VCPCode.brightness, .contrast] {
                    guard portGenerations[id] == generations[id] else { break }
                    let level = await ddc.read(code, display: id)
                    guard portGenerations[id] == generations[id] else { break }
                    if let level, level.maximum > 0, level.current <= level.maximum {
                        videoLevels[code, default: [:]][id] = level
                    }
                }
                guard portGenerations[id] == generations[id] else { continue }
                let volume = await ddc.read(.speakerVolume, display: id)
                guard portGenerations[id] == generations[id] else { continue }
                var speakerSupport = Support.unsupported
                if let volume, volume.maximum > 0 {
                    let mute = await ddc.read(.speakerMute, display: id)
                    speakerSupport = .supported(State(volume: Int(volume.current), maximum: Int(volume.maximum),
                                                      muted: mute.map { $0.current == 1 }))
                }
                guard portGenerations[id] == generations[id] else { continue }
                support[id] = speakerSupport
            }
            for id in ids.sorted() where ports.keys.contains(id) {
                guard let generation = generations[id], portGenerations[id] == generation else { continue }
                let state = await probeInputs(display: id, generation: generation)
                guard portGenerations[id] == generation else { continue }
                inputSupport[id] = state.map(InputSupport.supported) ?? .unsupported
            }
        }
    }

    func waitForProbe() async { await probe?.value }

    private func probeInputs(display id: CGDirectDisplayID, generation: UUID) async -> InputState? {
        guard let reading = await ddc.read(.inputSource, display: id),
              let current = MonitorInput(rawValue: reading.current & 0xFF),
              portGenerations[id] == generation,
              let capabilities = await ddc.capabilities(display: id) else { return nil }
        let choices = MonitorInput.advertised(in: capabilities)
        guard choices.contains(current), choices.count > 1 else { return nil }
        return InputState(current: current, choices: choices, generation: generation)
    }

    func canSwitchInput(display id: CGDirectDisplayID) -> Bool {
        DisplayConnection.canDisconnect(id, desktopIDs: desktopDisplays())
    }

    func refreshCurrentInput(display id: CGDirectDisplayID, expected: InputState) async {
        guard !switchingInput, inputSupport[id] == .supported(expected),
              let reading = await ddc.read(.inputSource, display: id),
              let current = MonitorInput(rawValue: reading.current & 0xFF),
              !switchingInput, inputSupport[id] == .supported(expected) else { return }
        inputSupport[id] = .supported(InputState(current: current, choices: expected.choices, generation: expected.generation))
    }

    @discardableResult
    func switchInput(to input: MonitorInput, display id: CGDirectDisplayID, expected: InputState) async -> Bool {
        guard !switchingInput else { return false }
        Self.inputLog.notice("Display \(id): requested \(expected.current.title, privacy: .public) → \(input.title, privacy: .public)")
        guard expected.choices.contains(input),
              inputSupport[id] == .supported(expected), externalDisplays().contains(id) else {
            inputNotice[id] = "The monitor’s inputs changed. Refresh Displays and choose the input again."
            return false
        }
        guard canSwitchInput(display: id) else {
            inputNotice[id] = "Keep another Mac display active before switching the monitor’s input."
            return false
        }

        switchingInput = true
        inputNotice[id] = nil
        defer { switchingInput = false }

        let reading = await ddc.read(.inputSource, display: id)
        Self.inputLog.notice("Display \(id): preflight input code \(reading.map { Int($0.current & 0xFF) } ?? -1)")
        guard let currentBefore = reading.flatMap({ MonitorInput(rawValue: $0.current & 0xFF) }),
              inputSupport[id] == .supported(expected), externalDisplays().contains(id) else {
            inputNotice[id] = "The current input couldn’t be verified. Refresh Displays and try again."
            return false
        }
        if expected.choices.contains(currentBefore) {
            inputSupport[id] = .supported(InputState(current: currentBefore, choices: expected.choices, generation: expected.generation))
        }
        guard currentBefore != input else {
            inputNotice[id] = "The monitor is already on \(input.title)."
            return false
        }
        guard canSwitchInput(display: id) else {
            inputNotice[id] = "Keep another Mac display active before switching the monitor’s input."
            return false
        }
        var current: MonitorInput?
        for attempt in 1...2 {
            let sent = await ddc.write(.inputSource, value: input.rawValue, display: id)
            Self.inputLog.notice("Display \(id): attempt \(attempt), command sent: \(sent)")
            guard sent else {
                inputNotice[id] = "Couldn’t send the input switch. Check the source in the monitor’s input menu."
                return false
            }
            // Some monitors stop answering on the old input after a successful switch.
            try? await Task.sleep(for: .milliseconds(750))
            let readback = portGenerations[id] == expected.generation
                ? await ddc.read(.inputSource, display: id) : nil
            let code = readback.map { Int($0.current & 0xFF) } ?? -1
            Self.inputLog.notice("Display \(id): attempt \(attempt), readback input code \(code)")
            current = readback.flatMap { MonitorInput(rawValue: $0.current & 0xFF) }
            guard current == currentBefore, portGenerations[id] == expected.generation,
                  externalDisplays().contains(id), canSwitchInput(display: id) else { break }
        }
        if portGenerations[id] == expected.generation {
            if let current, expected.choices.contains(current) {
                inputSupport[id] = .supported(InputState(current: current, choices: expected.choices, generation: expected.generation))
            } else {
                inputSupport[id] = .unsupported
            }
        }
        if current == input {
            inputNotice[id] = "The monitor reports \(input.title)."
        } else if let current {
            inputNotice[id] = "The monitor still reports \(current.title). Make sure the device on \(input.title) is awake and connected, or select it from the monitor’s input menu."
        } else {
            inputNotice[id] = "The monitor stopped responding after the switch request. Use its input menu to check the source or return to \(currentBefore.title)."
            if !externalDisplays().contains(id) { notice = inputNotice[id] }
        }
        return current == input
    }

    func videoValue(_ code: VCPCode, display id: CGDirectDisplayID) -> UInt16 {
        requestedVideoLevels[code]?[id] ?? videoLevels[code]?[id]?.current ?? 0
    }

    func setVideoValue(_ code: VCPCode, to level: Int, display id: CGDirectDisplayID) {
        guard let reading = videoLevels[code]?[id] else { return }
        let value = UInt16(min(max(level, 0), Int(reading.maximum)))
        guard value != videoValue(code, display: id) else { return }
        requestedVideoLevels[code, default: [:]][id] = value
        send(code, value: value, display: id)
    }

    func setVolume(_ volume: Int, display id: CGDirectDisplayID) {
        guard case .supported(var state) = support[id] else { return }
        state.volume = min(max(volume, 0), state.maximum)
        support[id] = .supported(state)
        send(.speakerVolume, value: UInt16(state.volume), display: id)
    }

    func setMuted(_ muted: Bool, display id: CGDirectDisplayID) {
        guard case .supported(var state) = support[id], state.muted != nil else { return }
        state.muted = muted
        support[id] = .supported(state)
        send(.speakerMute, value: muted ? 1 : 2, display: id)
    }

    /// Coalesces writes: while one write is in flight, only the newest value per code is kept.
    /// `IOAVServiceDDC` also spaces writes at least 50 ms apart.
    private func send(_ code: VCPCode, value: UInt16, display id: CGDirectDisplayID) {
        pendingWrites[id, default: [:]][code] = value
        guard writers[id] == nil else { return }
        writers[id] = Task { [ddc] in
            while let (code, value) = pendingWrites[id]?.first {
                pendingWrites[id]?[code] = nil
                guard let generation = portGenerations[id], externalDisplays().contains(id) else { continue }
                let wrote = await ddc.write(code, value: value, display: id)
                guard portGenerations[id] == generation else { continue }
                if code == .brightness || code == .contrast {
                    guard pendingWrites[id]?[code] == nil else { continue }
                    let level = await ddc.read(code, display: id)
                    guard portGenerations[id] == generation else { continue }
                    if let level, level.maximum > 0, level.current <= level.maximum {
                        videoLevels[code, default: [:]][id] = level
                    }
                    guard pendingWrites[id]?[code] == nil else { continue }
                    requestedVideoLevels[code]?[id] = nil
                    if !wrote || level?.current != value || videoLevels[code]?[id] != level {
                        let control = code == .brightness ? "hardware brightness" : "hardware contrast"
                        notice = "The monitor didn’t confirm the \(control) change. Check DDC/CI in its menu."
                    }
                } else if !wrote {
                    notice = "The monitor didn’t accept the volume change. Check that DDC/CI is on in its menu."
                }
            }
            pendingWrites[id] = nil
            writers[id] = nil
        }
    }

    func waitForWrites() async {
        while let writer = writers.values.first { await writer.value }
    }

    // MARK: Volume keys

    func setVolumeKeysEnabled(_ enabled: Bool) {
        volumeKeysEnabled = enabled
        defaults.set(enabled, forKey: Self.volumeKeysDefault)
        updateVolumeKeys()
    }

    private func updateVolumeKeys() {
        if !volumeKeysEnabled {
            keySource.stop()
            volumeKeysNotice = nil
        } else if isMonitorControlRunning() {
            keySource.stop()
            volumeKeysNotice = "MonitorControl is handling the volume keys. Quit MonitorControl to adjust monitor speakers with them here."
        } else if !keySource.start() {
            volumeKeysNotice = "To use the volume keys, allow Mac Monitor Control in System Settings › Privacy & Security › Accessibility."
        } else {
            volumeKeysNotice = nil
        }
    }

    /// Returns `true` to consume the key. Keys for any other audio output go to macOS untouched.
    private func handleKey(_ key: VolumeKey, isDown: Bool) -> Bool {
        let supported = support.compactMapValues { support -> State? in
            if case .supported(let state) = support { return state }
            return nil
        }
        guard let id = VolumeKey.target(output: currentAudioOutput(), edidUUIDs: edidUUIDs, supported: supported, key: key),
              let state = supported[id] else { return false }
        guard isDown else { return true }

        switch key {
        case .mute:
            setMuted(state.muted != true, display: id)
        case .up, .down:
            if state.muted == true { setMuted(false, display: id) }
            setVolume(VolumeKey.stepped(state.volume, maximum: state.maximum, up: key == .up), display: id)
        }
        if case .supported(let updated) = support[id] {
            let level = Double(updated.volume) / Double(updated.maximum)
            overlays.showNotices([id: updated.muted == true ? "Monitor speaker muted"
                : "Monitor speaker volume  \(level.formatted(.percent.precision(.fractionLength(0))))"])
        }
        return true
    }
}

struct AudioOutput: Equatable {
    let uid: String
    /// HDMI or DisplayPort, the transports macOS uses for a monitor's own speakers.
    let isDisplayConnection: Bool

    static func current() -> AudioOutput? {
        var device = AudioObjectID(kAudioObjectUnknown)
        guard read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, into: &device),
              device != kAudioObjectUnknown else { return nil }
        var transport: UInt32 = 0
        var uid: Unmanaged<CFString>?
        guard read(device, kAudioDevicePropertyTransportType, into: &transport),
              read(device, kAudioDevicePropertyDeviceUID, into: &uid), let uid else { return nil }
        return AudioOutput(
            uid: uid.takeRetainedValue() as String,
            isDisplayConnection: transport == kAudioDeviceTransportTypeHDMI || transport == kAudioDeviceTransportTypeDisplayPort
        )
    }

    private static func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, into value: inout T) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr
    }
}

enum VolumeKey: Equatable {
    case up, down, mute

    /// The monitor the key should adjust, or `nil` to pass it to macOS.
    static func target(
        output: AudioOutput?, edidUUIDs: [CGDirectDisplayID: String],
        supported: [CGDirectDisplayID: MonitorControls.State], key: VolumeKey
    ) -> CGDirectDisplayID? {
        guard let output, output.isDisplayConnection else { return nil }
        let matches = edidUUIDs.filter { $0.value == output.uid }.map(\.key)
        guard matches.count == 1, let id = matches.first, let state = supported[id] else { return nil }
        return key == .mute && state.muted == nil ? nil : id
    }

    /// Moves to the next of 16 evenly spaced levels, like the macOS volume keys.
    static func stepped(_ volume: Int, maximum: Int, up: Bool) -> Int {
        let step = Double(maximum) / 16
        let level = min(max((Double(volume) / step).rounded() + (up ? 1 : -1), 0), 16)
        let next = Int((level * step).rounded())
        // With fewer than 16 hardware levels, a sixteenth can round back to the current one.
        return up ? min(max(next, volume + 1), maximum) : max(min(next, volume - 1), 0)
    }
}

@MainActor
protocol VolumeKeySource: AnyObject {
    var handler: ((VolumeKey, _ isDown: Bool) -> Bool)? { get set }
    /// Returns `false` if the keys can't be intercepted, usually because Accessibility access is missing.
    func start() -> Bool
    func stop()
}

/// Intercepts the media volume keys with an event tap. Needs Accessibility access.
@MainActor
final class VolumeKeyTap: VolumeKeySource {
    var handler: ((VolumeKey, Bool) -> Bool)?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var prompted = false

    func start() -> Bool {
        guard tap == nil else { return true }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(1) << CGEventMask(NSEvent.EventType.systemDefined.rawValue),
            callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                let receiver = Unmanaged<VolumeKeyTap>.fromOpaque(context).takeUnretainedValue()
                // The tap's run loop source is on the main run loop.
                let consumed = MainActor.assumeIsolated { receiver.handle(type: type, event: event) }
                return consumed ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            if !prompted {
                prompted = true
                AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
            }
            return false
        }
        self.tap = tap
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        return true
    }

    func stop() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        CFMachPortInvalidate(tap)
        self.tap = nil
        source = nil
    }

    private func handle(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        // NX_SYSDEFINED subtype 8 carries media keys: key code in the high 16 bits, 0xA down / 0xB up in bits 8–15.
        guard let nsEvent = NSEvent(cgEvent: event), nsEvent.type == .systemDefined, nsEvent.subtype.rawValue == 8 else {
            return false
        }
        let key: VolumeKey
        switch (nsEvent.data1 & 0xFFFF_0000) >> 16 {
        case Int(NX_KEYTYPE_SOUND_UP): key = .up
        case Int(NX_KEYTYPE_SOUND_DOWN): key = .down
        case Int(NX_KEYTYPE_MUTE): key = .mute
        default: return false
        }
        return handler?(key, (nsEvent.data1 & 0xFF00) >> 8 == 0x0A) ?? false
    }
}
