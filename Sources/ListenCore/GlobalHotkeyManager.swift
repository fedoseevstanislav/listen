import Carbon.HIToolbox
import Foundation

public struct DictationShortcut: Codable, Hashable, Sendable {
    public let keyCode: UInt32
    public let modifiers: UInt32

    public init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    public static let optionSpace = Self(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey))
    public static let controlSpace = Self(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey))
    public static let optionD = Self(keyCode: UInt32(kVK_ANSI_D), modifiers: UInt32(optionKey))
}

@MainActor
public final class GlobalHotkeyManager {
    public struct RegistrationError: Error, Equatable, Sendable {
        public let status: OSStatus
    }

    private let signature: OSType = 0x4C53544E // LSTN
    private var registrationID: UInt32 = 0
    private var hotkey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var pressed = false
    private var onEdge: (@MainActor (Bool) -> Void)?

    public init() {}

    isolated deinit {
        if let hotkey { UnregisterEventHotKey(hotkey) }
        if let handler { RemoveEventHandler(handler) }
    }

    public func register(_ shortcut: DictationShortcut, onEdge: @escaping @MainActor (Bool) -> Void) throws {
        unregister()
        let target = GetApplicationEventTarget()
        let events = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        let callback: EventHandlerUPP = { _, event, context in
            guard let event, let context, Thread.isMainThread else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID(signature: 0, id: 0)
            let code = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                         EventParamType(typeEventHotKeyID), nil,
                                         MemoryLayout<EventHotKeyID>.size, nil, &key)
            guard code == noErr else { return code }
            let signature = key.signature
            let id = key.id
            let kind = GetEventKind(event)
            let manager = Unmanaged<GlobalHotkeyManager>.fromOpaque(context).takeUnretainedValue()
            return MainActor.assumeIsolated {
                manager.receive(signature: signature, id: id, kind: kind)
            }
        }
        let status = InstallEventHandler(target, callback, events.count, events,
                                         Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr else { throw RegistrationError(status: status) }

        registrationID &+= 1
        let key = EventHotKeyID(signature: signature, id: registrationID)
        let result = RegisterEventHotKey(shortcut.keyCode, shortcut.modifiers, key, target, 0, &hotkey)
        guard result == noErr else {
            unregister()
            throw RegistrationError(status: result)
        }
        self.onEdge = onEdge
    }

    public func unregister() {
        if let hotkey { UnregisterEventHotKey(hotkey) }
        if let handler { RemoveEventHandler(handler) }
        hotkey = nil
        handler = nil
        if pressed { onEdge?(false) }
        pressed = false
        onEdge = nil
    }

    private func receive(signature: OSType, id: UInt32, kind: UInt32) -> OSStatus {
        guard signature == self.signature, id == registrationID else { return OSStatus(eventNotHandledErr) }
        let down = kind == UInt32(kEventHotKeyPressed)
        if down != pressed {
            pressed = down
            onEdge?(down)
        }
        return noErr
    }
}
