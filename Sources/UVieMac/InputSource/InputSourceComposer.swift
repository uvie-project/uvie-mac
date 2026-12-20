import Cocoa

/// A keyboard event delivered to the input method, distilled from the
/// `NSEvent` by `UVieInputController` (`event.characters` already carries
/// Shift/Caps Lock case).
struct KeyInput {
    let keyCode: UInt16
    let characters: String?
    let command: Bool
    let control: Bool
    let option: Bool
}

extension KeyInput {
    /// Distill an `NSEvent` key event. `event.characters` already carries
    /// Shift/Caps Lock case; only the chord modifiers that change the
    /// key's meaning are kept.
    init(event: NSEvent) {
        let flags = event.modifierFlags
        self.init(
            keyCode: event.keyCode,
            characters: event.characters,
            command: flags.contains(.command),
            control: flags.contains(.control),
            option: flags.contains(.option)
        )
    }
}

/// The composing-word owner for the input-method process. It renders the
/// current word through the text-input protocol (`setMarkedText`, or direct
/// UTF-16 range replacement) instead of the synthetic backspaces the event
/// tap posts. Each IMK input session owns its own composition.
final class InputSourceComposer {
    /// How the composing word is shown to the client.
    enum Style: String {
        /// Marked (underlined) text - the stable default, works everywhere
        /// the text-input protocol is implemented.
        case marked
        /// No underline. Chrome needs committed text, other clients use
        /// attributed marked text with the underline disabled.
        case plain
        /// Replace the word's UTF-16 range in place - no marked text. Falls
        /// back per-app to `.marked` when the client reports a selection
        /// state the replacement cannot trust.
        case direct
    }

    private enum Rendering {
        case marked, plain, direct, chrome
    }

    // Chrome's web view maps even underlineStyle=0 to a thin underline.
    // Its address bar discards the attributes and adds its own underline.
    private static let chromeClients = Set([
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev",
        "com.google.Chrome.canary", "org.chromium.Chromium",
    ].flatMap { [$0, $0 + ".helper", $0 + ".helper.renderer"] })

    /// Cursor-moving / focus-moving / deletion keys that end the composing
    /// session without committing a boundary char. Mirrors the break-key set
    /// the event tap uses (`EventTap.breakKeyCodes`), minus the keys that
    /// have their own branch here (Backspace, Escape, Return).
    private static let flushKeyCodes: Set<UInt16> = [
        48,   // Tab
        115, 116, 119, 121,       // Home, PageUp, End, PageDown
        123, 124, 125, 126,       // arrows
        114, 117,                 // Help, Forward Delete
    ]

    let engine = EngineBridge()

    private(set) var style: Style = .plain
    private(set) var vietnameseEnabled = true
    private(set) var autoCapitalizeEnabled = false
    private(set) var excludedApps: Set<String> = []
    private var isAtSentenceStart = true
    private var sentenceStartMemory: [String: Bool] = [:]
    private var sentenceStartMemoryApp = ""
    /// The text currently shown as marked text ("" when none).
    private(set) var markedText = ""
    /// The word already committed to the field in direct and Chrome modes.
    private var directWord = ""
    private var directWordLength = 0
    /// The caret position the next `.direct` replacement expects to see -
    /// nil until the first replacement of the word lands.
    private var expectedCaret: Int?
    /// Only the URL marker and its position are needed, not the address.
    private var chromeURL: (marker: String, markerEnd: Int, caret: Int)?
    /// Bundle IDs that failed direct-mode preconditions in this process
    /// lifetime - they fall back to marked text from the next word on.
    private(set) var directUnsupported: Set<String> = []
    /// The input method loaded by the last `reloadSettings` - a change
    /// mid-word must flush the old composition first.
    private var loadedInputMethod: String?
    /// Set when a settings change interrupted a live marked word: the word
    /// is finalized as shown by the NEXT entry point that has a client.
    /// IMK clients are not retained - the adapter is per-key.
    private var pendingMarkedFinalize = false
    private let macroManager = MacroManager.shared

    init() {
        reloadSettings()
    }

