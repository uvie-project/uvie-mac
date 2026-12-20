import Cocoa
import InputMethodKit

/// The IMK server-side controller for the UVie input method. All composing
/// logic lives in the session's `InputSourceComposer`; this class only
/// translates IMK callbacks into `KeyInput`/`TextInputClient` calls.
/// No candidate window, no menu.
@objc(UVieInputController)
final class UVieInputController: IMKInputController {
    private lazy var composer = InputSourceComposer()
    private var settingsGeneration = InputSourceRuntime.settingsGeneration
    private weak var previousClient: AnyObject?
    private var previousClientID: String?

    /// The address bar and the page can report identical text and selection.
    /// Compare IMK identities on a sender change, not on every keystroke or
    /// against the short-lived adapter. Never keep the old client alive.
    private func adapter(for input: IMKTextInput) -> IMKClientAdapter {
        if previousClient !== input as AnyObject {
            let identifier = input.uniqueClientIdentifierString()
            if identifier == nil || identifier != previousClientID {
                composer.discardComposition()
            }
            previousClient = input as AnyObject
            previousClientID = identifier
        }
        return IMKClientAdapter(input)
    }

    private func refreshSettings() {
        composer.reloadSettings()
        settingsGeneration = InputSourceRuntime.settingsGeneration
    }

    override func recognizedEvents(_ sender: Any!) -> Int {
        return Int(NSEvent.EventTypeMask.keyDown.rawValue)
    }

    override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard event.type == .keyDown, let input = sender as? IMKTextInput else {
            return false
        }
        if settingsGeneration != InputSourceRuntime.settingsGeneration {
            refreshSettings()
        }
        return composer.handle(
            key: KeyInput(event: event),
            client: adapter(for: input)
        )
    }

    private func finishComposition(_ sender: Any?) {
        if let input = sender as? IMKTextInput {
            composer.abandonWord(adapter(for: input))
        } else {
            composer.discardComposition()
        }
    }

    override func commitComposition(_ sender: Any!) {
        finishComposition(sender)
        super.commitComposition(sender)
    }

    override func deactivateServer(_ sender: Any!) {
        finishComposition(sender)
        super.deactivateServer(sender)
    }

    override func activateServer(_ sender: Any!) {
        refreshSettings()
        super.activateServer(sender)
    }
}
