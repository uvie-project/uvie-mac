import Cocoa
import Carbon

// MARK: - EventTap - Main event dispatcher

extension EventTap {
    /// Main event-tap callback. Dispatches to specialized handlers based on
    /// event type and key code.
    func handle(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        // Re-enable the tap if the system disabled it (callback timeout,
        // system sleep). Don't re-enable if we intentionally disabled it
        // for an excluded app — that would defeat the purpose.
        // kCGEventTapDisabledByTimeout = 0xFFFFFFFE,
        // kCGEventTapDisabledByUserInput = 0xFFFFFFFF
        let rawType = type.rawValue
        if rawType == 0xFFFFFFFE || rawType == 0xFFFFFFFF {
            // Judge by the current app, not `lastExcludedState`: a keyDown's
            // AX refresh can set that flag without disabling the tap, and a
            // timeout while it was stale left the tap dead (typing stopped
            // until the app was restarted).
            if let tap, !cachedExcludedApps.contains(appDetector.bundleID) {
                lastExcludedState = false
                CGEvent.tapEnable(tap: tap, enable: true)
                // Reset Fn tracking state — the tap was disabled (timeout or
                // user input), so any Fn release events were missed. Stale
                // fnIsDown could cause the next non-Fn flagsChanged (Cmd,
                // Shift, Option) to be misidentified as an Fn release.
                fnIsDown = false
                fnWasTap = false
                // Same for the modifier-only chord tap — the release events
                // were missed while the tap was down.
                customChordTapArmed = false
                Logger.shared.warn("EventTap: tap was disabled (rawType=\(rawType)), re-enabled, Fn state reset")
            }
            // Keystrokes reached the app raw while the tap was down — the
            // composing state, committed-word history and caret tracking no
            // longer match the screen. Drop them all (outside the `if let tap`
            // guard so it still runs when the tap reference is gone).
            _engine.reset()
            editCaretBack = 0
            invalidateWebContentCache()
            // Key cycles in flight were interrupted by the disable — the
            // matching keyUps may never arrive (or arrive for keys the app
            // never saw). Forget them so a later keyDown starts clean.
            passedThroughKeys.removeAll()
            // Synthetic events posted before the disable may never be observed
            // coming back either - drop the in-flight count so typing is not
            // stuck on the re-post path waiting for them.
            pendingSynthetic = 0
            return Unmanaged.passRetained(event)
        }

        // Skip our own synthetic events. Each posted keyDown comes back
        // through the tap once the system dispatches it, so this is also where
        // the in-flight count drains (`pendingSynthetic`). Only keyDowns are
        // counted: warm-up phantoms and `releaseSyntheticModifiers` post
        // keyUps, which never carry text or deletions.
        if event.getIntegerValueField(.eventSourceStateID) == syntheticTag {
            if type == .keyDown, pendingSynthetic > 0 {
                pendingSynthetic -= 1
            }
            return Unmanaged.passRetained(event)
        }

        // Secure input (password fields, Terminal → Secure Keyboard Entry):
        // the system drops synthetic events, so consuming a key and posting a
        // replacement makes the field look dead (every ASCII key vanishes).
        // Pass everything through untouched and drop the composition — the
        // text behind the engine's back changed without it seeing it.
        if isSecureEventInputEnabled() {
            _engine.reset()
            editCaretBack = 0
            return Unmanaged.passRetained(event)
        }

        // Bypass system UI apps and raw-input / remote-desktop clients
        if shouldBypass {
            if _engine.isComposing {
                _engine.reset()
                editCaretBack = 0
            }
            return Unmanaged.passRetained(event)
        }

        // Safety net: the CGEventTap is disabled entirely when the user is
        // in an excluded app (see `updateExcludedTapState` in EventTap.swift).
        // If a keystroke arrives before the tap was disabled (very fast app
        // switch), pass it through untouched.
        if isExcludedApp {
            if !lastExcludedState {
                _engine.reset()
                editCaretBack = 0
                invalidateWebContentCache()
                // Focus is leaving the app; any key cycle still tracked
                // belongs to it and its keyUp will not come through here.
                passedThroughKeys.removeAll()
                lastExcludedState = true
            }
            return Unmanaged.passRetained(event)
        } else if lastExcludedState {
            lastExcludedState = false
        }

        // Global hotkey: Fn tap toggles Vietnamese / English
        if handleHotkey(type: type, event: event) {
            return nil
        }

        // The UVie input method is the current input source: its process
        // owns the composing word through the text-input protocol, so every
        // keyboard event passes through untouched. Only the language-toggle
        // hotkey above (custom hotkey, Fn tap, modifier-only chord) stays
        // live so the user can still switch languages.
        if inputSourceActive {
            return Unmanaged.passRetained(event)
        }

        // Pass through flags changes. A Cmd/Ctrl/Fn press is a potential
        // app-switch trigger (Cmd+Space → Spotlight, Ctrl+Space input source,
        // Globe key) — arm the one-shot AX refresh so the next keyDown in an
        // unclassified app re-resolves the bundleID. Shift is excluded:
        // Shift presses are common (capital letters) and never switch apps.
        if type == .flagsChanged {
            let flags = event.flags
            if flags.contains(.maskCommand) || flags.contains(.maskControl)
                || flags.contains(.maskSecondaryFn) {
                axRefreshAttempts = EventTap.axRefreshMaxAttempts
            }
            return Unmanaged.passRetained(event)
        }

        // Mouse down/drag starts a new editing session (selection, click, etc.).
        // Reset the engine so stale composing state cannot be applied after the
        // user selects text with the mouse. Also reset auto-capitalize state —
        // clicking into a new text field means we don't know if we're at a
        // sentence start, so default to true (safe for new text fields).
        // A click can also change the focused app without a workspace
        // notification (menu-bar Spotlight icon) — arm the AX refresh.
        //
        // Save isAtSentenceStart before resetting — but ONLY on the initial
        // down: dragged events fire repeatedly during a drag and would
        // overwrite the pre-click value with the already-reset `true`. If
        // this click switches to a different app, handleSentenceStartAcross
        // AppSwitch restores the saved value (the click was an app-switch,
        // not a cursor reposition) and files it under the leaving app in the
        // per-app memory. Without this, clicking to switch back to an app
        // mid-sentence causes the next letter to be incorrectly capitalized.
        if type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown ||
           type == .leftMouseDragged || type == .rightMouseDragged {
            _engine.reset()
            editCaretBack = 0
            invalidateWebContentCache()
            // A click while the modifier chord is held (e.g. shift-click
            // selection) is not a chord tap — disarm.
            customChordTapArmed = false
            // Same for a click while Fn is held: Fn+click is not a bare Fn
            // tap (the release used to fire the language toggle).
            fnIsDown = false
            fnWasTap = false
            if type == .leftMouseDown || type == .rightMouseDown {
                savedIsAtSentenceStart = isAtSentenceStart
            }
            isAtSentenceStart = true
            axRefreshAttempts = EventTap.axRefreshMaxAttempts
            return Unmanaged.passRetained(event)
        }

        // Only handle keyDown/keyUp
        guard type == .keyDown || type == .keyUp else {
            return Unmanaged.passRetained(event)
        }

        // Discard any saved sentence-start state from a mouse-down. If an app
        // switch had followed the mouse down, observeAppSwitch would have
        // already restored it. Reaching here means no switch occurred (click
        // within the same app), so the reset to `true` stays.
        if type == .keyDown {
            savedIsAtSentenceStart = nil
        }

        // If the CGEventSource is nil (rare, but possible if construction
        // failed), we cannot post synthetic events. Pass everything through
        // to avoid consuming keystrokes that can't be replaced — a lost
        // keystroke is worse than no Vietnamese processing.
        guard eventSource != nil else {
            return Unmanaged.passRetained(event)
        }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags
        var app = appDetector.bundleID
        perfBegin()

        // Spotlight and other system UI overlays don't trigger
        // didActivateApplicationNotification, so bundleID stays stale as
        // the previous app. When a potential app-switch trigger was observed
        // (Cmd/Ctrl/Fn keyDown, mouse down — see `axRefreshAttempts`), spend
        // budgeted attempts on fresh AX lookups. The budget matters for
        // Cmd+Space: the Space keyDown itself spends one attempt while
        // Spotlight is still opening (AX still reports the previous app), so
        // the remaining attempts must keep retrying until the lookup returns
        // a DIFFERENT app — only then is the detection consumed. The AX call
        // is ~1-5ms, so the cost stays bounded at N lookups per trigger.
        //
        // Compound/chromium apps are deliberately NOT skipped: Spotlight is
        // most often opened from a browser or an editor (Cmd+Space while
        // Safari/Chrome/Notes/TextEdit/Mail is focused). Skipping the refresh
        // for those apps meant Spotlight was never detected: the keystrokes
        // kept routing through the CGEvent path, which Spotlight ignores
        // (the reason AX mode exists), so typing there was lost. Only apps
        // that cannot hide another focus target are skipped: excluded apps
        // (the tap is disabled) and AX apps (already resolved).
        if type == .keyDown,
           axRefreshAttempts > 0,
           !cachedExcludedApps.contains(app),
           !axApps.contains(app) {
            appDetector.refreshBundleID()
            let fresh = appDetector.bundleID
            Logger.shared.info("AX refresh: stale='\(app)' fresh='\(fresh)' attempts=\(axRefreshAttempts)")
            if fresh != app {
                axRefreshAttempts = 0
                // A switch the workspace never announced (Spotlight, panels).
                // `observeAppSwitch` never ran, so the composing word from the
                // previous app is still live and gets diffed into the new one:
                // typing "đó", Cmd+Space, then "w" fed the stale word to the
                // AX injector and Spotlight showed "ớ". Treat the detection as
                // the app switch it is.
                _engine.reset()
                axInjector.reset()
                editCaretBack = 0
                invalidateWebContentCache()
                customChordTapArmed = false
                // The keys in flight belong to the app we just left.
                passedThroughKeys.removeAll()
                handleSentenceStartAcrossAppSwitch(to: fresh)
            } else {
                axRefreshAttempts -= 1
            }
            app = fresh
        }

        // Detect text-selection shortcuts. The diff engine tracks text at the
        // insertion point only; when the user selects text and types over it,
        // our state becomes invalid, so reset the engine.
        if type == .keyDown && isSelectionShortcut(keyCode: keyCode, flags: flags) {
            _engine.reset()
            editCaretBack = 0
            invalidateWebContentCache()
        }

        // Plain Left/Right arrow steps: commit the composing word (it stays
        // on screen) and track the caret offset so typing at a word end
        // re-enters that word (LabanKey-style post-commit editing). This
        // MUST run before the modifier-cursor reset below: real hardware
        // arrow events carry function-key flags (.maskSecondaryFn and
        // .maskNumericPad) even with no modifier held, and that reset would
        // wipe the committed-word history on every arrow press. Only real
        // movement modifiers (Cmd/Ctrl/Option, plus Shift = selection,
        // handled above) still fall through to the reset.
        if type == .keyDown,
           keyCode == 123 || keyCode == 124,
           !flags.contains(.maskCommand), !flags.contains(.maskControl),
           !flags.contains(.maskAlternate), !flags.contains(.maskShift),
           !isAXApp {
            if _engine.isComposing {
                commitAndInject()
                // The just-committed word becomes the newest committed word —
                // its end IS the caret position, so the anchor re-roots here.
                // Left lands one char inside the word end (+1); Right lands
                // one char right of it (-1). Applying the +/- to the previous
                // offset (which was measured from the OLD anchor and drifts
                // with every transform keystroke) produced wrong caretBacks:
                // the edit either missed entirely or rewrote the wrong word,
                // and the typed char fell through to feed() and was inserted
                // literally mid-word.
                editCaretBack = keyCode == 123 ? 1 : -1
                // The commit re-anchored the caret, but whether the arrow
                // moved the real caret is unconfirmed.
                caretDrift = true
            } else if keyCode == 123, editCaretBack < 0, _engine.trailingGapHasControl {
                // Left into a gap holding a control separator the app may
                // never have inserted (a chat app's Enter sent and cleared
                // the field): its geometry is unconfirmed, so the key goes
                // native and the anchor drops. Right only moves within or
                // past the tracked gap; an overshoot resets on the next key.
                _engine.reset()
                editCaretBack = 0
            } else {
                editCaretBack += keyCode == 123 ? 1 : -1
                caretDrift = true
            }
            // A caret step applied before an in-flight replace lands at the
            // wrong position, so queue it behind the replace.
            if repostWhileSyntheticPending(type: type, keyCode: keyCode, flags: flags, event: event) {
                perfEnd("break-arrow-repost", keyCode: keyCode, app: app)
                return nil
            }
            perfEnd("break-arrow", keyCode: keyCode, app: app)
            return Unmanaged.passRetained(event)
        }

        // Pass through modifier combinations (except Option+Backspace which we handle specially)
        let isAlternateOnly = flags.contains(.maskAlternate) &&
                             !flags.contains(.maskCommand) &&
                             !flags.contains(.maskControl) &&
                             !flags.contains(.maskSecondaryFn)
        let isOptionBackspace = isAlternateOnly && keyCode == 51

        // Cmd+Backspace / Ctrl+Backspace delete to line start (or whole line) at the
        // OS level, which the engine cannot observe. If we pass the event through
        // without resetting, the engine keeps stale composing state and the next
        // keystroke diffs against text that no longer matches the screen → ghost
        // characters. Reset so the engine matches the now-empty (or truncated)
        // screen, then let the OS perform the deletion natively.
        //
        // Forward Delete (keyCode 117) with modifiers has the same problem:
        // Option+Forward Del deletes the next word, Cmd+Forward Del deletes to
        // end of line/paragraph — both invisible to the engine.
        if type == .keyDown
            && (keyCode == 51 || keyCode == 117)
            && (flags.contains(.maskCommand) || flags.contains(.maskControl)) {
            _engine.reset()
            editCaretBack = 0
            invalidateWebContentCache()
        }
        if type == .keyDown
            && keyCode == 117
            && (flags.contains(.maskAlternate) || flags.contains(.maskSecondaryFn)) {
            _engine.reset()
            editCaretBack = 0
            invalidateWebContentCache()
        }

        // Cursor-movement with a movement modifier (Cmd/Ctrl/Option/Fn) jumps
        // the cursor to a position the diff engine cannot track (e.g. Cmd+
        // Arrow to line start/end, Option+Arrow word-by-word, Fn+Arrow =
        // Home/End/Page). Without resetting, the engine keeps stale composing
        // state and the next keystroke applies backspaces/suffix at the wrong
        // cursor position → ghost characters (e.g. typing "kiểu á" then
        // Cmd+Arrow left and continuing inserts stray "as"). Shift+arrows are
        // already handled by isSelectionShortcut above.
        if type == .keyDown
            && (flags.contains(.maskCommand) || flags.contains(.maskControl) ||
                flags.contains(.maskAlternate) || flags.contains(.maskSecondaryFn))
            && isCursorMovementKey(keyCode) {
            _engine.reset()
            editCaretBack = 0
            invalidateWebContentCache()
        }

        // Text the engine never saw desyncs the composing word: the next diff
        // backspaces into it and eats it. Paste/cut/undo (Cmd/Ctrl+V/X/Z)
        // insert or remove text behind the engine's back, an Option
        // combination that types a glyph (a dead key: Option+E → ´) does the
        // same, and so does every other Cmd/Ctrl chord: a focus change
        // (Cmd+` / Cmd+Tab / Ctrl+Tab / Cmd+1..9), a readline binding
        // (Ctrl+W/K/U/E/Y/T/D) or an app command moves the caret to another
        // window, tab or line the tap cannot track. Observed: "vie" + Cmd+`
        // + "t" deleted two characters of the NEW window's text. Drop the
        // composition state before those keys reach the app: the rendered
        // word stays on screen and simply stops being editable (same as a
        // mouse click). Cmd+C / Ctrl+C (keyCode 8) copies and changes nothing,
        // and the language-toggle hotkey was already consumed by
        // `handleHotkey` above (its toggle resets the engine itself).
        if type == .keyDown && !isOptionBackspace {
            let isModifierCommand = (flags.contains(.maskCommand) || flags.contains(.maskControl))
                && keyCode != 8 // C copy
            let isOptionGlyph = flags.contains(.maskAlternate)
                && !flags.contains(.maskCommand) && !flags.contains(.maskControl)
                && isTextGlyph(characterFromCGEvent(event))
            if isModifierCommand || isOptionGlyph {
                _engine.reset()
                editCaretBack = 0
                invalidateWebContentCache()
            }
        }

        // Modifier combos pass through untouched. The Cmd/Ctrl/Fn keyDowns
        // that arm the AX refresh budget arrive as .flagsChanged (handled
        // above) — Spotlight doesn't fire didActivateApplicationNotification,
        // so without that arming the bundleID stays stale as the previous app
        // and AX mode never activates.
        // A caret-moving chord (Cmd/Option/Fn+Arrow, Home/End, PageUp/Down) is
        // queued behind any in-flight replace: applied first, it moved the
        // caret the replace was computed for. Other chords (Cmd+C, Cmd+Tab,
        // app shortcuts) still pass natively.
        if (flags.contains(.maskCommand) || flags.contains(.maskControl) ||
           flags.contains(.maskAlternate) || flags.contains(.maskSecondaryFn)) && !isOptionBackspace {
            if isCursorMovementKey(keyCode),
               repostWhileSyntheticPending(type: type, keyCode: keyCode, flags: flags, event: event) {
                return nil
            }
            return Unmanaged.passRetained(event)
        }

        // Pass through Command keys themselves.
        if keyCode == 55 || keyCode == 54 {
            return Unmanaged.passRetained(event)
        }

        // The Globe/Fn key (keyCode 179) is not a text character. With the Fn
        // tap toggle disabled, handleHotkey didn't consume it — pass it
        // through so the system emoji picker / Globe actions keep working.
        // (With the toggle enabled, handleHotkey already consumed it.)
        if keyCode == 179 {
            return Unmanaged.passRetained(event)
        }

        // In English mode, re-post character keys as synthetic events to
        // suppress the OS autocomplete/autocorrect popup. Real hardware
        // keyDown events trigger the popup; synthetic events from a
        // privateState CGEventSource do not.
        guard inputMethodManager.isVietnamese else {
            return handleEnglishMode(type: type, keyCode: keyCode, event: event)
        }

        // Auto-disable on non-Latin keyboard layout (flag cached in
        // `applyEngineSettings` — no UserDefaults read on the hot path)
        if autoDisableOnNonLatinLayout,
           layoutMonitor.isNonLatinLayout {
            // Reset the engine when switching to a non-Latin layout (CJK,
            // Cyrillic, etc.) — the composing buffer holds Latin keystrokes
            // that no longer match the screen. Without this, switching back
            // to a Latin layout can produce ghost characters.
            _engine.reset()
            editCaretBack = 0
            // Pass through when non-Latin layout is active (CJK, Cyrillic, etc.)
            // A text key still has to queue behind an in-flight replace.
            if repostWhileSyntheticPending(type: type, keyCode: keyCode, flags: flags, event: event) {
                return nil
            }
            return Unmanaged.passRetained(event)
        }

        // --- AX mode (Spotlight, etc.) ---
        if isAXApp {
            // Option+Backspace deletes a whole word at the OS level, which the
            // engine cannot observe. The CGEvent path resets in
            // `handleBackspace`; AX mode used to AX-delete a single char, so
            // reset here and let the OS do the word deletion.
            if isOptionBackspace {
                if type == .keyDown {
                    _engine.reset()
                    axInjector.reset()
                    editCaretBack = 0
                }
                return Unmanaged.passRetained(event)
            }
            // Kept at info level: the AX path is the fragile one (macOS moves
            // Spotlight's host process), and this is the line that shows which
            // path handled a keystroke in `log show`.
            if type == .keyDown {
                Logger.shared.info("dispatch AX key=\(keyCode) app=\(app)")
            }
            return handleAXEvent(type: type, keyCode: keyCode, event: event)
        }

        // --- Backspace ---
        if keyCode == 51 {
            return handleBackspace(type: type, keyCode: keyCode, isOptionBackspace: isOptionBackspace, app: app, event: event)
        }

        // --- Space ---
        if keyCode == 49 {
            return handleSpace(type: type, keyCode: keyCode, app: app, event: event)
        }

        // --- Break keys (Enter, Tab, Arrows, etc.) ---
        if isBreakKey(keyCode) {
            return handleBreakKey(type: type, keyCode: keyCode, app: app, event: event)
        }

        // --- Regular character keys ---
        return handleCharacterKey(type: type, keyCode: keyCode, app: app, event: event)
    }