    /// Re-read every setting through `UserDefaults.standard` (the app suite
    /// is added by `InputSourceRuntime`, so the app's values are visible).
    /// If the method, style or language toggle changed mid-word the old
    /// composition is finalized as shown first - re-rendering it under
    /// different rules would corrupt it.
    func reloadSettings() {
        let defaults = UserDefaults.standard
        let newMethod = defaults.string(forKey: DefaultsKey.inputMethod) ?? "telex"
        let newEnabled = defaults.bool(forKey: DefaultsKey.engineEnabled)
        let newStyle = Style(rawValue: defaults.string(forKey: DefaultsKey.inputSourceStyle) ?? Style.plain.rawValue)
            ?? .plain
        let wordInProgress = engine.isComposing || !markedText.isEmpty || directWordLength > 0 || chromeURL != nil
        let changed = (loadedInputMethod != nil && loadedInputMethod != newMethod)
            || newEnabled != vietnameseEnabled
            || newStyle != style
        if wordInProgress && changed {
            // The client is not retained (IMK adapters are per-key), so
            // finalizing is deferred: drop the engine state but keep
            // `markedText` - the next handle/flush inserts it as shown.
            engine.reset()
            clearDirectState()
            pendingMarkedFinalize = !markedText.isEmpty
        }
        loadedInputMethod = newMethod
        EngineSettings.apply(to: engine, defaults: defaults)
        if InputSourceRuntime.isInputMethodProcess {
            macroManager.reloadFromDefaults()
        }
        autoCapitalizeEnabled = defaults.bool(forKey: DefaultsKey.uppercaseFirstChar)
        vietnameseEnabled = newEnabled
        style = newStyle
        excludedApps = getExcludedApps().union(getBypassApps())
    }

    /// Old preferences can still request direct mode before Settings opens.
    /// Never let its marked-text fallback reintroduce an underline in Chrome.
    private func effectiveStyle(for bundleID: String) -> Rendering {
        if style != .marked && Self.chromeClients.contains(bundleID) {
            return .chrome
        }
        if style == .direct && !directUnsupported.contains(bundleID) {
            return .direct
        }
        // A direct-mode failure falls back to the no-underline marked text
        // (not the underlined one), keeping the look the user chose.
        return style == .marked ? .marked : .plain
    }

    /// The marked text currently on screen - exposed for the controller and
    /// tests (`composingText` in the spec).
    var composingText: String { markedText }

