import AppKit
import ApplicationServices
import Dispatch
import Foundation
import Synchronization

public final class ZoomAccessibilityHintProvider: ZoomSpeakerHintProviding, Sendable {
    private final class Request: Sendable {
        let waiting: Mutex<CheckedContinuation<[String], Never>?>

        init(_ continuation: CheckedContinuation<[String], Never>) {
            waiting = Mutex(continuation)
        }

        func finish(_ names: [String]) {
            let continuation = waiting.withLock { state in
                let continuation = state
                state = nil
                return continuation
            }
            continuation?.resume(returning: names)
        }
    }

    private let busy = Mutex(false)
    private let worker = DispatchQueue(label: "listen.zoom-accessibility", qos: .utility)

    public init() {}

    public func hints() async -> [String] {
        let acquired = busy.withLock { busy in
            guard !busy else { return false }
            busy = true
            return true
        }
        guard acquired else { return [] }
        return await withCheckedContinuation { continuation in
            let request = Request(continuation)
            let deadline = DispatchTime.now() + .milliseconds(250)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: deadline) { request.finish([]) }
            worker.async {
                defer { self.busy.withLock { $0 = false } }
                let names = Self.readZoom(until: deadline)
                request.finish(DispatchTime.now() < deadline ? names : [])
            }
        }
    }

    private static func readZoom(until deadline: DispatchTime) -> [String] {
        guard AXIsProcessTrusted(),
              let zoom = NSRunningApplication.runningApplications(withBundleIdentifier: "us.zoom.xos").first
        else { return [] }
        let app = AXUIElementCreateApplication(zoom.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.10)

        var pending = attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        var active = Set<String>()
        var roster = Set<String>()
        var gallery = false
        var scanned = 0
        while let element = pending.popLast(), scanned < 100 {
            guard DispatchTime.now() < deadline else { return [] }
            scanned += 1
            AXUIElementSetMessagingTimeout(element, 0.06)
            let labels = [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute].compactMap {
                attribute(element, $0) as? String
            }
            for label in labels {
                let text = label.lowercased()
                if text.contains("stop share") || text.contains("stop sharing")
                    || text.contains("is sharing") || text.contains("screen sharing") || text.contains("shared screen")
                    || text == "speaker view" || text.contains("switch to gallery view") {
                    return []
                }
                if text == "gallery view" || text.contains("switch to speaker view") { gallery = true }
                if let name = name(in: label, after: "Active speaker: ") ?? name(in: label, before: ", active speaker") {
                    active.insert(name)
                } else if let name = name(in: label, after: "Participant: ") {
                    roster.insert(name)
                }
            }
            if let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] {
                pending.append(contentsOf: children.prefix(100))
            }
        }
        guard gallery, pending.isEmpty else { return [] }
        return (active.isEmpty ? roster : active).sorted()
    }

    private static func name(in text: String, after prefix: String) -> String? {
        guard text.lowercased().hasPrefix(prefix.lowercased()) else { return nil }
        return participantName(String(text.dropFirst(prefix.count)))
    }

    private static func name(in text: String, before suffix: String) -> String? {
        guard text.lowercased().hasSuffix(suffix.lowercased()) else { return nil }
        return participantName(String(text.dropLast(suffix.count)))
    }

    private static func participantName(_ value: String) -> String? {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.lowercased().hasSuffix("(you)") else { return nil }
        return name
    }

    private static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value
    }
}