    // MARK: - In-flight synthetic ordering

    /// True for a keyDown that inserts or deletes text, or moves the caret, in
    /// the app when handled natively. Those are the keys whose native delivery
    /// can overtake a synthetic replace that is still in flight.
    private func isTextOrCaretKey(keyCode: Int64, event: CGEvent) -> Bool {
        switch keyCode {
        case 51, 117: // Backspace, Forward Delete
            return true
        case 36, 76, 48, 49: // Enter, keypad Enter, Tab, Space
            return true
        default:
            break
        }
        // Arrows, Home/End, PageUp/PageDown: a caret move applied before the
        // replace puts the following keystrokes at the wrong position.
        if isCursorMovementKey(keyCode) { return true }
        // Printable keys (letters, digits, punctuation) type text. Function
        // keys translate to private-use unicode and are not text.
        guard let glyph = characterFromCGEvent(event) else { return false }
        return isTextGlyph(glyph)
    }

    /// Pass the event through natively - unless synthetic events are still in
    /// flight, in which case the app would apply this key BEFORE them. The
    /// native key then lands in the middle of the pending rewrite: fast typing
    /// glued letters and the Space ended up inside the word ("tieengs " ->
    /// "tiến g"), and a Return submitted a chat message before the rewrite
    /// arrived. The key is consumed and re-posted through the same synthetic
    /// path (same keycode and flags, same tap location), so it queues behind
    /// the in-flight events and the order is FIFO again.
    /// Returns true when the caller must consume the real event. Engine state
    /// handling for the key is untouched - only its delivery changes.
    private func repostWhileSyntheticPending(
        type: CGEventType,
        keyCode: Int64,
        flags: CGEventFlags,
        event: CGEvent
    ) -> Bool {
        guard type == .keyDown,
              syntheticEventsInFlight(),
              isTextOrCaretKey(keyCode: keyCode, event: event) else { return false }
        outputSink.postKey(keyCode: keyCode, flags: flags)
        return true
    }