    /// Handle one key. Returns true when the key was consumed by the
    /// composer (the client must not process it further).
    func handle(key: KeyInput, client: TextInputClient) -> Bool {
        let bundleID = client.clientBundleID
        if !sentenceStartMemoryApp.isEmpty && bundleID != sentenceStartMemoryApp {
            discardComposition()
        }
        let rendering = effectiveStyle(for: bundleID)
        finalizePendingMarkedText(client, style: rendering)
        syncSentenceApp(to: bundleID)

        // An app the user excluded: finalize and pass through natively.
        guard !excludedApps.contains(bundleID) else {
            flush(client)
            return false
        }

        // Command/Ctrl chords and Option glyphs insert or delete text the
        // engine never sees - finalize and pass through.
        if key.command || key.control || key.option {
            flush(client)
            return false
        }

        // English mode: pass through natively, except auto-capitalizing the
        // first letter of a sentence when enabled (and keeping sentence-start
        // state in sync for when the user switches back to Vietnamese).
        if !vietnameseEnabled {
            flush(client)
            return handleEnglishMode(key: key, client: client)
        }

        if continueChromeURL(key: key, client: client) { return false }

        switch key.keyCode {
        case 51: // Backspace
            if !engine.isComposing {
                // Nothing of ours to delete: drop any stale state and let
                // the app delete the character natively.
                engine.reset()
                return false
            }
            // Drain invisible raw keys exactly like the event tap does: a
            // raw key that renders nothing produces an empty diff, so keep
            // popping until the screen changes or the word is gone.
            var (bs, out) = engine.backspace()
            if bs == 0 && out.isEmpty && engine.isComposing {
                for _ in 0..<EventTap.maxBackspaceDrain {
                    (bs, out) = engine.backspace()
                    if bs > 0 || !out.isEmpty || !engine.isComposing { break }
                }
            }
            let empty = !engine.isComposing
            let consumed = renderShownWord(empty ? "" : engine.currentOutput(), key: key,
                                           style: rendering, client: client)
            if empty { clearCompositionState() }
            return consumed

        case 53: // Escape
            // EVKey-style restore: replace the rendered word with the literal
            // keystrokes. An empty raw means the word outgrew the engine's
            // raw buffer; a raw equal to the render means nothing to restore.
            if engine.isComposing {
                let out = engine.currentOutput()
                let raw = engine.rawChars()
                if !raw.isEmpty, raw != out {
                    if restoreWord(raw, style: rendering, client: client) {
                        engine.reset()
                        clearCompositionState()
                        return true
                    }
                    // Direct-mode preconditions failed - leave the render on
                    // screen and let the Escape through.
                    return false
                }
            }
            flush(client)
            return false

        case 36, 76: // Return, keypad Enter
            commitWord(boundary: "\n", style: rendering, client: client)
            // No post-commit caret tracking in this mode - the engine starts
            // a fresh sentence (mirrors the tap's Enter handling).
            engine.reset()
            clearCompositionState()
            isAtSentenceStart = true
            return false

        default:
            break
        }

        // Arrows, Tab, Home/End/PageUp/PageDown, Forward Delete, function
        // keys: the caret moves somewhere the engine cannot track.
        if Self.flushKeyCodes.contains(key.keyCode) {
            flush(client)
            return false
        }

        // A single character event: decide text vs. boundary vs. feedable.
        guard let characters = key.characters, let ch = characters.first, characters.count == 1 else {
            // Function keys and other non-text events end the composition.
            flush(client)
            return false
        }

        // The engine only understands ASCII: a non-ASCII key inserts natively.
        guard let ascii = ch.asciiValue, ascii >= 32 else {
            updateSentenceStartState(after: ch)
            flush(client)
            return false
        }

        // Whitespace and ASCII punctuation end the word: commit it, note the
        // separator the same way the tap's `afterWordBreak` does, and let the
        // app insert the character natively.
        if ch.isWhitespace || (!ch.isLetter && !ch.isNumber) {
            if rendering == .chrome, ch == "/" || ch == ".",
               let consumed = beginChromeURL(on: ch, key: key, client: client) {
                return consumed
            }
            // Macro expansion on Space - same conditions as `handleSpace`.
            if ch == " ", macroManager.isEnabled() {
                let currentText = engine.committedText() + engine.currentOutput()
                if let expansion = macroManager.findExpansion(for: currentText) {
                    replaceWord(with: expansion, style: rendering, client: client)
                    engine.reset()
                    clearCompositionState()
                    return false // the space lands natively after the expansion
                }
            }
            let wasComposing = engine.isComposing
            commitWord(boundary: ch, style: rendering, client: client)
            updateSentenceStartState(after: ch)
            // No caret tracking here, so the tap's idle-caret branches map to:
            // a separator right after the just-committed word (or inside its
            // tracked trailing gap) is noted; anything else is untracked.
            if wasComposing || engine.trailingGap > 0 {
                engine.noteSeparator(ch)
            } else {
                engine.reset()
            }
            return false
        }

        // ASCII letter or digit: apply auto-capitalize if at sentence start, then feed.
        let transformed = applyAutoCapitalize(to: ch)
        updateSentenceStartState(after: ch)
        let (bs, out) = engine.feed(char: transformed)
        if bs == 0 && out.isEmpty && !engine.isComposing {
            // The engine declined the key - let the app handle it natively
            // (mirrors the tap's "engine didn't process it" guard).
            flush(client)
            return false
        }
        return renderShownWord(engine.currentOutput(), key: key, style: rendering, client: client)
    }

    // MARK: - Rendering

    /// A repeated Telex modifier normally cancels itself ("www" -> "ww").
    /// Only a confirmed URL prefix makes the following keys literal. Return
    /// nil for ordinary punctuation so normal word commits still run.
    private func beginChromeURL(on ch: Character, key: KeyInput, client: TextInputClient) -> Bool? {
        let marker: String
        let end: Int
        let consumed: Bool
        if ch == "/" {
            guard !engine.isComposing, engine.trailingGap == 2 else { return nil }
            let sel = client.selectedRange()
            guard sel.location >= 2, sel.location < Int(UInt32.max),
                  client.text(in: NSRange(location: sel.location - 2, length: 2)) == ":/",
                  client.selectedRange() == sel else { return nil }
            marker = "://"
            end = sel.location + 1
            consumed = false
        } else {
            let raw = engine.rawChars()
            guard raw.lowercased() == "www" else { return nil }
            // Restore the prefix and type its dot in one edit, including
            // any highlighted completion the dot would replace.
            marker = raw + "."
            consumed = renderChrome(marker, key: key, client: client)
            guard let expectedCaret else { return consumed }
            end = expectedCaret
        }
        discardComposition()
        chromeURL = (marker, end, end)
        isAtSentenceStart = false
        return consumed
    }

