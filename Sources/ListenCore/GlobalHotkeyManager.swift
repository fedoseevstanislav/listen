import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import IOKit.hidsystem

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
    public static let rightOption = Self(keyCode: UInt32(kVK_RightOption), modifiers: 0)
    public static let leftOption = Self(keyCode: UInt32(kVK_Option), modifiers: 0)
    public static let rightCommand = Self(keyCode: UInt32(kVK_RightCommand), modifiers: 0)
    public static let functionKey = Self(keyCode: UInt32(kVK_Function), modifiers: 0)

    public var isModifierOnly: Bool {
        modifiers == 0 && Self.modifierOnlySpec(for: keyCode) != nil
    }

    public var isFunctionKey: Bool {
        modifiers == 0 && Self.functionKeyCodes.contains(Int(keyCode))
    }

    public var isValid: Bool {
        if modifiers == 0 { return isModifierOnly || isFunctionKey }
        return Self.modifierOnlySpec(for: keyCode) == nil && keyCode != UInt32(kVK_CapsLock)
    }

    public var displayName: String {
        if modifiers == 0, let spec = Self.modifierOnlySpec(for: keyCode) { return spec.name }

        let key: String
        if let index = Self.functionKeyCodes.firstIndex(of: Int(keyCode)) {
            key = "F\(index + 1)"
        } else {
            key = Self.keyNames[Int(keyCode)] ?? "Key \(keyCode)"
        }
        var symbols = ""
        if modifiers & UInt32(controlKey) != 0 { symbols += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { symbols += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { symbols += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { symbols += "⌘" }
        let separator = !symbols.isEmpty && key.count > 1 ? " " : ""
        return symbols + separator + key
    }

    fileprivate typealias ModifierSpec = (name: String, deviceMask: UInt, flag: NSEvent.ModifierFlags)

    fileprivate static func modifierOnlySpec(for keyCode: UInt32) -> ModifierSpec? {
        modifierSpecs[Int(keyCode)]
    }

    fileprivate static let modifierMask = modifierSpecs.values.reduce(UInt(0)) {
        $0 | $1.deviceMask | $1.flag.rawValue
    }

    private static let modifierSpecs: [Int: ModifierSpec] = [
        kVK_RightOption: ("Right ⌥", UInt(NX_DEVICERALTKEYMASK), .option),
        kVK_Option: ("Left ⌥", UInt(NX_DEVICELALTKEYMASK), .option),
        kVK_RightCommand: ("Right ⌘", UInt(NX_DEVICERCMDKEYMASK), .command),
        kVK_Command: ("Left ⌘", UInt(NX_DEVICELCMDKEYMASK), .command),
        kVK_RightControl: ("Right ⌃", UInt(NX_DEVICERCTLKEYMASK), .control),
        kVK_Control: ("Left ⌃", UInt(NX_DEVICELCTLKEYMASK), .control),
        kVK_RightShift: ("Right ⇧", UInt(NX_DEVICERSHIFTKEYMASK), .shift),
        kVK_Shift: ("Left ⇧", UInt(NX_DEVICELSHIFTKEYMASK), .shift),
        kVK_Function: ("Fn", NSEvent.ModifierFlags.function.rawValue, .function),
    ]

    private static let functionKeyCodes = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
    ]

    private static let keyNames: [Int: String] = [
        kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D", kVK_ANSI_E: "E",
        kVK_ANSI_F: "F", kVK_ANSI_G: "G", kVK_ANSI_H: "H", kVK_ANSI_I: "I", kVK_ANSI_J: "J",
        kVK_ANSI_K: "K", kVK_ANSI_L: "L", kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O",
        kVK_ANSI_P: "P", kVK_ANSI_Q: "Q", kVK_ANSI_R: "R", kVK_ANSI_S: "S", kVK_ANSI_T: "T",
        kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X", kVK_ANSI_Y: "Y",
        kVK_ANSI_Z: "Z",
        kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3", kVK_ANSI_4: "4",
        kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7", kVK_ANSI_8: "8", kVK_ANSI_9: "9",
        kVK_ANSI_Equal: "=", kVK_ANSI_Minus: "-", kVK_ANSI_LeftBracket: "[", kVK_ANSI_RightBracket: "]",
        kVK_ANSI_Quote: "'", kVK_ANSI_Semicolon: ";", kVK_ANSI_Backslash: "\\", kVK_ANSI_Comma: ",",
        kVK_ANSI_Slash: "/", kVK_ANSI_Period: ".", kVK_ANSI_Grave: "`",
        kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫",
        kVK_ForwardDelete: "Forward Delete", kVK_Escape: "⎋",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Home: "Home", kVK_End: "End", kVK_PageUp: "Page Up", kVK_PageDown: "Page Down",
    ]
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
    private var eventTap: CFMachPort?
    private var eventSource: CFRunLoopSource?
    private var localKeyboardMonitor: Any?
    private var modifierShortcut: DictationShortcut?
    private var pressed = false
    private var cancelledModifier = false
    private var swallowingEscape = false
    private var onEscape: (@MainActor () -> Bool)?
    private var onChordCancel: (@MainActor () -> Void)?
    private var onEdge: (@MainActor (Bool) -> Void)?

    public init() {}

    isolated deinit {
        if let hotkey { UnregisterEventHotKey(hotkey) }
        if let handler { RemoveEventHandler(handler) }
        if let eventSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), eventSource, .commonModes) }
        if let eventTap { CFMachPortInvalidate(eventTap) }
        if let localKeyboardMonitor { NSEvent.removeMonitor(localKeyboardMonitor) }
    }

    public nonisolated static func modifierOnlyEventEdge(
        shortcut: DictationShortcut, eventKeyCode: UInt16, rawFlags: UInt, currentlyPressed: Bool
    ) -> Bool? {
        guard shortcut.modifiers == 0, let spec = DictationShortcut.modifierOnlySpec(for: shortcut.keyCode)
        else { return nil }

        let exactKeyDown = rawFlags & spec.deviceMask != 0
        if currentlyPressed { return exactKeyDown ? nil : false }

        // Exclude this key and its aggregate flag, but keep the opposite side's device bit.
        let otherModifiers = DictationShortcut.modifierMask & ~(spec.deviceMask | spec.flag.rawValue)
        guard UInt32(eventKeyCode) == shortcut.keyCode, exactKeyDown, rawFlags & otherModifiers == 0
        else { return nil }
        return true
    }

    public func register(_ shortcut: DictationShortcut, onEdge: @escaping @MainActor (Bool) -> Void) throws {
        guard shortcut.isValid else { throw RegistrationError(status: OSStatus(paramErr)) }
        unregister()
        if shortcut.isModifierOnly {
            modifierShortcut = shortcut
            self.onEdge = onEdge
            retryKeyboardTap()
            return
        }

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
        if pressed {
            if onChordCancel != nil {
                if !cancelledModifier { onChordCancel?() }
            } else {
                onEdge?(false)
            }
        }
        pressed = false
        cancelledModifier = false
        modifierShortcut = nil
        onEdge = nil
    }

    public func monitorKeyboard(onEscape: @escaping @MainActor () -> Bool,
                                onChordCancel: @escaping @MainActor () -> Void) {
        self.onEscape = onEscape
        self.onChordCancel = onChordCancel
        retryKeyboardTap()
    }

    public func retryKeyboardTap() {
        guard eventTap == nil, onEscape != nil || modifierShortcut != nil else { return }
        let mask = [CGEventType.flagsChanged, .keyDown, .keyUp].reduce(CGEventMask(0)) {
            $0 | (CGEventMask(1) << $1.rawValue)
        }
        // Observe modifier edges and chord keys in the same event stream before AppKit dispatch.
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let manager = Unmanaged<GlobalHotkeyManager>.fromOpaque(context).takeUnretainedValue()
            let keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
            let rawFlags = UInt(truncatingIfNeeded: event.flags.rawValue)
            let swallow = MainActor.assumeIsolated {
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if manager.pressed { manager.onChordCancel?() }
                    manager.pressed = false
                    manager.cancelledModifier = false
                    manager.swallowingEscape = false
                    if let tap = manager.eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
                    return false
                }
                return manager.receiveKeyboardEvent(type, keyCode: keyCode, rawFlags: rawFlags)
            }
            return swallow ? nil : Unmanaged.passUnretained(event)
        }
        if let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                      eventsOfInterest: mask, callback: callback,
                                      userInfo: Unmanaged.passUnretained(self).toOpaque()),
           let source = CFMachPortCreateRunLoopSource(nil, tap, 0) {
            if let localKeyboardMonitor { NSEvent.removeMonitor(localKeyboardMonitor) }
            localKeyboardMonitor = nil
            eventTap = tap
            eventSource = source
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            return
        }

        guard localKeyboardMonitor == nil else { return }
        localKeyboardMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown, .keyUp]) { [weak self] event in
            let type: CGEventType = switch event.type {
            case .flagsChanged: .flagsChanged
            case .keyUp: .keyUp
            default: .keyDown
            }
            let keyCode = event.keyCode
            let rawFlags = event.modifierFlags.rawValue
            let swallow = MainActor.assumeIsolated {
                self?.receiveKeyboardEvent(type, keyCode: keyCode, rawFlags: rawFlags) ?? false
            }
            return swallow ? nil : event
        }
    }

    nonisolated static func isChordKey(_ keyCode: UInt16) -> Bool {
        UInt32(keyCode) != UInt32(kVK_CapsLock) && DictationShortcut.modifierOnlySpec(for: UInt32(keyCode)) == nil
    }

    private func receiveKeyboardEvent(_ type: CGEventType, keyCode: UInt16, rawFlags: UInt) -> Bool {
        if type == .flagsChanged, let shortcut = modifierShortcut,
           let down = Self.modifierOnlyEventEdge(shortcut: shortcut, eventKeyCode: keyCode,
                                                rawFlags: rawFlags, currentlyPressed: pressed) {
            pressed = down
            if !cancelledModifier { onEdge?(down) }
            if !down { cancelledModifier = false }
        }
        if type == .keyDown {
            if modifierShortcut != nil, pressed, !cancelledModifier, Self.isChordKey(keyCode), let onChordCancel {
                cancelledModifier = true
                onChordCancel()
            }
            if keyCode == UInt16(kVK_Escape) {
                if !swallowingEscape { swallowingEscape = onEscape?() ?? false }
                return swallowingEscape
            }
        }
        if type == .keyUp, keyCode == UInt16(kVK_Escape), swallowingEscape {
            swallowingEscape = false
            return true
        }
        return false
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