    // MARK: - Backspace handler

    private func handleBackspace(type: CGEventType, keyCode: Int64, isOptionBackspace: Bool, app: String, event: CGEvent) -> Unmanaged<CGEvent>? {
        // Always pass keyUp through so the OS sees the full key cycle
        if type == .keyUp {
            perfEnd("backspace-keyup", keyCode: keyCode, app: app)
            return Unmanaged.passRetained(event)
        }

        // Option+Backspace: let OS handle word deletion, just reset engine state
        if isOptionBackspace {
            // The OS deletes a whole word natively, which the engine cannot
            // observe. Reset unconditionally (not only when composing) so any
            // V-C-V auto-committed text is also dropped — otherwise the next
            // keystroke diffs against stale state and leaks ghost characters.
            _engine.reset()
            editCaretBack = 0
            // Pass through to let OS handle the word deletion
            // (queued behind any in-flight replace: a word delete applied
            // first would eat text the replace was computed against).
            if repostWhileSyntheticPending(type: type, keyCode: keyCode, flags: event.flags, event: event) {
                perfEnd("backspace-option-repost", keyCode: keyCode, app: app)
                return nil
            }
            perfEnd("backspace-option", keyCode: keyCode, app: app)
            return Unmanaged.passRetained(event)
        }

        // Idle: the caret is either on a committed word's end (the app deletes
        // one char natively and the engine only tracks it) or inside the
        // separators right of it (delete one of them). Anything else is an
        // untracked caret: drop the history and let the OS delete the char.
        if !_engine.isComposing {
            if editCaretBack >= 0 {
                if editCommittedEnabled, !isAXApp,
                   _engine.deleteCharAt(caretBack: editCaretBack) {
                    if Logger.shared.keystrokeTraceEnabled {
                        Logger.shared.keystroke("backspace-at \(editCaretBack) tracked app=\(app)")
                    }
                    // The key passes through: the app deletes the character
                    // itself (one visible char per press, no synthetic
                    // delete + retype racing the key repeat). The word stays
                    // editable — the engine reports the caret offset to adopt.
                    editCaretBack = _engine.lastCaretBack
                    if repostWhileSyntheticPending(type: type, keyCode: keyCode, flags: event.flags, event: event) {
                        perfEnd("backspace-at-repost", keyCode: keyCode, app: app)
                        return nil
                    }
                    perfEnd("backspace-at", keyCode: keyCode, app: app)
                    return Unmanaged.passRetained(event)
                }
                _engine.reset()
                editCaretBack = 0
            } else if editCaretBack < 0, _engine.trailingGapHasControl {
                // The gap holds a control separator the app may never have
                // inserted (a chat app's Enter sent and cleared the field):
                // its geometry is unconfirmed, so the key goes native and
                // the ring is dropped.
                _engine.reset()
                editCaretBack = 0
            } else if !caretDrift, editCaretBack == -_engine.trailingGap,
                      _engine.removeLastSeparator() {
                // The caret sat exactly at the end of the tracked gap with no
                // arrow drift: the deleted separator is the gap's last one and
                // the engine undoes it exactly, landing the caret on the word
                // end (edit-armed). Any other position - inside the gap, or a
                // drifted caret - leaves the deleted separator's identity
                // uncertain, so tracking drops instead of guessing.
                editCaretBack += 1
            } else {
                _engine.reset()
                editCaretBack = 0
            }
            // The delete is the app's job; queue it behind an in-flight
            // replace so it does not eat the chars the replace still owns.
            if repostWhileSyntheticPending(type: type, keyCode: keyCode, flags: event.flags, event: event) {
                perfEnd("backspace-os-repost", keyCode: keyCode, app: app)
                return nil
            }
            perfEnd("backspace-os", keyCode: keyCode, app: app)
            return Unmanaged.passRetained(event)
        }

        var (bs, out) = _engine.backspace()
        // A trailing raw key that renders nothing (a key the engine kept in
        // its raw buffer, e.g. "aow" → screen "ao", "ddf" → "đ") makes the
        // pop report an empty diff. Consuming the Backspace then deletes
        // nothing on screen, so the key looks dead and the user has to press it
        // twice. Keep popping invisible raw keys until the diff touches the
        // screen (or the word is gone); the effective diff is what gets
        // injected below.
        if bs == 0 && out.isEmpty && _engine.isComposing {
            for _ in 0..<EventTap.maxBackspaceDrain {
                (bs, out) = _engine.backspace()
                if bs > 0 || !out.isEmpty || !_engine.isComposing { break }
            }
        }
        if Logger.shared.keystrokeTraceEnabled {
            Logger.shared.keystroke("backspace bs=\(bs) out='\(out)' compound=\(isCompoundApp) chromium=\(isChromium)")
        }
        if bs == 0 && out.isEmpty && !_engine.isComposing {
            // The drain emptied the word — the OS deletes the char left of
            // the caret. The caret is no longer on a tracked word end, so the
            // history is dropped (right of the anchor only a separator).
            if editCaretBack >= 0 {
                _engine.reset()
                editCaretBack = 0
            } else if editCaretBack < 0, _engine.trailingGapHasControl {
                // Same unconfirmed-gap rule as the idle branch: a control
                // separator the app may never have inserted must not have
                // its geometry trusted; the key goes native.
                _engine.reset()
                editCaretBack = 0
            } else if !caretDrift, editCaretBack == -_engine.trailingGap,
                      _engine.removeLastSeparator() {
                // Same policy as the idle branch: only a delete certainly at
                // the end of the gap is undone exactly; anything uncertain
                // drops tracking.
                editCaretBack += 1
            } else {
                _engine.reset()
                editCaretBack = 0
            }
            if repostWhileSyntheticPending(type: type, keyCode: keyCode, flags: event.flags, event: event) {
                perfEnd("backspace-drain-repost", keyCode: keyCode, app: app)
                return nil
            }
            perfEnd("backspace-os", keyCode: keyCode, app: app)
            return Unmanaged.passRetained(event)
        }

        // The engine consumed the backspace while composing: the caret moved
        // by the rendered delta (inserted suffix chars minus erased chars).
        // Only update when tracking right of the anchor (editCaretBack < 0);
        // at editCaretBack == 0 (fresh field or word-end), subtracting a
        // negative delta would turn editCaretBack positive and make the next
        // character reset the engine mid-word.
        if editCaretBack < 0 {
            editCaretBack -= out.unicodeScalars.count - bs
        }

        // CGEvent path: selection-based for compound apps (no flicker),
        // plain backspace for regular apps.
        if bs > 0 {
            if isCompoundApp {
                outputSink.applyCompoundBackspaces(bs: bs, out: out)
            } else {
                outputSink.applyBackspaces(bs)
            }
        }
        outputSink.postText(out)
        perfEnd("backspace", keyCode: keyCode, app: app)
        return nil
    }