    private func continueChromeURL(key: KeyInput, client: TextInputClient) -> Bool {
        guard var url = chromeURL else { return false }
        chromeURL = nil
        let sel = client.selectedRange()
        // The address bar and the next web field may have the same caret.
        let length = url.marker.utf16.count
        guard sel.location == url.caret,
              client.text(in: NSRange(location: url.markerEnd - length, length: length)) == url.marker else {
            return false
        }
        if key.keyCode == 51 {
            if sel.length == 0 { url.caret -= 1 }
        } else {
            guard let chars = key.characters, chars.count == 1, let byte = chars.first?.asciiValue,
                  (33...126).contains(byte), !Self.flushKeyCodes.contains(key.keyCode) else { return false }
            url.caret += 1
        }
        if url.caret >= url.markerEnd { chromeURL = url }
        return true
    }

    /// Return false when the client should handle the original key itself.
    private func renderShownWord(_ word: String, key: KeyInput, style: Rendering, client: TextInputClient) -> Bool {
        switch style {
        case .marked, .plain:
            client.setMarkedText(word, underlined: style != .plain)
            markedText = word
            return true
        case .chrome:
            return renderChrome(word, key: key, client: client)
        case .direct:
            let old = directWordLength
            let sel = client.selectedRange()
            guard directPreconditionsHold(sel: sel, wordLength: old) else {
                markDirectUnsupported(client)
                return false
            }
            let (tailNew, tailOldLen) = divergentTail(from: directWord, to: word)
            let range: NSRange = tailOldLen == 0
                ? NSRange(location: NSNotFound, length: 0)
                : NSRange(location: sel.location - tailOldLen, length: tailOldLen)
            client.insertText(tailNew, replacementRange: range)
            directWord = word
            directWordLength = word.utf16.count
            expectedCaret = sel.location - tailOldLen + tailNew.utf16.count
            return true
        }
    }

    /// Ordinary typing and single-character deletes stay native, including
    /// Chrome's selection and autocomplete handling. Only a conversion needs
    /// an IMK edit. Never replay a full preedit when the renderer is behind.
    private func renderChrome(_ word: String, key: KeyInput? = nil, client: TextInputClient) -> Bool {
        let sel = client.selectedRange()
        let typing = key != nil && key?.keyCode != 51
        guard sel.location >= 0, sel.location < Int(UInt32.max),
              sel.length >= 0, sel.length < Int(UInt32.max) - sel.location,
              sel.length == 0 || typing else {
            discardComposition()
            return false
        }
        if let expectedCaret, expectedCaret != sel.location {
            // A click can switch fields without ending the IMK session.
            // Let Chrome type this key and track it as a fresh word so the
            // very next key can accent it. Never replay the previous word.
            discardComposition()
            if typing, let ch = key?.characters?.first, ch.isLetter || ch.isNumber {
                let (removed, output) = engine.feed(char: ch)
                if removed == 0 && output == String(ch) {
                    directWord = output
                    directWordLength = output.utf16.count
                    self.expectedCaret = sel.location + directWordLength
                } else {
                    engine.reset()
                }
            }
            return false
        }

        let start = sel.location - directWordLength
        let (tail, removed) = divergentTail(from: directWord, to: word)
        let nativeAppend = typing && removed == 0 && key?.characters == tail
        let nativeDelete = key?.keyCode == 51 && removed == 1 && tail.isEmpty
        if !nativeAppend && !nativeDelete {
            if directWordLength > 0 {
                // Validate the entire edit, including an inline completion.
                // A stale length must never extend a replacement past the field.
                let previous = NSRange(location: start, length: directWordLength + sel.length)
                guard sel.length <= 2048, let text = client.text(in: previous),
                      text.utf16.prefix(directWordLength).elementsEqual(directWord.utf16),
                      client.selectedRange() == sel else {
                    discardComposition()
                    return false
                }
            }
            // A printable key replaces the highlighted completion too. Never
            // extend a Backspace, Escape or boundary edit into a selection.
            let range = removed == 0
                ? NSRange(location: NSNotFound, length: 0)
                : NSRange(location: sel.location - removed, length: removed + sel.length)
            if removed != 0 || !tail.isEmpty {
                client.insertText(tail, replacementRange: range)
            }
        }
        directWord = word
        directWordLength = word.utf16.count
        expectedCaret = start + directWordLength
        return !nativeAppend && !nativeDelete
    }

