import Carbon

@MainActor
final class GlobalShortcuts {
    private var handler: EventHandlerRef?
    private var keys: [EventHotKeyRef] = []
    private let signature: UInt32
    private let codes: [Int]
    private let modifiers: Int
    private let action: @MainActor (UInt32) -> Void

    init(signature: UInt32, codes: [Int], modifiers: Int, action: @escaping @MainActor (UInt32) -> Void) {
        self.signature = signature
        self.codes = codes
        self.modifiers = modifiers
        self.action = action
    }

    func register() -> Bool {
        guard handler == nil else { return true }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)
        )
        let installed = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, context in
                guard let context, let event else { return OSStatus(eventNotHandledErr) }
                var id = EventHotKeyID()
                let status = GetEventParameter(
                    event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id
                )
                let receiver = Unmanaged<GlobalShortcuts>.fromOpaque(context).takeUnretainedValue()
                guard status == noErr, id.signature == receiver.signature else { return OSStatus(eventNotHandledErr) }
                let key = id.id
                Task { @MainActor in receiver.action(key) }
                return noErr
            },
            1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &handler
        )
        guard installed == noErr else { return false }

        for (index, code) in codes.enumerated() {
            let id = EventHotKeyID(signature: signature, id: UInt32(index + 1))
            var reference: EventHotKeyRef?
            let status = RegisterEventHotKey(UInt32(code), UInt32(modifiers), id,
                                             GetApplicationEventTarget(), 0, &reference)
            guard status == noErr, let reference else {
                unregister()
                return false
            }
            keys.append(reference)
        }
        return true
    }

    func unregister() {
        for key in keys { UnregisterEventHotKey(key) }
        keys.removeAll()
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }
}