    // MARK: - Space handler

    private func handleSpace(type: CGEventType, keyCode: Int64, app: String, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .keyUp {
            perfEnd("space-keyup", keyCode: keyCode, app: app)
            return Unmanaged.passRetained(event)
        }
        if type == .keyDown {
            // Check for macro expansion first
            if macroManager.isEnabled() {
                // Get the current text (committed + composing)
                let currentText = getCurrentText()
                if let expansion = macroManager.findExpansion(for: currentText) {
                    applyMacroExpansion(expansion: expansion, currentText: currentText)
                    perfEnd("space-macro", keyCode: keyCode, app: app)
                    return nil  // Consume the space event
                }
            }

            let wasComposing = _engine.isComposing
            // A rewrite plan consumes the space and re-posts it as text behind
            // the plan; an empty plan leaves the original key on its way.
            let consumed = commitAndInject(boundary: " ") {
                self.outputSink.postText(" ")
            }
            // The anchor moves to the just-committed word's end. When the
            // engine was composing, the caret sits 1 right of it (the space);
            // when idle, the caret was already right of the anchor and just
            // moves 1 further right — unless it sat INSIDE committed text
            // (offset > 0) or somewhere untracked, where the inserted char
            // breaks the ring geometry and the history must be dropped.
            afterWordBreak(wasComposing: wasComposing, separator: " ")

            // Check if the committed text ends with sentence delimiter
            // Note: Space after .!? doesn't make it a new sentence start yet
            // The actual .!? character will set isAtSentenceStart when typed
            if consumed {
                perfEnd("space-consumed", keyCode: keyCode, app: app)
                return nil
            }
            // Empty plan: the space normally lands natively, but a replace
            // from the last letter may still be in flight - passing the space
            // through put it INSIDE the word ("tieengs " -> "tiến g").
            if repostWhileSyntheticPending(type: type, keyCode: keyCode, flags: event.flags, event: event) {
                perfEnd("space-repost", keyCode: keyCode, app: app)
                return nil
            }
        }
        perfEnd("space", keyCode: keyCode, app: app)
        return Unmanaged.passRetained(event)
    }

