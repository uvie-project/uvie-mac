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
            client: IMKClientAdapter(input)
        )
    }

    override func commitComposition(_ sender: Any!) {
        if let input = sender as? IMKTextInput {
            composer.abandonWord(IMKClientAdapter(input))
        }
        super.commitComposition(sender)
    }

    override func deactivateServer(_ sender: Any!) {
        if let input = sender as? IMKTextInput {
            composer.abandonWord(IMKClientAdapter(input))
        }
        super.deactivateServer(sender)
    }

    override func activateServer(_ sender: Any!) {
        refreshSettings()
        super.activateServer(sender)
    }
}
