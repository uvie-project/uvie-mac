import Cocoa
import InputMethodKit

/// Minimal seam over the host app's text field for the input-method path.
/// Implemented by `IMKClientAdapter` in production and by fakes in tests, so
/// `InputSourceComposer` logic is unit-testable without IMK.
protocol TextInputClient: AnyObject {
    /// Bundle identifier of the app the text field belongs to.
    var clientBundleID: String { get }
    /// The current selection/caret. `location` is NSNotFound when unknown.
    func selectedRange() -> NSRange
    /// Only the exact requested UTF-16 range is usable for a replacement.
    func text(in range: NSRange) -> String?
    /// The current field's marked range, if any.
    var markedTextRange: NSRange { get }
    /// Insert final text. `NSRange(location: NSNotFound, length: 0)` inserts
    /// at the caret / replaces the marked text.
    func insertText(_ text: String, replacementRange: NSRange)
    /// Show `text` as marked (composing) text with the caret at its end.
    /// An empty string clears the marked text.
    func setMarkedText(_ text: String)
    /// Same, choosing whether the marked text is drawn underlined.
    func setMarkedText(_ text: String, underlined: Bool)
}

extension TextInputClient {
    func setMarkedText(_ text: String, underlined: Bool) { setMarkedText(text) }
}

/// Adapts an `IMKTextInput` client to `TextInputClient`.
final class IMKClientAdapter: TextInputClient {
    private let client: IMKTextInput

    init(_ client: IMKTextInput) {
        self.client = client
    }

    var clientBundleID: String {
        client.bundleIdentifier() ?? ""
    }

    func selectedRange() -> NSRange {
        client.selectedRange()
    }

    var markedTextRange: NSRange { client.markedRange() }

    func text(in range: NSRange) -> String? {
        var actual = NSRange(location: NSNotFound, length: 0)
        guard let text = client.string(from: range, actualRange: &actual),
              actual == range, text.utf16.count == range.length else { return nil }
        return text
    }

    func insertText(_ text: String, replacementRange: NSRange) {
        client.insertText(text, replacementRange: replacementRange)
    }

    func setMarkedText(_ text: String) {
        setMarkedText(text, underlined: true)
    }

    func setMarkedText(_ text: String, underlined: Bool) {
        // Only clients that honor the attribute can hide a marked underline.
        // Chrome plain mode must not call this method at all.
        let value: Any = underlined ? text : NSAttributedString(
            string: text,
            attributes: [
                .underlineStyle: NSUnderlineStyle([]).rawValue,
                .markedClauseSegment: 0,
            ])
        client.setMarkedText(
            value,
            selectionRange: NSRange(location: text.utf16.count, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
    }
}