    /// Shared caret bookkeeping after a word-terminating key landed in the
    /// app (passed through, or re-posted synthetically behind a rewrite plan):
    /// the separator sits at the caret, so the newest committed word grows its
    /// on-screen gap and the caret moves one right of it.
    /// `separator` is the char the app is inserting — the engine needs it to
    /// tell a code identifier (a word glued to `_`, `.`, ...) from prose.
    /// When the caret is not at the end of the tracked separators (inside
    /// committed text, or an untracked spot) the history is dropped.
    /// Mirrors `after_word_break` in uvie-rs's portable dispatcher.
    private func afterWordBreak(wasComposing: Bool, separator: Character) {
        if wasComposing {
            // The commit just recorded the word; the separator lands right
            // after it.
            editCaretBack = 0
            _engine.noteSeparator(separator)
            editCaretBack = -1
        } else if editCaretBack <= 0 && editCaretBack == -_engine.trailingGap {
            // The caret sits at the end of the tracked separators — one more
            // lands there and the gap grows with it.
            _engine.noteSeparator(separator)
            editCaretBack -= 1
        } else {
            _engine.reset()
            editCaretBack = 0
        }
    }

    // MARK: - Break key handler

    private func handleBreakKey(type: CGEventType, keyCode: Int64, app: String, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .keyUp {
            perfEnd("break-keyup", keyCode: keyCode, app: app)
            return Unmanaged.passRetained(event)
        }
        if type == .keyDown {
            // Remaining cursor-movement keys (Up/Down/Home/End/PageUp/
            // PageDown) and Tab (keyCode 48) jump lines or move focus —
            // the single-line anchor model is invalid, so reset. Plain
            // Left/Right arrows never reach here: they are intercepted
            // earlier (before the modifier-cursor reset) to keep the
            // committed-word history alive for post-commit editing.
            if isCursorMovementKey(keyCode) || keyCode == 48 {
                _engine.reset()
                editCaretBack = 0
                invalidateWebContentCache()
                // A caret jump or Tab applied before an in-flight replace
                // lands at the wrong position / in the wrong field.
                if repostWhileSyntheticPending(type: type, keyCode: keyCode, flags: event.flags, event: event) {
                    perfEnd("break-arrow-repost", keyCode: keyCode, app: app)
                    return nil
                }
                perfEnd("break-arrow", keyCode: keyCode, app: app)
                return Unmanaged.passRetained(event)
            }

            // Escape while composing restores the raw keystrokes of the
            // current word (EVKey-style "restore English"): erase the
            // rendered form, post the literal raw chars, drop the
            // composition, and consume the key. When the render already
            // equals the raw input there is nothing to restore, so the
            // normal cancel applies and Escape reaches the app.
            // An empty raw means the word outgrew the engine's raw buffer
            // (its prefix was committed mid-word) — restoring would delete
            // text the raw no longer covers, so cancel instead.
            if keyCode == 53 {
                // Terminals: Escape is a command (vim leaves insert mode),
                // never a "restore raw keys" request — consuming it kept vim
                // in insert mode. The word stays as shown.
                if _engine.isComposing, !isTerminalApp {
                    let out = _engine.currentOutput()
                    let raw = _engine.rawChars()
                    if !raw.isEmpty, raw != out {
                        let bs = out.count
                        if isCompoundApp {
                            outputSink.applyCompoundBackspaces(bs: bs, out: raw)
                        } else {
                            outputSink.applyBackspaces(bs)
                        }
                        outputSink.postText(raw)
                        _engine.reset()
                        editCaretBack = 0
                        invalidateWebContentCache()
                        perfEnd("break-esc-restore", keyCode: keyCode, app: app)
                        return nil
                    }
                }
                // Escape cancels the composing word — reset without
                // committing, matching user expectation that Esc discards
                // in-progress input.
                _engine.reset()
                editCaretBack = 0
                perfEnd("break-esc", keyCode: keyCode, app: app)
                return Unmanaged.passRetained(event)
            }

            // Check for macro expansion first
            if macroManager.isEnabled() {
                let currentText = getCurrentText()
                if let expansion = macroManager.findExpansion(for: currentText) {
                    applyMacroExpansion(expansion: expansion, currentText: currentText)
                    // Enter/Return after macro expansion starts new sentence
                    updateSentenceStartStateForBreakKey(keyCode)
                    perfEnd("break-macro", keyCode: keyCode, app: app)
                    return nil  // Consume the break key event
                }
            }

            let wasComposing = _engine.isComposing
            // Set when a rewrite plan consumed the boundary key, so the shared
            // tail below can consume the original event.
            var consumed = false
            if keyCode == 117 {
                // Forward Delete removes the char right of the caret — the
                // caret itself does not move and NO boundary char is
                // inserted. Commit only a live composition: an idle commit
                // pushes an empty phantom word into the ring, and since the
                // phantom claims a separator char that doesn't exist on
                // screen it shadows the real word at the caret (the next
                // keystroke would "edit" the phantom instead of the word).
                if wasComposing {
                    commitAndInject()
                    // The caret sits at the just-committed word's end.
                    editCaretBack = 0
                }
                // Between the newest word's end and the end of its trailing
                // separators the deletion removes one separator (the gap
                // shrinks, the distance back to the word is unchanged). At
                // the end of the gap it removes untracked text, which leaves
                // the ring intact. Inside committed text the geometry
                // breaks: reset.
                if editCaretBack > 0 {
                    _engine.reset()
                    editCaretBack = 0
                } else if -editCaretBack < _engine.trailingGap {
                    // Inside the tracked separators - which one Forward
                    // Delete removed is uncertain, so tracking drops instead
                    // of guessing.
                    _engine.reset()
                    editCaretBack = 0
                }
            } else {
                // Enter (36, keypad 76) is a newline; other word-terminating
                // keys (Help) have no char — the engine records the boundary
                // as `"\0"`.
                let isNewline = keyCode == 36 || keyCode == 76
                let separator: Character = isNewline ? "\n" : "\0"
                // A rewrite plan consumes the Return and re-posts it as a
                // synthetic keyDown (same keycode and modifiers, so Shift+
                // Enter stays Shift+Enter) behind the plan. Letting the real
                // Return through first submitted the message in chat apps
                // before the rewrite arrived, which then hit the empty
                // composer. An empty plan leaves the original key on its way;
                // Help inserts nothing, so it always passes through.
                if isNewline {
                    consumed = commitAndInject(boundary: separator) {
                        self.outputSink.postKey(keyCode: keyCode, flags: event.flags)
                    }
                } else {
                    commitAndInject(boundary: separator)
                }
                // The anchor moves to the just-committed word's end. When the
                // engine was composing, the caret sits 1 right of it (the
                // break char); when idle, the caret keeps its offset and
                // moves 1 further right past the inserted break char. A key
                // with no char (Help, `"\0"`) inserts nothing on screen, so
                // noting a separator would add a phantom gap char the ring
                // could never account for — the caret just stays on the word
                // end.
                if separator != "\0" {
                    afterWordBreak(wasComposing: wasComposing, separator: separator)
                } else {
                    editCaretBack = 0
                }
            }

            // Enter/Return starts a new sentence
            updateSentenceStartStateForBreakKey(keyCode)
            if consumed {
                perfEnd("break-consumed", keyCode: keyCode, app: app)
                return nil
            }
            // Empty plan: the Return/Tab normally lands natively, but it must
            // not overtake a replace still in flight (a chat app submitted the
            // message before the rewrite arrived).
            if repostWhileSyntheticPending(type: type, keyCode: keyCode, flags: event.flags, event: event) {
                perfEnd("break-repost", keyCode: keyCode, app: app)
                return nil
            }
        }
        perfEnd("break", keyCode: keyCode, app: app)
        return Unmanaged.passRetained(event)
    }

