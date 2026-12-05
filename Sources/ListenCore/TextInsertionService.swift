import AppKit
import ApplicationServices
import Foundation

public protocol TextInserting: Sendable {
    func insert(_ text: String) async throws
}

public enum TextInsertionError: Error, Equatable, Sendable {
    case accessibilityRequired, clipboardUnavailable, pasteEventUnavailable
}

@MainActor
public final class PasteboardTextInserter: TextInserting {
    private let pasteboard: NSPasteboard
    private let preparePaste: @MainActor () throws -> (@MainActor () -> Void)
    private let waitForPaste: @MainActor () async -> Void

    public convenience init() {
        self.init(pasteboard: .general, preparePaste: Self.pasteAction) {
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    init(pasteboard: NSPasteboard, preparePaste: @escaping @MainActor () throws -> (@MainActor () -> Void),
         waitForPaste: @escaping @MainActor () async -> Void) {
        self.pasteboard = pasteboard
        self.preparePaste = preparePaste
        self.waitForPaste = waitForPaste
    }

    public static var hasAccessibilityAccess: Bool { AXIsProcessTrusted() }

    public func insert(_ text: String) async throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let paste = try preparePaste()
        let changeBeforeSnapshot = pasteboard.changeCount
        let snapshot = try (pasteboard.pasteboardItems ?? []).map { original in
            let copy = NSPasteboardItem()
            for type in original.types {
                guard let data = original.data(forType: type), copy.setData(data, forType: type) else {
                    throw TextInsertionError.clipboardUnavailable
                }
            }
            return copy
        }
        guard pasteboard.changeCount == changeBeforeSnapshot else { throw TextInsertionError.clipboardUnavailable }

        let item = NSPasteboardItem()
        guard item.setString(text, forType: .string) else { throw TextInsertionError.clipboardUnavailable }
        let change = pasteboard.clearContents()
        defer {
            if pasteboard.changeCount == change {
                pasteboard.clearContents()
                if !snapshot.isEmpty { _ = pasteboard.writeObjects(snapshot) }
            }
        }
        guard pasteboard.writeObjects([item]), pasteboard.changeCount == change else {
            throw TextInsertionError.clipboardUnavailable
        }
        paste()
        await waitForPaste()
    }

    private static func pasteAction() throws -> @MainActor () -> Void {
        guard hasAccessibilityAccess else { throw TextInsertionError.accessibilityRequired }
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: false) else {
            throw TextInsertionError.pasteEventUnavailable
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        return {
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }
}
