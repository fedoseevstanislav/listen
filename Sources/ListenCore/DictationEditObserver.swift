import AppKit
import Foundation

@MainActor
public final class DictationEditObserver {
    private var observation: Task<Void, Never>?

    public init() {}

    deinit { observation?.cancel() }

    public func observe(anchor: DictationInsertionAnchor, isAllowed: @escaping @MainActor () -> Bool,
                        onCorrections: @escaping @MainActor ([(spoken: String, written: String)]) -> Void) {
        cancel()
        guard isAllowed() else { return }
        observation = Task {
            var lastCandidate: String?
            for _ in 0..<14 {
                do { try await Task.sleep(for: .milliseconds(1_500)) } catch { return }
                guard !Task.isCancelled, isAllowed(),
                      let app = NSWorkspace.shared.frontmostApplication,
                      app.bundleIdentifier == anchor.frontmostBundleID, app.processIdentifier == anchor.processID,
                      let current = Self.editedSlice(for: anchor) else { return }
                if current.fieldCleared || current.text == lastCandidate {
                    if let lastCandidate {
                        let pairs = DictationCorrectionLearner.detectCorrections(
                            original: anchor.insertedText, edited: lastCandidate
                        )
                        if !pairs.isEmpty { onCorrections(pairs) }
                    }
                    return
                }
                lastCandidate = current.text.isEmpty || current.text == anchor.insertedText ? nil : current.text
            }
        }
    }

    public func cancel() {
        observation?.cancel()
        observation = nil
    }

    private static func editedSlice(for anchor: DictationInsertionAnchor) -> (text: String, fieldCleared: Bool)? {
        let element = anchor.element
        let characterCount = DictationTextField.characterCount(element)
        let value = characterCount == nil ? DictationTextField.boundedValue(element) : nil
        guard let length = characterCount ?? value?.length else { return nil }
        if length == 0 { return ("", true) }

        // Exclude the text that followed the paste selection so it cannot become a suggestion.
        guard length >= anchor.startLocation, length - anchor.startLocation >= anchor.trailingUTF16Length
        else { return nil }
        let editedLength = length - anchor.startLocation - anchor.trailingUTF16Length
        guard editedLength <= anchor.insertedUTF16Length + 32 else { return nil }
        if editedLength == 0 { return ("", false) }
        let range = CFRange(location: anchor.startLocation, length: editedLength)
        if let text = DictationTextField.string(element, in: range), text.utf16.count == editedLength {
            return (text, false)
        }
        guard let fallback = value ?? DictationTextField.boundedValue(element), fallback.length == length else {
            return nil
        }
        return (fallback.substring(with: NSRange(location: range.location, length: range.length)), false)
    }
}