    /// Commit the composing word and inject the resulting diff (the same
    /// output path as a normal keystroke). Used by break keys, punctuation
    /// and the Left/Right arrow commit-before-step-back flow.
    /// `boundary` is the separator key that ended the word (Space → ' ',
    /// punctuation → the char, Enter → '\n'); nil commits without a boundary
    /// char, which is what a caret move (arrow) or a non-ASCII key needs.
    /// `repostSeparator` re-posts that boundary synthetically, for the callers
    /// that CONSUME the key. Returns true when the plan rewrote the screen and
    /// the separator was re-posted — the caller must consume the original key.
    /// False (empty plan) means the caller passes the key through unchanged.
    @discardableResult
    private func commitAndInject(boundary: Character? = nil, repostSeparator: (() -> Void)? = nil) -> Bool {
        let (bs, out) = boundary.map { _engine.commitWith(boundary: $0) } ?? _engine.commit()
        let rewrote = bs > 0 || !out.isEmpty
        if bs > 0 {
            if isCompoundApp {
                outputSink.applyCompoundBackspaces(bs: bs, out: out)
            } else {
                outputSink.applyBackspaces(bs)
            }
        }
        outputSink.postText(out)
        // A non-empty plan rewrites text that the boundary key has not reached
        // yet, so the caller consumed that key and the separator is re-posted
        // here, behind the plan (every synthetic post shares one FIFO tap
        // entry). Letting the original key through instead put it on screen
        // BEFORE the plan: the rewrite landed one character to the right
        // ("this is a test " → "thíis is a test") and an Enter submitted the
        // message before the rewrite arrived. `"\0"` (the Help key) inserts
        // nothing, so its caller never consumes and never reposts.
        guard rewrote, let repostSeparator else { return false }
        repostSeparator()
        return true
    }

    // MARK: - Regular character handler

