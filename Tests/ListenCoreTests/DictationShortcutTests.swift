import AppKit
import Carbon.HIToolbox
import Foundation
import IOKit.hidsystem
import Testing
@testable import ListenCore

@Suite
struct DictationShortcutTests {
    @Test(arguments: [
        DictationShortcut.rightOption, .optionSpace,
        .init(keyCode: UInt32(kVK_ANSI_V), modifiers: UInt32(cmdKey | shiftKey)),
        .init(keyCode: UInt32(kVK_F5), modifiers: 0),
    ])
    func codableRoundTrip(shortcut: DictationShortcut) throws {
        let data = try JSONEncoder().encode(shortcut)
        #expect(try JSONDecoder().decode(DictationShortcut.self, from: data) == shortcut)
        #expect(try JSONDecoder().decode([String: UInt32].self, from: data) == [
            "keyCode": shortcut.keyCode, "modifiers": shortcut.modifiers,
        ])
    }

    @Test
    func decodesLegacyOptionSpace() throws {
        let legacy = Data(#"{"keyCode":49,"modifiers":2048}"#.utf8)
        #expect(try JSONDecoder().decode(DictationShortcut.self, from: legacy) == .optionSpace)
    }

    @Test(arguments: [
        (kVK_RightOption, UInt(NX_DEVICERALTKEYMASK), NSEvent.ModifierFlags.option, "Right ⌥"),
        (kVK_Option, UInt(NX_DEVICELALTKEYMASK), .option, "Left ⌥"),
        (kVK_RightCommand, UInt(NX_DEVICERCMDKEYMASK), .command, "Right ⌘"),
        (kVK_Command, UInt(NX_DEVICELCMDKEYMASK), .command, "Left ⌘"),
        (kVK_RightControl, UInt(NX_DEVICERCTLKEYMASK), .control, "Right ⌃"),
        (kVK_Control, UInt(NX_DEVICELCTLKEYMASK), .control, "Left ⌃"),
        (kVK_RightShift, UInt(NX_DEVICERSHIFTKEYMASK), .shift, "Right ⇧"),
        (kVK_Shift, UInt(NX_DEVICELSHIFTKEYMASK), .shift, "Left ⇧"),
        (kVK_Function, NSEvent.ModifierFlags.function.rawValue, .function, "Fn"),
    ])
    func standaloneModifier(keyCode: Int, deviceMask: UInt, flag: NSEvent.ModifierFlags, name: String) {
        let shortcut = DictationShortcut(keyCode: UInt32(keyCode), modifiers: 0)
        #expect(shortcut.isModifierOnly)
        #expect(shortcut.isValid)
        #expect(!shortcut.isFunctionKey)
        #expect(shortcut.displayName == name)

        let flags = deviceMask | flag.rawValue
        #expect(GlobalHotkeyManager.modifierOnlyEventEdge(
            shortcut: shortcut, eventKeyCode: UInt16(keyCode), rawFlags: flags, currentlyPressed: false
        ) == true)
        #expect(GlobalHotkeyManager.modifierOnlyEventEdge(
            shortcut: shortcut, eventKeyCode: UInt16(keyCode), rawFlags: flags, currentlyPressed: true
        ) == nil)
        #expect(GlobalHotkeyManager.modifierOnlyEventEdge(
            shortcut: shortcut, eventKeyCode: UInt16(keyCode), rawFlags: 0, currentlyPressed: true
        ) == false)
    }

    @Test(arguments: [
        (kVK_F1, 1), (kVK_F2, 2), (kVK_F3, 3), (kVK_F4, 4), (kVK_F5, 5),
        (kVK_F6, 6), (kVK_F7, 7), (kVK_F8, 8), (kVK_F9, 9), (kVK_F10, 10),
        (kVK_F11, 11), (kVK_F12, 12), (kVK_F13, 13), (kVK_F14, 14), (kVK_F15, 15),
        (kVK_F16, 16), (kVK_F17, 17), (kVK_F18, 18), (kVK_F19, 19), (kVK_F20, 20),
    ])
    func functionKey(keyCode: Int, number: Int) {
        let shortcut = DictationShortcut(keyCode: UInt32(keyCode), modifiers: 0)
        #expect(!shortcut.isModifierOnly)
        #expect(shortcut.isFunctionKey)
        #expect(shortcut.isValid)
        #expect(shortcut.displayName == "F\(number)")
    }

    @Test(arguments: [
        (kVK_Space, optionKey, "⌥ Space"), (kVK_ANSI_V, cmdKey | shiftKey, "⇧⌘V"),
        (kVK_ANSI_D, controlKey | shiftKey, "⌃⇧D"),
        (kVK_ANSI_J, cmdKey | shiftKey | controlKey | optionKey, "⌃⌥⇧⌘J"),
        (kVK_Return, cmdKey, "⌘↩"), (kVK_Tab, controlKey, "⌃⇥"), (kVK_Delete, optionKey, "⌥⌫"),
        (kVK_ForwardDelete, cmdKey, "⌘ Forward Delete"), (kVK_F5, controlKey, "⌃ F5"),
        (kVK_LeftArrow, cmdKey, "⌘←"), (kVK_RightArrow, cmdKey, "⌘→"),
        (kVK_UpArrow, cmdKey, "⌘↑"), (kVK_DownArrow, cmdKey, "⌘↓"),
        (kVK_ANSI_0, cmdKey, "⌘0"), (kVK_ANSI_Slash, cmdKey, "⌘/"), (kVK_Escape, controlKey, "⌃⎋"),
    ])
    func combination(keyCode: Int, modifiers: Int, name: String) {
        let shortcut = DictationShortcut(keyCode: UInt32(keyCode), modifiers: UInt32(modifiers))
        #expect(!shortcut.isModifierOnly)
        #expect(!shortcut.isFunctionKey)
        #expect(shortcut.isValid)
        #expect(shortcut.displayName == name)
    }

    @Test(arguments: [
        (kVK_ANSI_A, 0), (kVK_Space, 0), (kVK_Escape, 0), (kVK_RightOption, cmdKey),
        (kVK_Function, shiftKey), (kVK_CapsLock, 0), (kVK_CapsLock, controlKey),
    ])
    func rejectsUnsupportedShortcuts(keyCode: Int, modifiers: Int) {
        let shortcut = DictationShortcut(keyCode: UInt32(keyCode), modifiers: UInt32(modifiers))
        #expect(!shortcut.isModifierOnly)
        #expect(!shortcut.isFunctionKey)
        #expect(!shortcut.isValid)
    }

    @Test
    func rightOptionRequiresAnUnaccompaniedRightOptionPress() {
        let option = NSEvent.ModifierFlags.option.rawValue
        let left = UInt(NX_DEVICELALTKEYMASK)
        let right = UInt(NX_DEVICERALTKEYMASK)

        func edge(_ keyCode: Int, _ rawFlags: UInt, pressed: Bool = false) -> Bool? {
            GlobalHotkeyManager.modifierOnlyEventEdge(
                shortcut: .rightOption, eventKeyCode: UInt16(keyCode), rawFlags: rawFlags, currentlyPressed: pressed
            )
        }

        #expect(edge(kVK_Option, option | left) == nil)
        #expect(edge(kVK_Option, option | right) == nil)
        #expect(edge(kVK_RightOption, option) == nil)
        #expect(edge(kVK_RightOption, option | right | NSEvent.ModifierFlags.command.rawValue) == nil)
        #expect(edge(kVK_RightOption, option | right | NSEvent.ModifierFlags.control.rawValue) == nil)
        #expect(edge(kVK_RightOption, option | right | NSEvent.ModifierFlags.shift.rawValue) == nil)
        #expect(edge(kVK_RightOption, option | left | right) == nil)
        #expect(edge(kVK_RightOption, option | right | NSEvent.ModifierFlags.function.rawValue) == nil)
        #expect(edge(kVK_Option, option | left | right, pressed: true) == nil)
        #expect(edge(kVK_Option, option | left, pressed: true) == false)
    }

    @Test @MainActor
    func managerRejectsABareLetter() {
        let manager = GlobalHotkeyManager()
        let shortcut = DictationShortcut(keyCode: UInt32(kVK_ANSI_A), modifiers: 0)
        #expect(throws: GlobalHotkeyManager.RegistrationError(status: OSStatus(paramErr))) {
            try manager.register(shortcut) { _ in Issue.record("Unexpected shortcut event") }
        }
    }
}