    /// Commit the composing word, if any, and finalize it on screen.
    /// `boundary` is the separator key that ended the word - the engine's
    /// commit rules (spelling, English restore) apply only here.
    private func commitWord(boundary: Character, style: Rendering, client: TextInputClient) {
        guard engine.isComposing else {
            // Nothing composing: a leftover marked text still gets finalized.
            if !markedText.isEmpty {
                client.insertText(markedText, replacementRange: NSRange(location: NSNotFound, length: 0))
                markedText = ""
            }
            return
        }
        let shown = engine.currentOutput()
        let (bs, out) = engine.commitWith(boundary: boundary)
        let shownChars = Array(shown)
        guard bs <= shownChars.count else {
            // A cross-word retro rewrite reaching older committed words.
            switch style {
            case .chrome:
                // Only the current word has an anchor and can be verified.
                discardComposition()
            case .direct:
                let sel = client.selectedRange()
                guard directPreconditionsHold(sel: sel, wordLength: bs) else {
                    markDirectUnsupported(client)
                    return
                }
                client.insertText(
                    out,
                    replacementRange: NSRange(location: sel.location - bs, length: bs)
                )
                clearDirectState()
            case .marked, .plain:
                // The ring can no longer prove the marked text matches the
                // engine's history - commit what is shown and start clean.
                client.insertText(shown, replacementRange: NSRange(location: NSNotFound, length: 0))
                markedText = ""
                engine.reset()
            }
            return
        }
        // `out` is the engine's replacement suffix - the boundary char itself
        // is passed through to the app, never part of it.
        let final = String(shownChars.dropLast(bs)) + out
        switch style {
        case .chrome:
            if final != directWord {
                _ = renderChrome(final, client: client)
            }
            clearDirectState()
        case .marked, .plain:
            client.insertText(final, replacementRange: NSRange(location: NSNotFound, length: 0))
            markedText = ""
        case .direct:
            let sel = client.selectedRange()
            guard directPreconditionsHold(sel: sel, wordLength: directWordLength) else {
                markDirectUnsupported(client)
                return
            }
            let (tailNew, tailOldLen) = divergentTail(from: directWord, to: final)
            let range: NSRange = tailOldLen == 0
                ? NSRange(location: NSNotFound, length: 0)
                : NSRange(location: sel.location - tailOldLen, length: tailOldLen)
            client.insertText(tailNew, replacementRange: range)
            // The boundary char the app inserts moves the caret - the next
            // word's preconditions start fresh.
            clearDirectState()
        }
    }

    /// Finalize whatever is shown without the boundary rules: a key that
    /// cannot be handled passes through, but the word on screen stays
    /// exactly as rendered - a flush is not a word boundary, so the
    /// engine's commit rules (which can restore raw keystrokes) never run.
    func flush(_ client: TextInputClient) {
        let bundleID = client.clientBundleID
        guard sentenceStartMemoryApp.isEmpty || sentenceStartMemoryApp == bundleID else {
            discardComposition()
            return
        }
        let rendering = effectiveStyle(for: bundleID)
        finalizePendingMarkedText(client, style: rendering)
        finalizeShown(client, style: rendering)
    }

    /// An interrupted marked word becomes final text exactly as shown the
    /// first time a client is available again.
    private func finalizePendingMarkedText(_ client: TextInputClient, style: Rendering) {
        guard pendingMarkedFinalize else { return }
        // The user may have moved from a web field to the address bar while
        // switching to plain mode. Do not commit a lost mark at the new caret.
        if style == .chrome {
            let range = client.markedTextRange
            guard range.location != NSNotFound, range.length == markedText.utf16.count,
                  client.text(in: range) == markedText, client.markedTextRange == range else {
                discardComposition()
                return
            }
        }
        client.insertText(markedText, replacementRange: NSRange(location: NSNotFound, length: 0))
        markedText = ""
        pendingMarkedFinalize = false
    }