    /// True for a glyph that types text. Function keys and other
    /// non-printing keys translate to private-use unicode (0xF700-0xF8FF) and
    /// are not text; neither is a failed translation (`nil`).
    func isTextGlyph(_ glyph: Character?) -> Bool {
        guard let scalar = glyph?.unicodeScalars.first else { return false }
        return !(0xF700...0xF8FF).contains(scalar.value)
    }

    private func handleCharacterKey(type: CGEventType, keyCode: Int64, app: String, event: CGEvent) -> Unmanaged<CGEvent>? {
        // Single translation per event — the character decides every branch
        // below (function key / non-ASCII / text), so resolve it once.
        let glyph = characterFromCGEvent(event)

        // Function keys and other non-printing keys translate to private-use
        // unicode (0xF700–0xF8FF). They are not text: feeding them to the
        // engine consumes the event and swallows app/system shortcuts
        // (F5 refresh, media keys) — pass them through untouched.
        if let glyph, !isTextGlyph(glyph) {
            perfEnd("char-fnkey", keyCode: keyCode, app: app)
            return Unmanaged.passRetained(event)
        }

        // The engine only understands ASCII keystrokes. A non-ASCII character
        // (an accented letter on a Latin layout, a Cyrillic/Greek/Arabic key,
        // a combining sequence) is a word boundary it cannot render: feeding
        // it produces no output, and consuming the event would post nothing —
        // silently swallowing the keystroke while the trace log still showed
        // it arriving ("events are logged but nothing types"). Pass it through
        // so the app inserts it natively. Decided BEFORE the keyUp suppression
        // below, so a passed-through keyDown keeps its keyUp too. Mirrors the
        // AX path's "engine didn't process it" guard.
        if let glyph, glyph.asciiValue == nil {
            if type == .keyUp {
                perfEnd("char-nonascii-keyup", keyCode: keyCode, app: app)
                return Unmanaged.passRetained(event)
            }
            // The composing word stays on screen; drop the engine state and
            // the committed-word history (the caret geometry changes once the
            // app inserts the character).
            if _engine.isComposing {
                commitAndInject()
            }
            _engine.reset()
            editCaretBack = 0
            invalidateWebContentCache()
            updateSentenceStartState(after: glyph)
            // The app inserts the glyph natively - queue it behind any
            // in-flight replace so it cannot land in the middle of one.
            if repostWhileSyntheticPending(type: type, keyCode: keyCode, flags: event.flags, event: event) {
                perfEnd("char-nonascii-repost", keyCode: keyCode, app: app)
                return nil
            }
            perfEnd("char-nonascii", keyCode: keyCode, app: app)
            return Unmanaged.passRetained(event)
        }

        if type == .keyUp {
            if passedThroughKeys.remove(keyCode) != nil {
                // The keyDown went to the app untouched — its keyUp must
                // follow or the app sees a key it never released.
                perfEnd("char-keyup-pass", keyCode: keyCode, app: app)
                return Unmanaged.passRetained(event)
            }
            perfEnd("char-keyup", keyCode: keyCode, app: app)
            return nil  // Suppress original keyUp; we already sent synthetic
        }

        guard let firstChar = glyph else {
            passedThroughKeys.insert(keyCode)
            perfEnd("char-pass", keyCode: keyCode, app: app)
            return Unmanaged.passRetained(event)
        }

        // Punctuation and other non-alphanumeric ASCII keys terminate the
        // word exactly like Space — the engine never sees them. Feeding them
        // made the engine treat the char as a boundary on its own terms and
        // drop the committed-word history, so editing after ". " or a double
        // space was impossible. Commit what is composing, move the anchor the
        // same way a Space does, and let the app insert the character natively
        // (or re-post it behind a rewrite plan). Auto-capitalize stays out of
        // it (punctuation is never capitalized); the sentence state machine
        // still sees the char, so "." starts a new sentence.
        // Mirrors `is_word_boundary` in uvie-rs (whitespace or ASCII
        // non-alphanumeric; digits stay feedable — VNI uses 0-9 as keys).
        if firstChar.isWhitespace
            || (firstChar.isASCII && !firstChar.isLetter && !firstChar.isNumber) {
            let wasComposing = _engine.isComposing
            // A rewrite plan consumes the punctuation and re-posts it as text
            // behind the plan; an empty plan leaves the original key on its
            // way and its keyUp follows via `passedThroughKeys`.
            let consumed = commitAndInject(boundary: firstChar) {
                self.outputSink.postText(String(firstChar))
            }
            afterWordBreak(wasComposing: wasComposing, separator: firstChar)
            updateSentenceStartState(after: firstChar)
            if consumed {
                perfEnd("char-punct", keyCode: keyCode, app: app)
                return nil
            }
            // Empty plan: the punctuation normally lands natively, but a
            // replace from the last letter may still be in flight.
            if repostWhileSyntheticPending(type: type, keyCode: keyCode, flags: event.flags, event: event) {
                passedThroughKeys.insert(keyCode)
                perfEnd("char-punct-repost", keyCode: keyCode, app: app)
                return nil
            }
            passedThroughKeys.insert(keyCode)
            perfEnd("char-punct", keyCode: keyCode, app: app)
            return Unmanaged.passRetained(event)
        }

        // Apply auto-capitalize if at sentence start
        let transformedChar = applyAutoCapitalize(to: firstChar)

        // Post-commit editing (LabanKey-style): the caret sits at or inside
        // a committed word (editCaretBack >= 0) and the user types a key —
        // re-enter that word with the key applied and re-render it in place.
        // The engine walks its committed-word history and fires when
        // caretBack exactly matches a word-end boundary (0 = newest word,
        // + rendered_len + gap per older word) or lands strictly inside a
        // word (mid-word edit); unmatched carets (word start, unseen jumps)
        // decline and the key feeds normally.
        // Mid-word edits return forwardDeletes > 0: the old word's tail
        // (chars right of the caret) is removed first, then the chars left
        // of the caret are backspaced and the whole re-rendered word is
        // posted — the caret ends at the edited word's end.
        // Typing at caretBack < 0 (right of the newest word, the normal
        // position after a commit space) types a fresh word without
        // disturbing the history.
        if editCommittedEnabled, !isAXApp, editCaretBack >= 0, !_engine.isComposing,
           let (bs, fwdDel, out) = _engine.editAt(caretBack: editCaretBack, char: transformedChar) {
            if Logger.shared.keystrokeTraceEnabled {
                Logger.shared.keystroke("edit-at \(editCaretBack) char='\(transformedChar)' bs=\(bs) fwd=\(fwdDel) out='\(out)' app=\(app)")
            }
            updateSentenceStartState(after: firstChar)
            if fwdDel > 0 {
                if isCompoundApp {
                    outputSink.applyCompoundForwardDeletes(fwdDel)
                } else {
                    outputSink.applyForwardDeletes(fwdDel)
                }
            }
            if bs > 0 {
                if isCompoundApp {
                    outputSink.applyCompoundBackspaces(bs: bs, out: out)
                } else {
                    outputSink.applyBackspaces(bs)
                }
            }
            outputSink.postText(out)
            // The caret now sits at the edited word's end — the engine says
            // exactly how far that is from the new newest word's end (a
            // mid-word edit of an older word leaves it short of the anchor).
            editCaretBack = _engine.lastCaretBack
            perfEnd("char-edit", keyCode: keyCode, app: app)
            return nil
        }
        if !_engine.isComposing, !isAXApp, editCaretBack > 0 {
            // Off-boundary typing inside earlier text invalidates the
            // committed-word history.
            _engine.reset()
            editCaretBack = 0
        }
        if !_engine.isComposing, editCaretBack < 0, editCaretBack != -_engine.trailingGap {
            // Right of the anchor the caret is only tracked through the
            // trailing separators; anywhere else is an unseen caret jump.
            _engine.reset()
            editCaretBack = 0
        }

        let (bs, out) = _engine.feed(char: transformedChar)
        // Typing right of the anchor (editCaretBack < 0) starts a fresh word
        // after it. Track the RENDERED delta, not the keystroke: transforms
        // replace existing chars (bs>0) and consumed modifier keys produce no
        // output, so `-= 1` per key drifted the offset by the transform count
        // and broke boundary matching for post-commit editing.
        if editCaretBack < 0 {
            editCaretBack -= out.unicodeScalars.count - bs
        }
        // Gate the whole trace call — when trace is off (the common case) the
        // string interpolation and the isCompoundApp/isChromium Set lookups
        // must not run. `keystrokeTraceEnabled` is a cached flag (Logger).
        if Logger.shared.keystrokeTraceEnabled {
            Logger.shared.keystroke("feed char='\(transformedChar)' keyCode=\(keyCode) bs=\(bs) out='\(out)' app=\(app) compound=\(isCompoundApp) chromium=\(isChromium)")
        }

        // Update sentence start state based on what was typed
        updateSentenceStartState(after: firstChar)

        // Defense in depth: an empty diff with no composing state means there
        // is nothing to inject — consuming the key here would silently swallow
        // it (the exact failure the non-ASCII guard above prevents). Let the
        // app handle the key natively instead. Mirrors `AXTextInjector.feed`.
        if bs == 0 && out.isEmpty && !_engine.isComposing {
            // The app types the char itself - queue it behind any in-flight
            // replace instead of letting it overtake one.
            if repostWhileSyntheticPending(type: type, keyCode: keyCode, flags: event.flags, event: event) {
                passedThroughKeys.insert(keyCode)
                perfEnd("char-unhandled-repost", keyCode: keyCode, app: app)
                return nil
            }
            passedThroughKeys.insert(keyCode)
            perfEnd("char-unhandled", keyCode: keyCode, app: app)
            return Unmanaged.passRetained(event)
        }

        // CGEvent path: selection-based for compound apps (no flicker),
        // plain backspace for regular apps.
        if bs > 0 {
            if isCompoundApp {
                outputSink.applyCompoundBackspaces(bs: bs, out: out)
            } else {
                outputSink.applyBackspaces(bs)
            }
        }
        outputSink.postText(out)
        perfEnd("char", keyCode: keyCode, app: app)
        return nil
    }

    // MARK: - Macro expansion helper

    /// Shared macro expansion logic for Space and Break keys.
    /// Backspaces the abbreviation, inserts the expansion, and resets the engine.
    private func applyMacroExpansion(expansion: String, currentText: String) {
        // Backspace the abbreviation
        let abbreviationLength = currentText.count

        // Use the engine's commit to properly backspace first
        let (bs, _) = _engine.commit()

        if bs > 0 {
            if isCompoundApp {
                outputSink.applyCompoundBackspaces(bs: bs, out: "")
            } else {
                outputSink.applyBackspaces(bs)
            }
        }

        // Additional backspace if engine didn't catch all — route through
        // the compound-aware path so compound apps get their selection/
        // sentinel strategy instead of raw backspaces.
        if abbreviationLength > bs {
            let remaining = abbreviationLength - bs
            if isCompoundApp {
                outputSink.applyCompoundBackspaces(bs: remaining, out: "")
            } else {
                outputSink.applyBackspaces(remaining)
            }
        }

        // Insert the expansion
        outputSink.postText(expansion)
        _engine.reset()
        editCaretBack = 0
    }

    // MARK: - English mode handler

    /// In English mode, re-post character keys as synthetic events to suppress
    /// the OS autocomplete/autocorrect popup. Real hardware keyDown events
    /// trigger the popup; synthetic events from a privateState CGEventSource
    /// do not.
    ///
    /// Non-character keys (backspace, space, arrows, function keys) pass
    /// through naturally — they don't trigger the autocomplete popup, and
    /// re-posting them could break special key handling.
    private func handleEnglishMode(type: CGEventType, keyCode: Int64, event: CGEvent) -> Unmanaged<CGEvent>? {
        // Non-character keys pass through naturally. Break keys still feed the
        // sentence-start state machine (Enter starts a new sentence) so
        // auto-capitalize is correct when the user switches back to
        // Vietnamese mid-sentence.
        if keyCode == 51 || keyCode == 49 || isBreakKey(keyCode) {
            if type == .keyDown { updateSentenceStartStateForBreakKey(keyCode) }
            // English mode re-posts every character synthetically, so a
            // space/backspace/Return pressed right after one is in the same
            // race: queue it behind the in-flight posts.
            if repostWhileSyntheticPending(type: type, keyCode: keyCode, flags: event.flags, event: event) {
                return nil
            }
            return Unmanaged.passRetained(event)
        }

        // Function keys translate to private-use unicode (0xF700–0xF8FF) —
        // not text. Re-posting them as string events would strip the keycode
        // and break app shortcuts, so pass the full key cycle through.
        if let glyph = characterFromCGEvent(event), !isTextGlyph(glyph) {
            return Unmanaged.passRetained(event)
        }

        // Character keys: consume the real event and re-post as synthetic.
        if type == .keyUp {
            if passedThroughKeys.remove(keyCode) != nil {
                // Passed-through keyDown — let the keyUp follow.
                return Unmanaged.passRetained(event)
            }
            // Suppress the original keyUp — the synthetic keyDown already
            // produced the visible character.
            return nil
        }

        guard let firstChar = characterFromCGEvent(event) else {
            passedThroughKeys.insert(keyCode)
            return Unmanaged.passRetained(event)
        }

        // Auto-capitalize applies in English mode too: the setting is about
        // the sentence, not the input method. Running the state machine here
        // also stops a stale "sentence start" from capitalizing the first
        // letter typed after switching back to Vietnamese ("hello" in
        // English then "a" in Vietnamese used to produce "A").
        let transformedChar = applyAutoCapitalize(to: firstChar)
        updateSentenceStartState(after: firstChar)

        // Re-post the character as a synthetic event.
        outputSink.postText(String(transformedChar))
        return nil
    }
}