    /// Finalize the shown word and drop every engine and render state.
    private func finalizeShown(_ client: TextInputClient, style: Rendering) {
        if style == .marked || style == .plain, !markedText.isEmpty {
            client.insertText(markedText, replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        discardComposition()
    }

    func discardComposition() {
        engine.reset()
        clearCompositionState()
    }

    /// The client is going away (commitComposition/deactivateServer):
    /// finalize the live composition exactly as shown.
    func abandonWord(_ client: TextInputClient) {
        flush(client)
    }

    // MARK: - Direct-mode helpers

    /// The UTF-16 tail the current replacement touches: the common prefix
    /// stays, `old` contributes `oldTailLength` UTF-16 units of text to
    /// delete and `new` contributes the string to insert.
    private func divergentTail(from old: String, to new: String) -> (tail: String, oldTailLength: Int) {
        let old16 = Array(old.utf16)
        let new16 = Array(new.utf16)
        var prefix = 0
        while prefix < old16.count, prefix < new16.count, old16[prefix] == new16[prefix] {
            prefix += 1
        }
        let tail = String(String(decoding: new16[prefix...], as: UTF16.self))
        return (tail, old16.count - prefix)
    }

    /// The selection state a direct replacement requires: a known caret
    /// (`length == 0`) at or after the tracked word end, matching the
    /// expected caret once one was established.
    private func directPreconditionsHold(sel: NSRange, wordLength: Int) -> Bool {
        sel.location != NSNotFound
            && sel.length == 0
            && sel.location >= wordLength
            && (expectedCaret == nil || sel.location == expectedCaret)
    }

    /// This client cannot do direct replacement reliably (asynchronous
    /// selection or an ignored replacement range). Fall back to marked text
    /// for it - and never replace text on a failed precondition.
    private func markDirectUnsupported(_ client: TextInputClient) {
        directUnsupported.insert(client.clientBundleID)
        engine.reset()
        clearDirectState()
    }

    private func clearDirectState() {
        directWord = ""
        directWordLength = 0
        expectedCaret = nil
        chromeURL = nil
    }

    private func clearCompositionState() {
        markedText = ""
        pendingMarkedFinalize = false
        clearDirectState()
    }

    /// Escape restore: replace the whole on-screen word with `text` as final
    /// text. Returns false when direct-mode preconditions fail.
    private func restoreWord(_ text: String, style: Rendering, client: TextInputClient) -> Bool {
        switch style {
        case .chrome:
            return renderChrome(text, client: client)
        case .marked, .plain:
            client.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            return true
        case .direct:
            let sel = client.selectedRange()
            guard directPreconditionsHold(sel: sel, wordLength: directWordLength),
                  sel.location >= directWordLength else {
                markDirectUnsupported(client)
                return false
            }
            client.insertText(
                text,
                replacementRange: NSRange(location: sel.location - directWordLength, length: directWordLength)
            )
            clearDirectState()
            return true
        }
    }

    /// Replace the whole on-screen word with `text` (macro expansion).
    /// Marked text is replaced through the insert-with-no-range contract;
    /// a direct word is swapped as one range. On a failed direct
    /// precondition nothing is replaced and the app is marked unsupported.
    private func replaceWord(with text: String, style: Rendering, client: TextInputClient) {
        _ = restoreWord(text, style: style, client: client)
    }

    // MARK: - Auto-capitalize & sentence tracking

    private func syncSentenceApp(to bundleID: String) {
        guard !bundleID.isEmpty, bundleID != sentenceStartMemoryApp else { return }
        if !sentenceStartMemoryApp.isEmpty {
            sentenceStartMemory[sentenceStartMemoryApp] = isAtSentenceStart
        }
        isAtSentenceStart = sentenceStartMemory[bundleID] ?? true
        sentenceStartMemoryApp = bundleID
    }

    private func applyAutoCapitalize(to char: Character) -> Character {
        guard autoCapitalizeEnabled && isAtSentenceStart, char.isLetter else { return char }
        isAtSentenceStart = false
        return char.uppercased().first ?? char
    }

    private func updateSentenceStartState(after char: Character) {
        if char == "." || char == "!" || char == "?" {
            isAtSentenceStart = true
        } else if char.isLetter || char.isNumber {
            isAtSentenceStart = false
        }
    }

    private func handleEnglishMode(key: KeyInput, client: TextInputClient) -> Bool {
        if key.keyCode == 36 || key.keyCode == 76 {
            isAtSentenceStart = true
            return false
        }
        guard let characters = key.characters, let ch = characters.first, characters.count == 1 else {
            return false
        }
        let transformed = applyAutoCapitalize(to: ch)
        updateSentenceStartState(after: ch)
        if transformed != ch {
            client.insertText(String(transformed), replacementRange: NSRange(location: NSNotFound, length: 0))
            return true
        }
        return false
    }
}
