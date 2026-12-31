import Cocoa
import XCTest
@testable import UVieMac

/// Drives `EventTap.handle()` with simulated CGEvents and asserts the
/// dispatch decisions (consume vs pass-through) plus the injection plan
/// recorded by the sink — without posting anything to the host session.
final class DispatcherTests: XCTestCase {
    private var tap: EventTap!
    private var sink: RecordingSink!
    private var detector: StubAppDetector!
    private var axInjector: StubAXInjector!
    /// `InputMethodManager` writes the language flag to UserDefaults; tests
    /// that toggle it must not leave the developer's setting flipped.
    private var savedEngineEnabled: Any?
    /// Same for `CheckSpelling` — the word-boundary-restore test disables it.
    private var savedCheckSpelling: Any?

    override func setUp() {
        super.setUp()
        savedEngineEnabled = UserDefaults.standard.object(forKey: DefaultsKey.engineEnabled)
        savedCheckSpelling = UserDefaults.standard.object(forKey: DefaultsKey.checkSpelling)
        tap = makeEventTap()
        sink = RecordingSink()
        detector = StubAppDetector(bundleID: "com.test.editor")
        axInjector = StubAXInjector()
        tap.outputSink = sink
        tap.appDetector = detector
        tap.axInjector = axInjector
    }

    override func tearDown() {
        if let savedEngineEnabled {
            UserDefaults.standard.set(savedEngineEnabled, forKey: DefaultsKey.engineEnabled)
        } else {
            UserDefaults.standard.removeObject(forKey: DefaultsKey.engineEnabled)
        }
        if let savedCheckSpelling {
            UserDefaults.standard.set(savedCheckSpelling, forKey: DefaultsKey.checkSpelling)
        } else {
            UserDefaults.standard.removeObject(forKey: DefaultsKey.checkSpelling)
        }
        tap = nil
        sink = nil
        detector = nil
        axInjector = nil
        super.tearDown()
    }

    // MARK: - Character keys

    func test_passthroughDoesNotKeepQuartzEventsAlive() {
        // Quartz owns the incoming event and releases it once, even if
        // the callback returns the same event. Do not balance it in send().
        tap.inputSourceActive = true
        weak var lastEvent: CGEvent?
        for _ in 0..<100 {
            autoreleasepool {
                let event = keyDownEvent(9, unicode: "v")
                lastEvent = event
                _ = send(tap, .keyDown, event)
            }
        }
        XCTAssertNil(lastEvent)
    }

    func test_characterKey_isConsumedAndPosted() {
        let result = send(tap, .keyDown, keyDownEvent(9, unicode: "v"))
        assertConsumed(result)
        XCTAssertEqual(sink.calls, [.text("v")])
    }

    func test_transformKey_backspacesAndReposts() {
        // "vie" then a second 'e' → ê: one backspace + "ê".
        for ch in "vie" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: String(ch))))
        }
        sink.reset()

        let result = send(tap, .keyDown, keyDownEvent(14, unicode: "e"))
        assertConsumed(result)
        XCTAssertEqual(sink.calls, [.backspaces(1), .text("ê")])
    }

    func test_characterKeyUp_isSuppressed() {
        assertConsumed(send(tap, .keyUp, keyUpEvent(9, unicode: "v")))
        XCTAssertTrue(sink.calls.isEmpty)
    }

    func test_shiftCharacter_keepsUppercase() {
        let result = send(tap, .keyDown, keyDownEvent(0, flags: .maskShift, unicode: "A"))
        assertConsumed(result)
        XCTAssertEqual(sink.calls, [.text("A")])
    }

    /// CapsLock inverts Shift (Shift yields a lowercase char). The synthetic
    /// event fixup that restores a capital for an unshifted unicode payload
    /// must not fire then — the delivered "a" is what the user asked for.
    func test_capsLockShift_typesLowercase() {
        let event = keyDownEvent(0, flags: [.maskShift, .maskAlphaShift], unicode: "a")
        assertConsumed(send(tap, .keyDown, event))
        XCTAssertEqual(sink.calls, [.text("a")])
        XCTAssertEqual(tap._engine.currentOutput(), "a")
    }

    // MARK: - Non-ASCII keys (regression: keys must never be swallowed)

    /// The engine only understands ASCII. A non-ASCII character (Cyrillic,
    /// Greek, an accented letter from a Latin layout) produced no engine
    /// output, but the old code consumed the event and posted nothing — the
    /// app looked dead ("events are logged but nothing types"). It must pass
    /// through so the app inserts the character natively.
    func test_nonAsciiKey_passesThroughInsteadOfBeingSwallowed() {
        let result = send(tap, .keyDown, keyDownEvent(0, unicode: "ф"))
        assertPassed(result)
        XCTAssertTrue(sink.calls.isEmpty, "nothing must be injected for an unhandled key")
        // The passed-through keyDown must keep its keyUp — suppressing it
        // would leave the app with an unbalanced key cycle.
        assertPassed(send(tap, .keyUp, keyUpEvent(0, unicode: "ф")))
        XCTAssertTrue(sink.calls.isEmpty)
    }

    func test_nonAsciiKey_whileComposing_commitsWordAndPassesThrough() {
        for ch in "cha" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: String(ch))))
        }
        XCTAssertTrue(tap._engine.isComposing)
        sink.reset()

        assertPassed(send(tap, .keyDown, keyDownEvent(0, unicode: "é")))
        // The composing word stays on screen; the accented key is the app's job.
        XCTAssertFalse(tap._engine.isComposing)
        XCTAssertEqual(tap.editCaretBack, 0)
        XCTAssertTrue(sink.calls.allSatisfy { $0 == .text("") },
                      "no backspaces / no replacement text for the unhandled key")
    }

    func test_nonAsciiKey_uppercaseAccented_isAlsoPassedThrough() {
        assertPassed(send(tap, .keyDown, keyDownEvent(0, flags: .maskShift, unicode: "Ä")))
        XCTAssertTrue(sink.calls.isEmpty)
    }

    /// Synthetic events (System Events / AppleScript, dictation, VM and
    /// remote-desktop clients) can carry the unshifted unicode with the Shift
    /// flag set — the layout translation ran before the modifier applied.
    /// Reading the raw unicode alone dropped the capital ("Ddawsk" rendered
    /// "đắk" instead of "Đắk"); `NSEvent.characters` honors the flag, so the
    /// tap resolves it too.
    func test_shiftFlagWithLowercaseUnicode_typesCapital() {
        assertConsumed(send(tap, .keyDown, keyDownEvent(2, flags: .maskShift, unicode: "d")))
        XCTAssertEqual(tap._engine.currentOutput(), "D")

        assertConsumed(send(tap, .keyDown, keyDownEvent(2, unicode: "d")))
        for ch in "awsk" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        XCTAssertEqual(tap._engine.currentOutput(), "Đắk")
    }

    // MARK: - Bypass apps (apps that ignore synthetic events)

    /// Apps in the bypass list never see a consumed key: the real event is
    /// passed through untouched, because consuming it and posting a synthetic
    /// replacement is exactly what fails in VMs / emulators / remote-desktop
    /// clients (see the iOS Simulator note in AppDefaults).
    func test_bypassApp_passesEverythingThrough() {
        tap.cachedBypassApps = ["com.test.vm"]
        detector.bundleID = "com.test.vm"

        assertPassed(send(tap, .keyDown, keyDownEvent(0, unicode: "a")))
        assertPassed(send(tap, .keyDown, keyDownEvent(49)))
        assertPassed(send(tap, .keyDown, keyDownEvent(51)))
        XCTAssertTrue(sink.calls.isEmpty)
    }

    func test_nonBypassApp_isStillProcessed() {
        tap.cachedBypassApps = ["com.test.vm"]
        detector.bundleID = "com.test.editor"

        assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: "a")))
        XCTAssertEqual(sink.calls, [.text("a")])
    }

    // MARK: - Backspace

    func test_backspaceWhileComposing_isConsumedAndApplied() {
        for ch in "vie" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: String(ch))))
        }
        sink.reset()

        assertConsumed(send(tap, .keyDown, keyDownEvent(51)))
        XCTAssertEqual(sink.calls, [.backspaces(1), .text("")])
    }

    func test_backspaceWhenNotComposing_passesThrough() {
        assertPassed(send(tap, .keyDown, keyDownEvent(51)))
        XCTAssertTrue(sink.calls.isEmpty)
    }

    /// A composing word can end in a raw key that renders nothing ("aow" →
    /// screen "ao", "ddf" → "đ"). The engine pops that key and reports an
    /// empty diff, so consuming the Backspace deleted nothing, and the key
    /// looked dead. The tap must keep popping invisible raw keys and inject the
    /// first diff that touches the screen.
    func test_backspaceAfterInvisibleRawKey_deletesVisibleChar() {
        for ch in "aow" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: String(ch))))
        }
        XCTAssertEqual(tap._engine.currentOutput(), "ao")
        sink.reset()

        assertConsumed(send(tap, .keyDown, keyDownEvent(51)))
        XCTAssertEqual(sink.calls, [.backspaces(1), .text("")],
                       "one Backspace must delete one visible character")
        XCTAssertEqual(tap._engine.currentOutput(), "a")
    }

    func test_backspaceAfterInvisibleRawKey_uppercaseWord() {
        // "ddf" renders "đ" because the trailing 'f' produced no glyph.
        for ch in "ddf" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: String(ch))))
        }
        XCTAssertEqual(tap._engine.currentOutput(), "đ")
        sink.reset()

        assertConsumed(send(tap, .keyDown, keyDownEvent(51)))
        XCTAssertEqual(sink.calls, [.backspaces(1), .text("d")])
    }

    func test_optionBackspace_resetsAndPassesThrough() {
        for ch in "vie" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: String(ch))))
        }
        XCTAssertTrue(tap._engine.isComposing)
        sink.reset()

        assertPassed(send(tap, .keyDown, keyDownEvent(51, flags: .maskAlternate)))
        XCTAssertFalse(tap._engine.isComposing)
        XCTAssertTrue(sink.calls.isEmpty)
    }

    // MARK: - Space / break keys

    func test_space_commitsAndPassesThrough() {
        for ch in "vieejt" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: String(ch))))
        }
        XCTAssertTrue(tap._engine.isComposing)

        assertPassed(send(tap, .keyDown, keyDownEvent(49)))
        XCTAssertFalse(tap._engine.isComposing)
    }

    /// Punctuation terminates the word exactly like Space: the engine never
    /// sees it (the app inserts it natively) and the committed-word history
    /// survives — feeding it used to wipe the ring, so editing after ". " was
    /// impossible.
    func test_punctuation_commitsPassesThroughAndKeepsHistory() {
        for ch in "vieetj" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        XCTAssertEqual(tap._engine.currentOutput(), "việt")
        sink.reset()

        assertPassed(send(tap, .keyDown, keyDownEvent(47, unicode: ".")))
        XCTAssertFalse(tap._engine.isComposing, "punctuation commits the word")
        XCTAssertEqual(tap.editCaretBack, -1, "the caret sits right of the period")
        XCTAssertTrue(sink.calls.allSatisfy { $0 == .text("") },
                      "the character is the app's job — no replacement text")

        // The passed-through keyDown keeps its keyUp.
        assertPassed(send(tap, .keyUp, keyUpEvent(47, unicode: ".")))

        // The word is still editable: one left reaches its end.
        assertPassed(send(tap, .keyDown, keyDownEvent(123)))
        XCTAssertEqual(tap.editCaretBack, 0)

        sink.reset()
        assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: "s"), unicode: "s")))
        XCTAssertEqual(sink.calls, [.backspaces(2), .text("ết")])
    }

    func test_space_macroExpansion_consumesAndInjects() {
        MacroManager.shared.macros = [MacroManager.Macro(abbreviation: "việt", expansion: "X")]
        MacroManager.shared.enabledCache = true
        defer {
            MacroManager.shared.macros = []
            MacroManager.shared.enabledCache = false
        }

        for ch in "vieejt" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: String(ch))))
        }
        sink.reset()

        assertConsumed(send(tap, .keyDown, keyDownEvent(49)))
        XCTAssertEqual(sink.calls.last, .text("X"))
    }

    func test_enter_passesThroughAndCommits() {
        for ch in "vie" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: String(ch))))
        }

        assertPassed(send(tap, .keyDown, keyDownEvent(36)))
        XCTAssertFalse(tap._engine.isComposing)
        XCTAssertTrue(tap.isAtSentenceStart)
    }

    func test_escape_resetsWithoutCommit() {
        for ch in "vie" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: String(ch))))
        }

        assertPassed(send(tap, .keyDown, keyDownEvent(53)))
        XCTAssertFalse(tap._engine.isComposing)
    }

    func test_arrowKey_resetsAndPassesThrough() {
        for ch in "vie" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: String(ch))))
        }

        assertPassed(send(tap, .keyDown, keyDownEvent(123)))
        XCTAssertFalse(tap._engine.isComposing)
    }

    // MARK: - Word-boundary English restore

    /// Applies a recorded injection plan to `screen` with the caret at the
    /// end, the same math a real text field performs: backspaces erase,
    /// text inserts.
    private func applying(_ calls: [RecordingSink.Call], to screen: String) -> String {
        var screen = screen
        for call in calls {
            switch call.method {
            case "backspaces":
                screen = String(screen.dropLast(Int(call.arg) ?? 0))
            case "text":
                screen += call.arg
            case "compoundBackspaces":
                let parts = call.arg.split(separator: "|", maxSplits: 1)
                screen = String(screen.dropLast(Int(parts[0]) ?? 0))
                if parts.count > 1 { screen += parts[1] }
            default:
                break
            }
        }
        return screen
    }

    /// "law" transforms to "lă" while typing; the Space commit detects the
    /// raw word is English and rewrites it in place before the space lands.
    func test_space_restoresInvalidWord_law() {
        tap._engine.setEnglishOverride(true)
        for ch in "law" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        let screen = tap._engine.currentOutput()
        XCTAssertEqual(screen, "lă")
        sink.reset()

        assertConsumed(send(tap, .keyDown, keyDownEvent(49)))
        // A non-empty plan consumes the space and re-posts it as text after
        // the plan, so the plan erases only the rendered word and the
        // separator lands last ("lă" → erase 1 → "l" → "aw" → " ").
        XCTAssertEqual(sink.calls, [.backspaces(1), .text("aw"), .text(" ")])
        XCTAssertEqual(applying(sink.calls, to: screen), "law ")
    }

    /// Whether "after" stayed literal while typing or was transformed and
    /// restored at commit, the screen must read "after" once the space lands.
    func test_space_restoresGluedSyllables_after() {
        tap._engine.setEnglishOverride(true)
        for ch in "after" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        let screen = tap._engine.currentOutput()
        sink.reset()

        assertPassed(send(tap, .keyDown, keyDownEvent(49)))
        XCTAssertEqual(applying(sink.calls, to: screen + " "), "after ")
    }

    /// A genuine Vietnamese word keeps its render: the commit posts no
    /// backspaces and no replacement text.
    func test_space_keepsVietnamese() {
        tap._engine.setEnglishOverride(true)
        for ch in "vieetj" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        sink.reset()

        assertPassed(send(tap, .keyDown, keyDownEvent(49)))
        XCTAssertTrue(sink.calls.allSatisfy { $0 == .text("") },
                      "a kept Vietnamese word must not emit a restore plan")
    }

    /// Settings → "Check spelling" off disables the word-boundary restore:
    /// "law" commits as the transformed "lă" with no rewrite.
    func test_space_restore_disabledWhenCheckSpellingOff() {
        UserDefaults.standard.set(false, forKey: DefaultsKey.checkSpelling)  // restored in tearDown
        tap.applyEngineSettings()
        // applyEngineSettings() re-reads every cached flag and app list from
        // the real defaults — re-pin the fixture values makeEventTap() set.
        tap._engine.setInputMethod(.telex)
        tap.autoCapitalizeEnabled = false
        tap.autoDisableOnNonLatinLayout = false
        tap.fnHotkeyEnabled = false
        tap.customHotkeyEnabled = false
        tap.cachedExcludedApps = []
        tap.cachedCompoundApps = []
        tap.cachedChromiumApps = []
        tap.cachedBypassApps = defaultBypassApps

        for ch in "law" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        let screen = tap._engine.currentOutput()
        sink.reset()

        assertPassed(send(tap, .keyDown, keyDownEvent(49)))
        XCTAssertTrue(sink.calls.allSatisfy { $0 == .text("") },
                      "checkSpelling off must not emit a restore plan")
        XCTAssertEqual(applying(sink.calls, to: screen + " "), screen + " ")
    }

    /// English context: after committed English words, a Vietnamese-looking
    /// render ("hơ") is still restored to its English raw ("how") at Space.
    func test_space_englishContext_howAreYou() {
        tap._engine.setEnglishOverride(true)
        for word in ["you", "know", "how"] {
            for ch in word {
                assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
            }
            if word == "how" {
                break  // the third Space is the action under test
            }
            assertPassed(send(tap, .keyDown, keyDownEvent(49)))
        }
        let screen = tap._engine.currentOutput()
        XCTAssertEqual(screen, "hơ")
        sink.reset()

        assertConsumed(send(tap, .keyDown, keyDownEvent(49)))
        XCTAssertEqual(sink.calls, [.backspaces(1), .text("ow"), .text(" ")])
        XCTAssertEqual(applying(sink.calls, to: screen), "how ")
    }

    /// A commit diff that rewrites earlier words ("retro" English restore)
    /// must land on the screen before the separator: a non-empty plan
    /// CONSUMES the boundary key and re-posts the separator after the plan.
    /// Live symptom with the key passed through: typing "this is a test "
    /// left "thíis is a test" on screen — the replacement text landed after
    /// the app's space, one character to the right of the rewrite.
    func test_space_retroRestore_consumesSeparator() {
        tap._engine.setEnglishOverride(true)
        var screen = ""
        for ch in "this is a test " {
            sink.reset()
            if ch == " " {
                let result = send(tap, .keyDown, keyDownEvent(49))
                if result != nil {
                    // Empty plan: the app inserts the space itself.
                    screen = applying(sink.calls, to: screen + " ")
                } else {
                    // Rewrite plan: it ends with the re-posted separator.
                    screen = applying(sink.calls, to: screen)
                }
            } else {
                assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
                screen = applying(sink.calls, to: screen)
            }
        }
        XCTAssertEqual(screen, "this is a test ")
    }

    /// Punctuation terminates the word like Space and takes the same
    /// consume-and-repost path when the commit rewrites the screen.
    func test_punctuation_rewriteConsumesAndRepostsSeparator() {
        tap._engine.setEnglishOverride(true)
        for ch in "law" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        let screen = tap._engine.currentOutput()
        XCTAssertEqual(screen, "lă")
        sink.reset()

        assertConsumed(send(tap, .keyDown, keyDownEvent(47, unicode: ".")))
        XCTAssertEqual(sink.calls, [.backspaces(1), .text("aw"), .text(".")])
        XCTAssertEqual(applying(sink.calls, to: screen), "law.")
        // The consumed keyDown's keyUp is suppressed (the app never saw the
        // press), leaving no half-held key.
        assertConsumed(send(tap, .keyUp, keyUpEvent(47, unicode: ".")))
    }

    /// A rewrite plan on Return must consume the real key and re-post it as a
    /// synthetic key AFTER the plan. Passing the real Return through first
    /// submitted the message in chat apps before the rewrite arrived, so the
    /// synthetic backspaces/text hit the empty composer.
    func test_enter_rewriteConsumesAndRepostsKeyAfterPlan() {
        tap._engine.setEnglishOverride(true)
        for ch in "law" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        XCTAssertEqual(tap._engine.currentOutput(), "lă")
        sink.reset()

        assertConsumed(send(tap, .keyDown, keyDownEvent(36)))
        XCTAssertEqual(sink.calls, [.backspaces(1), .text("aw"), .key(36)])
        // The real keyUp still passes, so the key cycle balances.
        assertPassed(send(tap, .keyUp, keyUpEvent(36)))
    }

    /// Shift+Enter keeps its modifier on the re-posted key.
    func test_shiftEnter_rewriteRepostsWithShift() {
        tap._engine.setEnglishOverride(true)
        for ch in "law" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        sink.reset()

        assertConsumed(send(tap, .keyDown, keyDownEvent(36, flags: .maskShift)))
        XCTAssertEqual(sink.calls, [.backspaces(1), .text("aw"), .key(36, .maskShift)])
    }

    /// An empty commit plan is the fast path: the original key passes through
    /// untouched, with no synthetic re-post of the separator.
    func test_space_emptyPlan_passesThroughWithoutRepost() {
        for ch in "vieetj" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        XCTAssertEqual(tap._engine.currentOutput(), "việt")
        sink.reset()

        assertPassed(send(tap, .keyDown, keyDownEvent(49)))
        XCTAssertEqual(sink.calls, [.text("")],
                       "an empty plan must not re-post the space")
    }

    // MARK: - In-flight synthetic delivery (fast typing)

    /// Switches the tap to a sink that models in-flight delivery: synthetic
    /// posts stay queued until `deliverAll` delivers them, while a key passed
    /// through natively reaches the app at once - the fast-typing race.
    private func useInFlightSink() {
        tap._engine.setEnglishOverride(false)
        sink = RecordingSink()
        sink.modelsInFlight = true
        sink.tap = tap
        tap.outputSink = sink
    }

    /// Types `chars` with the real keycode of each key (Space included).
    private func typeFast(_ chars: String) {
        for ch in chars {
            let code: Int64 = ch == " " ? 49 : keyCode(for: ch)
            assertConsumed(send(tap, .keyDown, keyDownEvent(code, unicode: String(ch))))
        }
    }

    /// The reported bug: typing "tieengs" fast and pressing Space before the
    /// last replace landed put the space INSIDE the word ("tiến g"). A native
    /// key must never overtake synthetic events that are still in flight.
    func test_fastTyping_spaceDoesNotOvertakeInFlightReplace() {
        useInFlightSink()
        var field = TextFieldModel()

        typeFast("tieengs")
        XCTAssertFalse(sink.inFlight.isEmpty,
                       "every keystroke's replace is still in flight")

        assertConsumed(send(tap, .keyDown, keyDownEvent(49)),
                       "the space must queue behind the in-flight replace")
        // The consumed keyDown's keyUp still passes, so the cycle balances.
        assertPassed(send(tap, .keyUp, keyUpEvent(49)))

        sink.deliverAll { field.apply($0) }
        XCTAssertEqual(field.text, "tiếng ")
    }

    /// Two words typed back to back without a pump: the spaces and the letters
    /// after them keep their order, so the text reconstructs exactly.
    func test_fastTyping_twoWords_keepOrder() {
        useInFlightSink()
        var field = TextFieldModel()

        typeFast("vieejt nam ")
        sink.deliverAll { field.apply($0) }
        XCTAssertEqual(field.text, "việt nam ")
    }

    /// A letter typed right after a tone key must land after the tone's
    /// replace, not before it ("tiế" + "n" -> "tiến", never "tiêsn").
    func test_letterAfterToneKey_keepsOrder() {
        useInFlightSink()
        var field = TextFieldModel()

        typeFast("tiees")
        typeFast("n")
        sink.deliverAll { field.apply($0) }
        XCTAssertEqual(field.text, "tiến")
    }

    /// A Backspace right after a replace used to delete a character of the
    /// word BEFORE the queued replace/text landed.
    func test_backspaceAfterReplace_keepsOrder() {
        useInFlightSink()
        var field = TextFieldModel()

        typeFast("vieejt")
        // The space commits and queues behind the in-flight replaces; the
        // Backspace that follows deletes that space once it has landed.
        assertConsumed(send(tap, .keyDown, keyDownEvent(49)))
        assertConsumed(send(tap, .keyDown, keyDownEvent(51)),
                       "the Backspace must queue behind the space it deletes")
        sink.deliverAll { field.apply($0) }
        XCTAssertEqual(field.text, "việt")
    }

    /// A Return right after a replace used to submit/insert the newline
    /// before the rewrite arrived (chat apps lost the message).
    func test_enterAfterReplace_keepsOrder() {
        useInFlightSink()
        var field = TextFieldModel()

        typeFast("vieejt")
        assertConsumed(send(tap, .keyDown, keyDownEvent(36)),
                       "the Return must queue behind the in-flight replace")
        sink.deliverAll { field.apply($0) }
        XCTAssertEqual(field.text, "việt\n")
    }

    /// A synthetic event the tap never sees return (dropped, tap disabled
    /// mid-flight) must not keep every key on the re-post path forever.
    func test_pendingSyntheticCounter_resetsAfterTimeout() {
        useInFlightSink()

        typeFast("v")
        XCTAssertEqual(tap.pendingSynthetic, 1)

        // Pretend the post never came back and the 250 ms window elapsed.
        tap.lastSyntheticPostTime -= 1.0
        XCTAssertFalse(tap.syntheticEventsInFlight())
        XCTAssertEqual(tap.pendingSynthetic, 0)

        // The next key passes through natively again.
        assertPassed(send(tap, .keyDown, keyDownEvent(49)))
        XCTAssertFalse(sink.calls.contains(.key(49)),
                       "nothing was re-posted after the counter was reset")
    }

    // MARK: - Post-commit word editing (LabanKey-style)

    /// Types `word`, commits it with space, arrows left onto the word end,
    /// then sends `ch` as the edit key.
    private func typeCommitArrowLeftThenEdit(_ word: String, _ ch: Character) {
        let keyCodes: [Character: Int64] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "j": 38, "k": 40,
            "l": 37, "c": 8, "n": 45, "o": 31, "i": 34, "e": 14, "r": 15,
            "t": 17, "u": 32, "w": 13, "g": 5, "b": 11, "v": 9, "p": 35,
        ]
        for c in word {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: c), unicode: String(c))))
        }
        assertPassed(send(tap, .keyDown, keyDownEvent(49)))  // space commits
        assertPassed(send(tap, .keyDown, keyDownEvent(123))) // left arrow
        assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
    }

    func test_editCommittedWord_toneKeyReplacesInPlace() {
        // "don" + space commits "don"; arrow-left onto the word end; 's'
        // re-renders it as "dón": 2 backspaces eat "on", then "ón" is typed.
        for ch in "don" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        assertPassed(send(tap, .keyDown, keyDownEvent(49)))
        assertPassed(send(tap, .keyDown, keyDownEvent(123)))

        sink.reset()
        assertConsumed(send(tap, .keyDown, keyDownEvent(1, unicode: "s")))
        XCTAssertEqual(sink.calls, [.backspaces(2), .text("ón")])
    }

    func test_editCommittedWord_backspaceInsteadOfArrowAlsoArms() {
        // Commit "don", then delete the space with backspace — the caret
        // lands on the word end and the edit arms the same way.
        for ch in "don" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        assertPassed(send(tap, .keyDown, keyDownEvent(49)))
        assertPassed(send(tap, .keyDown, keyDownEvent(51)))

        sink.reset()
        assertConsumed(send(tap, .keyDown, keyDownEvent(1, unicode: "s")))
        XCTAssertEqual(sink.calls, [.backspaces(2), .text("ón")])
    }

    /// A Backspace only deletes one of the tracked separators when the caret
    /// sits INSIDE the tracked gap. Two Right arrows push the caret past it
    /// (the caret did not move on screen — it was already at the line end), so
    /// the deleted char is untracked: consuming the separator there left the
    /// ring claiming a gap char that is not on screen.
    func test_backspaceRightOfTrackedGap_doesNotConsumeSeparator() {
        for ch in "don" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        assertPassed(send(tap, .keyDown, keyDownEvent(49)))   // space → gap 1, offset -1
        XCTAssertEqual(tap._engine.trailingGap, 1)

        assertPassed(send(tap, .keyDown, keyDownEvent(124)))  // right → -2
        assertPassed(send(tap, .keyDown, keyDownEvent(124)))  // right → -3
        XCTAssertEqual(tap.editCaretBack, -3)

        assertPassed(send(tap, .keyDown, keyDownEvent(51)))   // backspace
        // The untracked delete drops the history instead of eating a separator
        // the caret was never next to (old code left offset -2, gap 0).
        XCTAssertEqual(tap.editCaretBack, 0)
        XCTAssertEqual(tap._engine.trailingGap, 0, "the ring must be dropped, not shrunk")

        sink.reset()
        assertConsumed(send(tap, .keyDown, keyDownEvent(1, unicode: "s")))
        XCTAssertEqual(sink.calls, [.text("s")], "no ghost edit at the untracked caret")
    }

    func test_editCommittedWord_midWordCaretEdits() {
        for ch in "don" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        assertPassed(send(tap, .keyDown, keyDownEvent(49)))
        // Two arrow-lefts put the caret mid-word ("do|n", editCaretBack = 1).
        assertPassed(send(tap, .keyDown, keyDownEvent(123)))
        assertPassed(send(tap, .keyDown, keyDownEvent(123)))

        // Mid-word edit: the "n" tail is forward-deleted, "do" is
        // backspaced, and the re-rendered "dón" is posted.
        sink.reset()
        assertConsumed(send(tap, .keyDown, keyDownEvent(1, unicode: "s")))
        XCTAssertEqual(sink.calls, [.forwardDeletes(1), .backspaces(2), .text("dón")])
    }

    func test_escapeRestoresEnglishRawWhileComposing() {
        // "vieet" renders "viêt"; Escape erases the render and posts the
        // raw keystrokes back, consuming the key (no Escape reaches the app).
        let keyCodes: [Character: Int64] = ["v": 9, "i": 34, "e": 14, "t": 17]
        for ch in "vieet" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCodes[ch]!, unicode: String(ch))), "char \(ch)")
        }
        sink.reset()
        assertConsumed(send(tap, .keyDown, keyDownEvent(53)))
        XCTAssertEqual(sink.calls, [.backspaces(4), .text("vieet")])
        XCTAssertFalse(tap._engine.isComposing)
    }

    func test_escapeRestoresWholeWordAfterSyllableSplit() {
        // "bister" renders "bítẻ" — the split commits "bí" and only "ter"
        // stays composing. Escape must restore the WHOLE word ("bister"),
        // not just the composing tail (which used to post "ter").
        for ch in "bister" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))), "char \(ch)")
        }
        sink.reset()
        assertConsumed(send(tap, .keyDown, keyDownEvent(53)))
        XCTAssertEqual(sink.calls, [.backspaces(4), .text("bister")])
        XCTAssertFalse(tap._engine.isComposing)
    }

    func test_escapePassesThroughWhenRenderMatchesRaw() {
        // "abc" renders literally — nothing to restore, so Escape keeps its
        // normal role (dismiss dialogs etc.) and passes through.
        let keyCodes: [Character: Int64] = ["a": 0, "b": 11, "c": 8]
        for ch in "abc" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCodes[ch]!, unicode: String(ch))), "char \(ch)")
        }
        sink.reset()
        assertPassed(send(tap, .keyDown, keyDownEvent(53)))
        XCTAssertTrue(sink.calls.isEmpty)
    }

    func test_escapeInTerminalPassesThroughWhileComposing() {
        // vim: Escape must leave insert mode, so a terminal never trades it
        // for the "restore raw keys" rewrite. The rendered word stays.
        tap.appDetector = StubAppDetector(bundleID: "com.apple.Terminal")
        for ch in "vieet" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))), "char \(ch)")
        }
        sink.reset()
        assertPassed(send(tap, .keyDown, keyDownEvent(53)))
        XCTAssertTrue(sink.calls.isEmpty)
        XCTAssertFalse(tap._engine.isComposing)
    }

    func test_otherMouseDownDropsTheComposition() {
        // A middle click moves the caret (or pastes) like any click.
        for ch in "vie" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        XCTAssertTrue(tap._engine.isComposing)
        assertPassed(send(tap, .otherMouseDown, keyDownEvent(0)))
        XCTAssertFalse(tap._engine.isComposing)
    }

    func test_escapePassesThroughWhenIdle() {
        // Not composing at all — Escape passes through untouched.
        assertPassed(send(tap, .keyDown, keyDownEvent(53)))
        XCTAssertTrue(sink.calls.isEmpty)
    }

    /// Real hardware arrow keyDowns carry function-key flags
    /// (.maskSecondaryFn + .maskNumericPad) even with no modifier held.
    /// The modifier-cursor reset must NOT swallow them, or the committed
    /// word is wiped and post-commit editing never arms.
    func test_editCommittedWord_realArrowFlagsStillArm() {
        for ch in "don" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        assertPassed(send(tap, .keyDown, keyDownEvent(49)))

        // Arrow-left exactly as a real keyboard delivers it: function-key flags set.
        let realArrow = keyDownEvent(123, flags: [.maskSecondaryFn, .maskNumericPad])
        assertPassed(send(tap, .keyDown, realArrow))
        XCTAssertFalse(tap._engine.isComposing)  // committed, not reset

        sink.reset()
        assertConsumed(send(tap, .keyDown, keyDownEvent(1, unicode: "s")))
        XCTAssertEqual(sink.calls, [.backspaces(2), .text("ón")])
    }

    func test_editCommittedWord_modifierArrowStillResets() {
        for ch in "don" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        assertPassed(send(tap, .keyDown, keyDownEvent(49)))

        // Cmd+Arrow is a real jump (line start/end): the history must reset.
        assertPassed(send(tap, .keyDown, keyDownEvent(123, flags: .maskCommand)))
        sink.reset()

        assertConsumed(send(tap, .keyDown, keyDownEvent(1, unicode: "s")))
        XCTAssertEqual(sink.calls, [.text("s")])
    }

    func test_editCommittedWord_mouseDownDisarms() {
        for ch in "don" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        assertPassed(send(tap, .keyDown, keyDownEvent(49)))
        assertPassed(send(tap, .keyDown, keyDownEvent(123))) // edit-armed

        assertPassed(send(tap, .leftMouseDown, keyDownEvent(0)))
        sink.reset()

        // The reset cleared the committed-word history: the edit no longer
        // fires and the key feeds normally.
        assertConsumed(send(tap, .keyDown, keyDownEvent(1, unicode: "s")))
        XCTAssertEqual(sink.calls, [.text("s")])
    }

    func test_editCommittedWord_midSentenceSecondWord() {
        // "ab cd eg " — arrow back onto "cd" (the middle word) and edit it.
        // Boundary for cd's end = len("eg") + its 1 separator = 3 behind the
        // anchor; the post-commit caret starts 1 right of it, so 4 arrows.
        for word in ["ab", "cd", "eg"] {
            for ch in word {
                assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
            }
            assertPassed(send(tap, .keyDown, keyDownEvent(49)))
        }
        for _ in 0..<("eg".count + 1 + 1) {
            assertPassed(send(tap, .keyDown, keyDownEvent(123)))
        }
        // Typing at cd's end re-enters "cd" → "cds": no backspaces needed
        // (common prefix), just the suffix.
        sink.reset()
        assertConsumed(send(tap, .keyDown, keyDownEvent(1, unicode: "s")))
        XCTAssertEqual(sink.calls, [.text("s")])
    }

    /// Arrow-left WHILE composing commits the word and makes it the newest
    /// committed word — the anchor must re-root at the caret. The old code
    /// applied +/-1 to the offset measured from the previous anchor, so for
    /// any word typed after a committed word the tracked offset was wrong:
    /// the edit missed and the typed char was inserted literally mid-word.
    func test_editCommittedWord_arrowWhileComposingReanchors() {
        // "ab " committed, "don" still composing; one left arrow lands the
        // caret at "do|n" and 's' must mid-word-edit "don" → "dón".
        for ch in "ab " {
            if ch == " " {
                assertPassed(send(tap, .keyDown, keyDownEvent(49)))
            } else {
                assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
            }
        }
        for ch in "don" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        XCTAssertTrue(tap._engine.isComposing)
        assertPassed(send(tap, .keyDown, keyDownEvent(123)))  // left arrow
        XCTAssertEqual(tap.editCaretBack, 1)

        sink.reset()
        assertConsumed(send(tap, .keyDown, keyDownEvent(1, unicode: "s")))
        XCTAssertEqual(sink.calls, [.forwardDeletes(1), .backspaces(2), .text("dón")])
    }

    /// Same re-anchor, but the composing word contains transform keystrokes
    /// ("vieejt" → "việt") that drifted the naive -1-per-key tracking.
    func test_editCommittedWord_transformedWordArrowReanchors() {
        assertPassed(send(tap, .keyDown, keyDownEvent(49)))    // leading space state
        for ch in "vieejt" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        assertPassed(send(tap, .keyDown, keyDownEvent(123)))
        XCTAssertEqual(tap.editCaretBack, 1)

        sink.reset()
        assertConsumed(send(tap, .keyDown, keyDownEvent(1, unicode: "s")))
        XCTAssertEqual(sink.calls, [.forwardDeletes(1), .backspaces(3), .text("viết")])
    }

    /// A backspace consumed while composing moves the caret by the rendered
    /// delta — the anchor offset must track it for later arrows/edits.
    func test_backspaceWhileComposing_updatesAnchorOffset() {
        for ch in "ab " {
            if ch == " " {
                assertPassed(send(tap, .keyDown, keyDownEvent(49)))
            } else {
                assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
            }
        }
        for ch in "don" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        XCTAssertEqual(tap.editCaretBack, -4)  // space + 3 rendered chars

        assertConsumed(send(tap, .keyDown, keyDownEvent(51)))  // backspace
        XCTAssertEqual(tap.editCaretBack, -3)
    }

    /// Numpad Enter (76) is a break key, not a character: it must commit the
    /// composing word and pass through natively (posting "\r" as text loses
    /// the submit/newline semantics in forms and chat fields).
    func test_numpadEnter_commitsAndPassesThrough() {
        for ch in "vie" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        XCTAssertTrue(tap._engine.isComposing)

        assertPassed(send(tap, .keyDown, keyDownEvent(76)))
        XCTAssertFalse(tap._engine.isComposing)
        XCTAssertTrue(tap.isAtSentenceStart)
    }

    /// Help/Insert (keyCode 114) has no character, so it inserts nothing on
    /// screen. Noting a `"\0"` separator recorded a phantom gap char the ring
    /// could never account for: the next Backspace/typing was off by one.
    func test_helpKey_recordsNoPhantomSeparator() {
        for ch in "don" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        XCTAssertTrue(tap._engine.isComposing)

        assertPassed(send(tap, .keyDown, keyDownEvent(114)))
        XCTAssertFalse(tap._engine.isComposing)
        XCTAssertEqual(tap.editCaretBack, 0, "the caret sits on the word end")
        XCTAssertEqual(tap._engine.trailingGap, 0, "no char was inserted — no separator may be noted")
    }

    /// Forward Delete removes the char right of the caret without moving it.
    /// At the END of the commit space it deletes untracked text (the space
    /// stays and so does the ring); INSIDE the tracked separators which one
    /// it removed is uncertain, so tracking drops instead of guessing.
    func test_forwardDeleteInsideGap_dropsTracking() {
        for ch in "don" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        assertPassed(send(tap, .keyDown, keyDownEvent(49)))   // space → gap 1, offset -1
        XCTAssertEqual(tap.editCaretBack, -1)

        // Caret right of the space: the deleted char is untracked text.
        assertPassed(send(tap, .keyDown, keyDownEvent(117)))
        XCTAssertEqual(tap.editCaretBack, -1)

        assertPassed(send(tap, .keyDown, keyDownEvent(49)))   // space → gap 2, offset -2
        XCTAssertEqual(tap.editCaretBack, -2)

        // One left puts the caret between the two spaces: the forward delete
        // inside the gap drops the ring.
        assertPassed(send(tap, .keyDown, keyDownEvent(123)))
        assertPassed(send(tap, .keyDown, keyDownEvent(117)))
        XCTAssertEqual(tap.editCaretBack, 0)
        XCTAssertEqual(tap._engine.trailingGap, 0, "the ring must be dropped, not shrunk")

        sink.reset()
        assertConsumed(send(tap, .keyDown, keyDownEvent(1, unicode: "s")))
        XCTAssertEqual(sink.calls, [.text("s")], "a fresh keystroke, not an edit")
    }

    /// Inserting a space inside committed text (offset > 0) breaks the ring
    /// geometry — the history must reset, not drift.
    func test_spaceInsideCommittedText_resetsHistory() {
        for ch in "don" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        assertPassed(send(tap, .keyDown, keyDownEvent(49)))   // offset -1
        assertPassed(send(tap, .keyDown, keyDownEvent(123)))  // at "don|" → 0
        assertPassed(send(tap, .keyDown, keyDownEvent(123)))  // "do|n" → +1
        XCTAssertEqual(tap.editCaretBack, 1)

        assertPassed(send(tap, .keyDown, keyDownEvent(49)))   // space mid-word
        XCTAssertEqual(tap.editCaretBack, 0)
        XCTAssertFalse(tap._engine.isComposing)
    }

    // MARK: - Committed-word ring (caret simulator)

    /// Caret-aware screen simulator over the real `EventTap`: applies every
    /// recorded injection plan at the caret and, for a PASSED key, the app's
    /// native effect (insert the char, Backspace deletes left, Left/Right
    /// move the caret, Enter inserts a newline). A CONSUMED boundary key has
    /// no native effect: its separator arrives from the plan (re-posted text
    /// or a synthetic `.key(36)`), which is the whole point of consuming it.
    /// Mirrors `../uvie-rs/crates/uvie-host/examples/zz_sim.rs`.
    /// Script chars: `<` Backspace, `{` Left, `}` Right, others type.
    /// `step` observes every key with what the tap decided for it and the
    /// screen afterwards (used by the Backspace walk tests).
    private func simulate(
        _ script: String,
        step: ((_ key: Character, _ passedThrough: Bool, _ calls: [RecordingSink.Call], _ screen: String) -> Void)? = nil
    ) -> String {
        var screen: [Character] = []
        var caret = 0

        func applyPlan(_ calls: [RecordingSink.Call]) {
            for call in calls {
                switch call.method {
                case "backspaces", "compoundBackspaces", "selectionBackspaces":
                    let arg = call.arg.split(separator: "|", maxSplits: 1).first.map(String.init)
                        ?? call.arg
                    for _ in 0..<(Int(arg) ?? 0) where caret > 0 {
                        caret -= 1
                        screen.remove(at: caret)
                    }
                case "forwardDeletes", "compoundForwardDeletes", "selectionForwardDeletes":
                    for _ in 0..<(Int(call.arg) ?? 0) where caret < screen.count {
                        screen.remove(at: caret)
                    }
                case "text":
                    for ch in call.arg {
                        screen.insert(ch, at: caret)
                        caret += 1
                    }
                case "key":
                    // A re-posted Return/keypad Enter inserts a newline.
                    let code = Int64(call.arg.split(separator: "|", maxSplits: 1).first.map(String.init)
                        ?? call.arg) ?? 0
                    if code == 36 || code == 76 {
                        screen.insert("\n", at: caret)
                        caret += 1
                    }
                default:
                    break
                }
            }
        }

        func applyNative(_ ch: Character) {
            switch ch {
            case "<":
                if caret > 0 {
                    caret -= 1
                    screen.remove(at: caret)
                }
            case "{":
                if caret > 0 { caret -= 1 }
            case "}":
                if caret < screen.count { caret += 1 }
            case "\n":
                screen.insert("\n", at: caret)
                caret += 1
            default:
                screen.insert(ch, at: caret)
                caret += 1
            }
        }

        for scriptChar in script {
            var code: Int64 = 0
            var unicode: String?
            switch scriptChar {
            case "<": code = 51
            case "{": code = 123
            case "}": code = 124
            case "\n": code = 36
            case " ": code = 49
            default:
                code = keyCode(for: scriptChar)
                unicode = String(scriptChar)
            }
            sink.reset()
            let result = send(tap, .keyDown, keyDownEvent(code, unicode: unicode))
            if result != nil {
                applyNative(scriptChar)
            }
            applyPlan(sink.calls)
            step?(scriptChar, result != nil, sink.calls, String(screen))
        }

        var out = String(screen)
        out.insert("|", at: out.index(out.startIndex, offsetBy: caret))
        return out
    }

    /// Ports the uvie-rs dispatcher scenarios (`zz_sim.rs`): editing across
    /// punctuation / double separators, editing an older word without
    /// destroying the newer ones, and Backspace re-opening a committed word.
    /// Each case starts from a fresh tap, like a fresh simulator.
    func test_committedWordRing_caretScenarios() {
        let cases: [(String, String)] = [
            // Editing across punctuation / double separators.
            ("vieet. {{j", "việt|. "),
            ("ddi hoc. {{j", "đi học|. "),
            ("tieng  {{j", "tiệng|  "),
            // Editing an OLDER word keeps the newer ones editable.
            ("vieet nam {{{{{j}}}}}{j", "việt nạm| "),
            // An idle Backspace is a native one-char delete: the word stays
            // editable, so 'j' tones the shortened "viê" and 't' restores it.
            ("vieet <<j", "việ|"),
            ("vieet <<tj", "việt|"),
            // Plain word-end edits.
            ("vieet {j", "việt| "),
            ("vieet{j", "việt|"),
            ("vieet,{j", "việt|,"),
            // Older words in a longer sentence.
            ("chao ban {{{{{f", "chào| ban "),
            ("ban, toi {{{{{{f", "bàn|, toi "),
            ("moot hai ba {{{{{{{{j", "một| hai ba "),
            // English prose (dictionary + retroactive restore) and Vietnamese
            // prose, as typed in the live scenarios: the boundary char handed
            // to `commit_with` decides the English/code rules.
            ("reset ", "reset |"),
            ("Reset the server ", "Reset the server |"),
            ("this is a test ", "this is a test |"),
            ("this is a test\n", "this is a test\n|"),
            ("law. ", "law. |"),
            ("tieengs Vieetj raast hay ", "tiếng Việt rất hay |"),
            ("Ddawsk Lawsk ", "Đắk Lắk |"),
            // A word a code char terminates keeps its literal keystrokes.
            ("dduwowngf ", "đường |"),
            ("dduwowngf_ ", "dduwowngf_ |"),
            // A held Backspace over committed text: one native char per press.
            ("hello world<<<<<", "hello |"),
        ]

        for (script, want) in cases {
            tap = makeEventTap()
            tap.editCommittedEnabled = true
            sink = RecordingSink()
            tap.outputSink = sink
            tap.appDetector = detector
            tap.axInjector = axInjector
            pinEngineOptions()
            XCTAssertEqual(simulate(script), want, "script \(script)")
        }
    }

    /// Pins the engine options the committed-word scenarios were recorded
    /// with (zz_sim: Telex + dictionary / restore-raw override, every other
    /// knob off) so a developer's real settings cannot skew them.
    private func pinEngineOptions() {
        tap._engine.setModernOrthography(false)
        tap._engine.setRelaxedCoda(false)
        tap._engine.setQuickTelex(false)
        tap._engine.setQuickStart(false)
        tap._engine.setEnglishOverride(true)
    }

    /// A held Backspace over committed text is a plain native delete: every
    /// press passes through with no injected edit (nothing races the key
    /// repeat) and the screen loses exactly one char per press. Ports
    /// `backspace_walks_committed_text_one_char_per_press` from uvie-rs.
    func test_backspaceHeldOverCommittedText_deletesOneCharPerPress() {
        tap.editCommittedEnabled = true
        pinEngineOptions()
        let presses = 15
        var decisions: [(passed: Bool, calls: [RecordingSink.Call])] = []
        var screens: [String] = []
        let script = "tieengs vieetj " + String(repeating: "<", count: presses)
        _ = simulate(script) { key, passed, calls, screen in
            guard key == "<" else { return }
            decisions.append((passed, calls))
            screens.append(screen)
        }

        XCTAssertEqual(decisions.count, presses)
        XCTAssertTrue(decisions.allSatisfy { $0.passed }, "every press must pass through natively")
        XCTAssertTrue(
            decisions.allSatisfy { $0.calls.isEmpty },
            "a Backspace on committed text must never inject a synthetic edit"
        )

        var want = "tiếng việt "
        for screen in screens {
            want = String(want.dropLast())
            XCTAssertEqual(screen, want)
        }
        XCTAssertTrue(screens.last?.isEmpty ?? false, "15 presses clear the line")
    }

    /// Deleting chars of an English word never re-renders it as Telex: the
    /// old keystroke-undo path turned "hello wo" into "hello ư".
    func test_backspaceOverEnglishWords_staysEnglish() {
        tap.editCommittedEnabled = true
        pinEngineOptions()
        var screens: [String] = []
        _ = simulate("hello world " + String(repeating: "<", count: 4)) { key, _, _, screen in
            if key == "<" { screens.append(screen) }
        }
        XCTAssertEqual(screens, ["hello world", "hello worl", "hello wor", "hello wo"])
    }

    /// A committed word is rendered under the language of the sentence
    /// BEFORE it: the engine's NaturalLanguage hint is applied at every word
    /// commit (never per keystroke), so an English sentence restores its
    /// English words and a Vietnamese one keeps the marks on ambiguous
    /// words.
    func test_contextHint_keepsVietnameseWordAfterEnglishNouns() {
        pinEngineOptions()
        tap._engine.contextDetectionEnabled = true
        // "deploy server" alone scores English but is only two words, so the
        // hint stays auto — the engine's own rules keep "nó".
        XCTAssertEqual(simulate("deploy server nos "), "deploy server nó |")
    }

    func test_contextHint_restoresEnglishWordInEnglishSentence() {
        pinEngineOptions()
        tap._engine.contextDetectionEnabled = true
        // "fix the bug " is a three-word English sentence → English hint, so
        // "cos" is restored instead of rendering "có".
        XCTAssertEqual(simulate("fix the bug cos "), "fix the bug cos |")
    }

    func test_contextHint_keepsVietnameseMarksInVietnameseSentence() {
        pinEngineOptions()
        tap._engine.contextDetectionEnabled = true
        // "Tôi thấy " is Vietnamese → "car" keeps "cả".
        XCTAssertEqual(simulate("Tooi thaays car nhaf "), "Tôi thấy cả nhà |")
    }

    /// The recognizer must not be fed the ambiguous word's own reading:
    /// "thí" on screen would score Vietnamese and lock the sentence there.
    func test_contextHint_englishSentenceStartingWithAmbiguousWord() {
        pinEngineOptions()
        tap._engine.contextDetectionEnabled = true
        XCTAssertEqual(simulate("this is a test "), "this is a test |")
        XCTAssertEqual(simulate("em nos cos ver ddepj "), "em nó có vẻ đẹp |")
        XCTAssertEqual(simulate("anh review code cos ver oonr "), "anh review code có vẻ ổn |")
        XCTAssertEqual(simulate("awware "), "aware |")
    }

    /// Control: with the setting off the same English sentence keeps the
    /// Vietnamese rendering of the ambiguous word.
    func test_contextHintOff_leavesEnglishAmbiguousWordVietnamese() {
        pinEngineOptions()
        tap._engine.contextDetectionEnabled = false
        XCTAssertEqual(simulate("fix the bug cos "), "fix the bug có |")
    }

    /// When the system disables the tap (timeout/user input), keystrokes
    /// reach the app raw. On the re-enable notification the engine state is
    /// stale — it must be dropped or the next keystroke diffs against text
    /// that no longer matches the screen (ghost characters).
    func test_tapReenabled_resetsEngineState() {
        for ch in "vie" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        XCTAssertTrue(tap._engine.isComposing)

        // kCGEventTapDisabledByTimeout — the handle() path re-enables and
        // must reset engine state regardless of the tap handle.
        let disabled = CGEventType(rawValue: 0xFFFFFFFE)!
        assertPassed(send(tap, disabled, keyDownEvent(0, unicode: "v")))
        XCTAssertFalse(tap._engine.isComposing)
        XCTAssertEqual(tap.editCaretBack, 0)
    }

    /// In an AX app, a character whose injection declined passes through —
    /// its keyUp must follow (the keyDown went to the app natively).
    func test_passedThroughKeyDown_keepsItsKeyUp_axPath() {
        detector.bundleID = "com.apple.Spotlight"
        axInjector.feedSuccess = false
        assertPassed(send(tap, .keyDown, keyDownEvent(9, unicode: "v")))
        assertPassed(send(tap, .keyUp, keyUpEvent(9, unicode: "v")))
    }

    /// A marked passed-through keyCode releases once, then the set forgets
    /// it: a later consumed keyDown suppresses its keyUp again.
    func test_passedThroughKey_releasesOnceThenForgets() {
        tap.passedThroughKeys.insert(0)
        assertPassed(send(tap, .keyUp, keyUpEvent(0)))
        assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: "a")))
        assertConsumed(send(tap, .keyUp, keyUpEvent(0)))
    }

    /// The complementary invariant: a consumed keyDown still suppresses its
    /// keyUp (the synthetic replacement was already posted).
    func test_consumedKeyDown_stillSuppressesKeyUp() {
        assertConsumed(send(tap, .keyDown, keyDownEvent(9, unicode: "v")))
        assertConsumed(send(tap, .keyUp, keyUpEvent(9, unicode: "v")))
    }

    /// A stale passed-through entry (its keyUp was lost to a tap disable, an
    /// excluded app or an app switch) must not make a later CONSUMED key's
    /// keyUp pass through — the app would see a release for a keyDown it never
    /// got. The set is scoped to the current key cycle.
    func test_tapDisabled_clearsPassedThroughKeys() {
        tap.passedThroughKeys.insert(0)
        let disabled = CGEventType(rawValue: 0xFFFFFFFE)!
        assertPassed(send(tap, disabled, keyDownEvent(0, unicode: "v")))
        XCTAssertTrue(tap.passedThroughKeys.isEmpty)

        // The key is consumed again, so its keyUp is suppressed.
        assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: "a")))
        assertConsumed(send(tap, .keyUp, keyUpEvent(0, unicode: "a")))
    }

    func test_interruptedTapCannotCompleteAnOldHotkeyOrReuseAXText() {
        for reason in [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput] {
            let resets = axInjector.resetCount
            tap.fnIsDown = true
            tap.fnWasTap = true
            tap.customChordTapArmed = true
            tap.pendingSynthetic = 3
            assertPassed(send(tap, reason, keyDownEvent(0)))
            XCTAssertFalse(tap.fnIsDown)
            XCTAssertFalse(tap.fnWasTap)
            XCTAssertFalse(tap.customChordTapArmed)
            XCTAssertEqual(tap.pendingSynthetic, 0)
            XCTAssertGreaterThan(axInjector.resetCount, resets)
        }
    }

    func test_excludedAppSwitch_clearsPassedThroughKeys() {
        tap.passedThroughKeys.insert(9)
        tap.cachedExcludedApps = ["com.test.excluded"]
        detector.bundleID = "com.test.excluded"

        assertPassed(send(tap, .keyDown, keyDownEvent(9, unicode: "v")))
        XCTAssertTrue(tap.passedThroughKeys.isEmpty)
    }

    /// Maps a character to its mac virtual keycode so the event routes like
    /// a real keystroke (ASCII values collide with break keys: 't'=116 is
    /// PageUp, 'u'=117 Forward Delete, 'w'=119 End, 'y'=121 PageDown).
    private func keyCode(for ch: Character) -> Int64 {
        let map: [Character: Int64] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7,
            "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15,
            "y": 16, "t": 17, "u": 32, "i": 34, "o": 31, "p": 35, "l": 37,
            "j": 38, "k": 40, "n": 45, "m": 46, ",": 43, ".": 47,
        ]
        // A capital letter is the same physical key with Shift held.
        return map[ch] ?? map[Character(ch.lowercased())] ?? Int64(ch.asciiValue ?? 0)
    }

    // MARK: - Modifiers & mouse

    func test_commandCharacter_passesThrough() {
        assertPassed(send(tap, .keyDown, keyDownEvent(9, flags: .maskCommand, unicode: "v")))
        XCTAssertTrue(sink.calls.isEmpty)
    }

    func test_commandA_selectionShortcut_resetsEngine() {
        for ch in "vie" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: String(ch))))
        }

        assertPassed(send(tap, .keyDown, keyDownEvent(0, flags: .maskCommand, unicode: "a")))
        XCTAssertFalse(tap._engine.isComposing)
    }

    /// A Cmd/Ctrl chord that changes keyboard focus (Cmd+` between windows,
    /// Cmd/Ctrl+Tab between tabs) moves the caret to another window the tap
    /// cannot track. Keeping the composition alive made the next keystroke
    /// backspace into the NEW window's text ("vie" + Cmd+` + "t" deleted two
    /// characters and inserted "việt").
    func test_commandFocusChord_dropsComposition() {
        for keyCode in [Int64(50), 48] { // Cmd+` and Cmd+Tab
            tap._engine.reset()
            for ch in "vie" {
                assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: String(ch))))
            }
            XCTAssertTrue(tap._engine.isComposing)

            assertPassed(send(tap, .keyDown, keyDownEvent(keyCode, flags: .maskCommand)))
            XCTAssertFalse(tap._engine.isComposing, "Cmd+\(keyCode) must drop the composing word")
            XCTAssertEqual(tap.editCaretBack, 0)

            sink.reset()
            assertConsumed(send(tap, .keyDown, keyDownEvent(17, unicode: "t")))
            XCTAssertEqual(sink.calls, [.text("t")], "the next key starts a fresh word")
        }

        // Ctrl+Tab switches tabs in browsers and terminals the same way.
        for ch in "vie" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: String(ch))))
        }
        assertPassed(send(tap, .keyDown, keyDownEvent(48, flags: .maskControl)))
        XCTAssertFalse(tap._engine.isComposing)
    }

    /// Readline/emacs editing chords (Ctrl+W delete word, Ctrl+K kill line,
    /// Ctrl+U …) delete text behind the engine's back. They used to fall
    /// through the generic modifier pass-through, so the next keystroke
    /// diffed into the already-deleted text (ghost deletions).
    func test_ctrlReadlineCommand_dropsComposition() {
        for keyCode in [Int64(13), 40, 32] { // W, K, U
            tap._engine.reset()
            for ch in "vie" {
                assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: String(ch))))
            }
            XCTAssertTrue(tap._engine.isComposing)

            assertPassed(send(tap, .keyDown, keyDownEvent(keyCode, flags: .maskControl)))
            XCTAssertFalse(tap._engine.isComposing, "Ctrl+\(keyCode) must drop the composing word")

            sink.reset()
            assertConsumed(send(tap, .keyDown, keyDownEvent(17, unicode: "t")))
            XCTAssertEqual(sink.calls, [.text("t")], "the next key must not eat deleted text")
        }
    }

    /// Copy (Cmd+C / Ctrl+C) changes nothing on screen, so it must keep the
    /// composition editable — the allowlist of the blanket Cmd/Ctrl reset.
    func test_commandCopy_keepsComposition() {
        for ch in "vie" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: String(ch))))
        }
        XCTAssertTrue(tap._engine.isComposing)

        assertPassed(send(tap, .keyDown, keyDownEvent(8, flags: .maskCommand)))
        XCTAssertTrue(tap._engine.isComposing, "copy must not drop the composing word")

        sink.reset()
        assertConsumed(send(tap, .keyDown, keyDownEvent(17, unicode: "t")))
        XCTAssertEqual(sink.calls, [.text("t")], "the composition continues after a copy")
        XCTAssertEqual(tap._engine.currentOutput(), "viet")
    }

    func test_flagsChanged_passesThroughAndArmsRefreshBudget() {
        assertPassed(send(tap, .flagsChanged, keyDownEvent(54, flags: .maskCommand)))
        XCTAssertEqual(tap.axRefreshAttempts, EventTap.axRefreshMaxAttempts)
    }

    /// Paste/cut/undo insert or remove text the engine never saw. Keeping the
    /// composition alive made the next diff backspace into that text (typing
    /// "vie", pasting, then "ts" deleted two pasted characters).
    func test_pasteWhileComposing_resetsEngine() {
        for ch in "vie" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: String(ch))))
        }
        XCTAssertTrue(tap._engine.isComposing)

        assertPassed(send(tap, .keyDown, keyDownEvent(9, flags: .maskCommand, unicode: "v")))
        XCTAssertFalse(tap._engine.isComposing, "paste must drop the composing word")

        sink.reset()
        assertConsumed(send(tap, .keyDown, keyDownEvent(17, unicode: "t")))
        XCTAssertEqual(sink.calls, [.text("t")], "the next key starts a fresh word")
    }

    func test_undoAndCutWhileComposing_resetEngine() {
        for keyCode in [Int64(6), 7] { // Z, X
            tap._engine.reset()
            for ch in "vie" {
                assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: String(ch))))
            }
            XCTAssertTrue(tap._engine.isComposing)

            assertPassed(send(tap, .keyDown, keyDownEvent(keyCode, flags: .maskCommand)))
            XCTAssertFalse(tap._engine.isComposing, "Cmd+\(keyCode) must drop the composing word")
        }
    }

    /// An Option combination that types a glyph (dead key: Option+E → ´)
    /// inserts text behind the engine's back, the same desync as a paste.
    func test_optionDeadKeyWhileComposing_resetsEngine() {
        for ch in "vie" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: String(ch))))
        }
        XCTAssertTrue(tap._engine.isComposing)

        assertPassed(send(tap, .keyDown, keyDownEvent(14, flags: .maskAlternate, unicode: "´")))
        XCTAssertFalse(tap._engine.isComposing, "dead key must drop the composing word")

        sink.reset()
        assertConsumed(send(tap, .keyDown, keyDownEvent(17, unicode: "t")))
        XCTAssertEqual(sink.calls, [.text("t")], "the next key must not eat the ´")
    }

    /// The menu bar / popover / Settings toggle and the Carbon global hotkey
    /// flip the language without going through `triggerToggle`. The composing
    /// word from the old language must be dropped there too, or the next
    /// keystroke applies a stale diff (ghost text).
    func test_languageToggle_resetsEngine() {
        for ch in "vie" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: String(ch))))
        }
        XCTAssertTrue(tap._engine.isComposing)

        tap.inputMethodManager.setVietnamese(false)
        XCTAssertFalse(tap._engine.isComposing, "switching to English must drop the composition")

        // And back again.
        tap.inputMethodManager.isVietnamese = true
        for ch in "vie" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: String(ch))))
        }
        XCTAssertTrue(tap._engine.isComposing)
        tap.inputMethodManager.toggle()
        XCTAssertFalse(tap._engine.isComposing)
        tap.inputMethodManager.isVietnamese = true
    }

    func test_mouseDown_resetsEngineAndPassesThrough() {
        for ch in "vie" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: String(ch))))
        }

        assertPassed(send(tap, .leftMouseDown, keyDownEvent(0)))
        XCTAssertFalse(tap._engine.isComposing)
        XCTAssertTrue(tap.isAtSentenceStart)
    }

    // MARK: - English mode

    func test_englishMode_repostsCharactersSynthetically() {
        tap.inputMethodManager.isVietnamese = false

        let result = send(tap, .keyDown, keyDownEvent(9, unicode: "v"))
        assertConsumed(result)
        XCTAssertEqual(sink.calls, [.text("v")])
    }

    func test_englishMode_backspacePassesThrough() {
        tap.inputMethodManager.isVietnamese = false
        assertPassed(send(tap, .keyDown, keyDownEvent(51)))
    }

    // MARK: - App classification

    func test_excludedApp_passesEverythingThrough() {
        detector.bundleID = "com.test.excluded"
        tap.cachedExcludedApps = ["com.test.excluded"]

        assertPassed(send(tap, .keyDown, keyDownEvent(9, unicode: "v")))
        XCTAssertTrue(sink.calls.isEmpty)
    }

    func test_bypassApp_passesThrough() {
        detector.bundleID = "com.apple.loginwindow"
        assertPassed(send(tap, .keyDown, keyDownEvent(9, unicode: "v")))
        XCTAssertTrue(sink.calls.isEmpty)
    }

    func test_simulator_bypassesIME_entirely() {
        // The iOS Simulator does not forward synthetic CGEvents to the guest
        // OS — it uses its own keyboard routing. Without bypass, UVieMac
        // consumes the original keyDown and posts a synthetic replacement
        // that the Simulator never delivers, making typing impossible.
        detector.bundleID = "com.apple.iphonesimulator"
        assertPassed(send(tap, .keyDown, keyDownEvent(9, unicode: "v")))
        XCTAssertTrue(sink.calls.isEmpty, "Simulator should bypass IME — no synthetic events")
    }

    // MARK: - AX mode (Spotlight)

    func test_axApp_characterGoesThroughAXInjector() {
        detector.bundleID = "com.apple.Spotlight"

        assertConsumed(send(tap, .keyDown, keyDownEvent(9, unicode: "v")))
        XCTAssertEqual(axInjector.fedChars, ["v"])
        XCTAssertTrue(sink.calls.isEmpty)
    }

    func test_axApp_backspaceAndSpaceRouteToInjector() {
        detector.bundleID = "com.apple.Spotlight"

        assertConsumed(send(tap, .keyDown, keyDownEvent(51)))
        XCTAssertEqual(axInjector.backspaceCount, 1)

        assertPassed(send(tap, .keyDown, keyDownEvent(49)))
        XCTAssertEqual(axInjector.commitCount, 1)
        XCTAssertEqual(axInjector.committedBoundaries, [" "],
                       "the boundary char decides the engine's code-token rule")
    }

    /// Enter commits the AX composition with the newline boundary, which is
    /// what the engine's code-token rule expects for a line break.
    func test_axApp_enterCommitsWithNewlineBoundary() {
        detector.bundleID = "com.apple.Spotlight"

        assertPassed(send(tap, .keyDown, keyDownEvent(36)))
        XCTAssertEqual(axInjector.committedBoundaries, ["\n"])
    }

    func test_axApp_injectionFailure_passesThrough() {
        detector.bundleID = "com.apple.Spotlight"
        axInjector.feedSuccess = false

        assertPassed(send(tap, .keyDown, keyDownEvent(9, unicode: "v")))
        XCTAssertEqual(axInjector.fedChars, ["v"])
    }

    /// The AX path had no non-ASCII guard (the CGEvent path got one): the
    /// engine returned an empty diff, `feed` still claimed success and the
    /// event was consumed with nothing typed — Spotlight looked dead for a
    /// German/French/Spanish key. Commit the word, drop the state and pass the
    /// key through so the app inserts it natively.
    func test_axApp_nonAsciiKey_commitsAndPassesThrough() {
        detector.bundleID = "com.apple.Spotlight"

        assertConsumed(send(tap, .keyDown, keyDownEvent(9, unicode: "v")))
        XCTAssertEqual(axInjector.fedChars, ["v"])

        assertPassed(send(tap, .keyDown, keyDownEvent(14, unicode: "é")))
        XCTAssertEqual(axInjector.fedChars, ["v"], "the accented key must not be fed to the engine")
        XCTAssertEqual(axInjector.committedBoundaries, ["\0"])
        XCTAssertEqual(axInjector.resetCount, 1)

        // The passed-through keyDown keeps its keyUp.
        assertPassed(send(tap, .keyUp, keyUpEvent(14, unicode: "é")))
    }

    /// Option+Backspace deletes a whole word at the OS level. AX mode used to
    /// AX-delete a single character and consume the event; it must reset and
    /// pass through like the CGEvent path.
    func test_axApp_optionBackspace_passesThroughAndResets() {
        detector.bundleID = "com.apple.Spotlight"

        assertPassed(send(tap, .keyDown, keyDownEvent(51, flags: .maskAlternate)))
        XCTAssertEqual(axInjector.backspaceCount, 0, "the OS deletes the word, not AX")
        XCTAssertEqual(axInjector.resetCount, 1)

        assertPassed(send(tap, .keyUp, keyUpEvent(51, flags: .maskAlternate)))
        XCTAssertEqual(axInjector.backspaceCount, 0)
    }

    // MARK: - AX refresh budget (Cmd+Space → Spotlight regression)

    func test_editShortcutsDoNotTriggerAXLookups() {
        let shortcuts: [(CGEventFlags, Int64, [Int64])] = [
            (.maskCommand, 55, [8, 9, 7, 6, 0, 1, 3, 37, 51]), // Copy through address bar and delete
            (.maskControl, 59, [13, 40, 32, 4]), // Readline: W, K, U, H
        ]
        for (flags, modifier, codes) in shortcuts {
            for code in codes {
                assertPassed(send(tap, .flagsChanged, keyDownEvent(modifier, flags: flags)))
                assertPassed(send(tap, .keyDown, keyDownEvent(code, flags: flags)))
                assertPassed(send(tap, .keyUp, keyUpEvent(code, flags: flags)))
                assertPassed(send(tap, .flagsChanged, keyUpEvent(modifier)))
                assertConsumed(send(tap, .keyDown, keyDownEvent(9, unicode: "v")))
                assertConsumed(send(tap, .keyUp, keyUpEvent(9, unicode: "v")))
                XCTAssertEqual(detector.refreshCallCount, 0, "Unexpected AX lookup for key \(code)")
            }
        }
    }

    func test_holdingCommandAfterCopyStillDetectsSwitches() {
        assertPassed(send(tap, .flagsChanged, keyDownEvent(55, flags: .maskCommand)))
        for code: Int64 in [48, 49, 50] { // Tab, Space, grave
            let before = detector.refreshCallCount
            assertPassed(send(tap, .keyDown, keyDownEvent(8, flags: .maskCommand)))
            assertPassed(send(tap, .keyUp, keyUpEvent(8, flags: .maskCommand)))
            XCTAssertEqual(detector.refreshCallCount, before)
            assertPassed(send(tap, .keyDown, keyDownEvent(code, flags: .maskCommand)))
            assertPassed(send(tap, .keyUp, keyUpEvent(code, flags: .maskCommand)))
            XCTAssertEqual(detector.refreshCallCount, before + 1)
        }
    }

    func test_refreshBudget_retriesUntilFocusedAppChanges() {
        // Simulates Cmd+Space: the Space keyDown spends an attempt while
        // Spotlight is still opening (AX still reports the previous app);
        // the remaining attempts must keep retrying until the lookup returns
        // a different app — only then is detection consumed and AX mode used.
        detector = StubAppDetector(
            bundleID: "com.test.terminal",
            refreshResults: ["com.test.terminal", "com.test.terminal", "com.apple.Spotlight"]
        )
        tap.appDetector = detector

        // Cmd keyDown arms the budget.
        assertPassed(send(tap, .flagsChanged, keyDownEvent(54, flags: .maskCommand)))
        XCTAssertEqual(tap.axRefreshAttempts, EventTap.axRefreshMaxAttempts)

        // Space keyDown (Cmd held): spends an attempt, Spotlight not open yet.
        assertPassed(send(tap, .keyDown, keyDownEvent(49, flags: .maskCommand)))
        XCTAssertEqual(tap.axRefreshAttempts, EventTap.axRefreshMaxAttempts - 1)
        XCTAssertEqual(detector.refreshCallCount, 1)

        // 'v': second attempt, still the old app.
        assertConsumed(send(tap, .keyDown, keyDownEvent(9, unicode: "v")))
        XCTAssertEqual(tap.axRefreshAttempts, EventTap.axRefreshMaxAttempts - 2)
        XCTAssertEqual(detector.refreshCallCount, 2)

        // 'i': third attempt finds Spotlight — budget consumed, app updated.
        assertConsumed(send(tap, .keyDown, keyDownEvent(34, unicode: "i")))
        XCTAssertEqual(tap.axRefreshAttempts, 0)
        XCTAssertEqual(detector.bundleID, "com.apple.Spotlight")
        XCTAssertEqual(detector.refreshCallCount, 3)

        // 'e': no more refreshes, and the keystroke routes into AX mode.
        // ('i' already routed there too — the refresh that detected Spotlight
        // runs before dispatch within the same event, so AX mode applies
        // immediately from that keystroke on.)
        assertConsumed(send(tap, .keyDown, keyDownEvent(14, unicode: "e")))
        XCTAssertEqual(detector.refreshCallCount, 3)
        XCTAssertEqual(axInjector.fedChars, ["i", "e"])
    }

    func test_refreshBudget_exhaustsOnUnchangedApp() {
        // A Cmd press followed by normal typing in the same unclassified app
        // must stop paying the AX cost after the budget runs out.
        detector = StubAppDetector(bundleID: "com.test.terminal")
        tap.appDetector = detector

        assertPassed(send(tap, .flagsChanged, keyDownEvent(54, flags: .maskCommand)))

        for i in 0..<EventTap.axRefreshMaxAttempts {
            assertConsumed(send(tap, .keyDown, keyDownEvent(9, unicode: "v")))
            XCTAssertEqual(tap.axRefreshAttempts, EventTap.axRefreshMaxAttempts - i - 1)
        }
        XCTAssertEqual(detector.refreshCallCount, EventTap.axRefreshMaxAttempts)

        // Budget exhausted — no further lookups.
        assertConsumed(send(tap, .keyDown, keyDownEvent(9, unicode: "v")))
        XCTAssertEqual(detector.refreshCallCount, EventTap.axRefreshMaxAttempts)
    }

    /// Spotlight is most often opened from a browser or an editor. The refresh
    /// budget used to skip compound/chromium apps entirely, so Cmd+Space while
    /// Safari/Chrome/Notes/TextEdit/Mail was focused never detected Spotlight:
    /// the keystrokes kept going through the CGEvent path, which Spotlight
    /// ignores, and typing there was lost.
    func test_refreshBudget_runsWhenStaleAppIsCompound() {
        detector = StubAppDetector(
            bundleID: "com.apple.Safari",
            refreshResults: ["com.apple.Safari", "com.apple.Spotlight"]
        )
        tap.appDetector = detector
        tap.cachedCompoundApps = ["com.apple.Safari"]
        tap.cachedChromiumApps = ["com.apple.Safari"]

        // Cmd keyDown arms the budget; Space opens Spotlight.
        assertPassed(send(tap, .flagsChanged, keyDownEvent(54, flags: .maskCommand)))
        assertPassed(send(tap, .keyDown, keyDownEvent(49, flags: .maskCommand)))
        XCTAssertEqual(detector.refreshCallCount, 1, "compound apps must still be re-resolved")

        // Next keystroke finds Spotlight and routes into AX mode.
        assertConsumed(send(tap, .keyDown, keyDownEvent(9, unicode: "v")))
        XCTAssertEqual(detector.bundleID, "com.apple.Spotlight")
        XCTAssertEqual(axInjector.fedChars, ["v"])
        XCTAssertTrue(sink.calls.isEmpty, "Spotlight typing must not go through CGEvent")
    }

    /// A switch the workspace never announces must also drop the composing
    /// word: typing "đó" (no space), Cmd+Space, then "w" used to feed the stale
    /// word into the AX injector and Spotlight showed "ớ" instead of "ư".
    func test_refreshBudget_silentSwitchResetsComposingWord() {
        detector = StubAppDetector(
            bundleID: "com.test.editor",
            refreshResults: ["com.test.editor", "com.apple.Spotlight"]
        )
        tap.appDetector = detector

        for (keyCode, ch) in [(Int64(2), "d"), (2, "d"), (31, "o"), (1, "s")] {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode, unicode: ch)))
        }
        XCTAssertEqual(tap._engine.currentOutput(), "đó")
        XCTAssertTrue(tap._engine.isComposing)
        sink.reset()

        // Cmd+Space: the Space keyDown spends one attempt while Spotlight is
        // still opening (AX still reports the editor).
        assertPassed(send(tap, .flagsChanged, keyDownEvent(54, flags: .maskCommand)))
        assertPassed(send(tap, .keyDown, keyDownEvent(49, flags: .maskCommand)))
        assertPassed(send(tap, .keyUp, keyUpEvent(49, flags: .maskCommand)))

        // 'w': the refresh detects Spotlight and must drop "đó" first.
        assertConsumed(send(tap, .keyDown, keyDownEvent(13, unicode: "w")))
        XCTAssertEqual(detector.bundleID, "com.apple.Spotlight")
        XCTAssertFalse(tap._engine.isComposing, "the previous app's word must not leak into Spotlight")
        XCTAssertEqual(tap._engine.currentOutput(), "")
        XCTAssertEqual(axInjector.fedChars, ["w"])
        XCTAssertTrue(sink.calls.isEmpty)
    }

    // MARK: - Custom global hotkey (in-tap detection)

    /// Arms the in-tap custom hotkey the way `applyEngineSettings()` caches
    /// the recorded `HotkeyBinding` (Carbon modifiers → CGEventFlags).
    /// The tap must detect the shortcut itself: Carbon's RegisterEventHotKey
    /// only fires when the frontmost app reports the key unhandled, so in
    /// apps that consume every keyDown (MS Word, Zed, Chromium content) the
    /// registered hotkey never fires.
    private func armCustomHotkey(keyCode: Int64, flags: CGEventFlags) {
        tap.customHotkeyEnabled = true
        tap.customHotkeyKeyCode = keyCode
        tap.customHotkeyFlags = flags
    }

    /// Drains the main queue until the async `triggerToggle()` block has
    /// executed — the marker is enqueued after it, so FIFO order guarantees
    /// the toggle ran (or had its chance to run).
    private func flushToggle() {
        let exp = expectation(description: "triggerToggle block")
        DispatchQueue.main.async { exp.fulfill() }
        wait(for: [exp], timeout: 2)
    }

    func test_customHotkey_keyDownIsConsumedAndToggles() {
        armCustomHotkey(keyCode: 14, flags: [.maskCommand, .maskShift]) // ⌘⇧E

        assertConsumed(send(tap, .keyDown, keyDownEvent(14, flags: [.maskCommand, .maskShift])))
        XCTAssertTrue(sink.calls.isEmpty)
        XCTAssertTrue(tap.inputMethodManager.isVietnamese)

        flushToggle()
        XCTAssertFalse(tap.inputMethodManager.isVietnamese)
    }

    func test_customHotkey_keyUpIsConsumed() {
        armCustomHotkey(keyCode: 14, flags: [.maskCommand, .maskShift])

        // The frontmost app must not see a keyUp for a keyDown it never
        // received — swallow it, and never toggle on release.
        assertConsumed(send(tap, .keyUp, keyUpEvent(14, flags: [.maskCommand, .maskShift])))
        flushToggle()
        XCTAssertTrue(tap.inputMethodManager.isVietnamese)
    }

    func test_customHotkey_releasingModifiersFirstDoesNotTypeTheHeldKey() {
        armCustomHotkey(keyCode: 14, flags: [.maskCommand, .maskShift])
        assertConsumed(send(tap, .keyDown, keyDownEvent(14, flags: [.maskCommand, .maskShift])))
        assertPassed(send(tap, .flagsChanged, keyUpEvent(55)))
        let repeated = keyDownEvent(14, unicode: "e")
        repeated.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        assertConsumed(send(tap, .keyDown, repeated))
        assertConsumed(send(tap, .keyUp, keyUpEvent(14)))
        XCTAssertTrue(sink.calls.isEmpty)
        assertConsumed(send(tap, .keyDown, keyDownEvent(14, unicode: "e")))
        XCTAssertEqual(sink.calls, [.text("e")])
        flushToggle()
        XCTAssertFalse(tap.inputMethodManager.isVietnamese)
    }

    func test_customHotkey_missingModifierPassesThrough() {
        armCustomHotkey(keyCode: 14, flags: [.maskCommand, .maskShift])

        // ⌘E without Shift is not the recorded chord — passes through as a
        // normal app shortcut.
        assertPassed(send(tap, .keyDown, keyDownEvent(14, flags: .maskCommand)))
        flushToggle()
        XCTAssertTrue(tap.inputMethodManager.isVietnamese)
    }

    func test_customHotkey_extraModifierDoesNotFire() {
        armCustomHotkey(keyCode: 14, flags: [.maskCommand, .maskShift])

        // ⌘⇧⌥E has a modifier the binding didn't record — not a match.
        assertPassed(send(tap, .keyDown, keyDownEvent(14, flags: [.maskCommand, .maskShift, .maskAlternate])))
        flushToggle()
        XCTAssertTrue(tap.inputMethodManager.isVietnamese)
    }

    func test_customHotkey_wrongKeyPassesThrough() {
        armCustomHotkey(keyCode: 14, flags: [.maskCommand, .maskShift])

        assertPassed(send(tap, .keyDown, keyDownEvent(15, flags: [.maskCommand, .maskShift])))
        flushToggle()
        XCTAssertTrue(tap.inputMethodManager.isVietnamese)
    }

    func test_customHotkey_disabledPassesThrough() {
        tap.customHotkeyEnabled = false
        tap.customHotkeyKeyCode = 14
        tap.customHotkeyFlags = [.maskCommand, .maskShift]

        assertPassed(send(tap, .keyDown, keyDownEvent(14, flags: [.maskCommand, .maskShift])))
        flushToggle()
        XCTAssertTrue(tap.inputMethodManager.isVietnamese)
    }

    func test_customHotkey_emptyFlagsNeverMatches() {
        // A corrupted/incomplete binding (keyCode set, no modifiers) must
        // never match — otherwise every unmodified press of that key would
        // toggle the language instead of typing.
        tap.customHotkeyEnabled = true
        tap.customHotkeyKeyCode = 14
        tap.customHotkeyFlags = []

        assertConsumed(send(tap, .keyDown, keyDownEvent(14, unicode: "e")))
        XCTAssertEqual(sink.calls, [.text("e")])
        flushToggle()
        XCTAssertTrue(tap.inputMethodManager.isVietnamese)
    }

    func test_customHotkey_worksInEnglishMode() {
        // The whole point of the toggle: it must fire from English mode too
        // (and in frontmost apps that swallow keyDowns, like MS Word — the
        // tap sees the event before any app).
        tap.inputMethodManager.isVietnamese = false
        armCustomHotkey(keyCode: 14, flags: [.maskCommand, .maskShift])

        assertConsumed(send(tap, .keyDown, keyDownEvent(14, flags: [.maskCommand, .maskShift])))
        flushToggle()
        XCTAssertTrue(tap.inputMethodManager.isVietnamese)
    }

    func test_customHotkey_keyCodeZero_stillMatches() {
        // KeyCode 0 is the A key — a real binding (⌘⇧A) must match even
        // though an unset default also reads back 0 from UserDefaults.
        armCustomHotkey(keyCode: 0, flags: [.maskCommand, .maskShift])

        assertConsumed(send(tap, .keyDown, keyDownEvent(0, flags: [.maskCommand, .maskShift])))
        flushToggle()
        XCTAssertFalse(tap.inputMethodManager.isVietnamese)

        // A bare 'a' (no modifiers) is still normal typing.
        sink.reset()
        assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: "a")))
        XCTAssertEqual(sink.calls, [.text("a")])
        flushToggle()
        XCTAssertFalse(tap.inputMethodManager.isVietnamese)
    }

    func test_customHotkey_autoRepeatDoesNotRetoggle() {
        armCustomHotkey(keyCode: 14, flags: [.maskCommand, .maskShift])

        assertConsumed(send(tap, .keyDown, keyDownEvent(14, flags: [.maskCommand, .maskShift])))
        flushToggle()
        XCTAssertFalse(tap.inputMethodManager.isVietnamese)

        // Clear the debounce timestamp so only the auto-repeat check can
        // prevent a second toggle — holding the chord must not flicker the
        // language back and forth.
        tap.lastToggleTime = nil
        // The toggle wrote to UserDefaults, whose didChangeNotification
        // re-runs applyEngineSettings() and resets the cache from the real
        // (unset) defaults — re-arm before the repeat keystroke.
        armCustomHotkey(keyCode: 14, flags: [.maskCommand, .maskShift])
        let repeatEvent = keyDownEvent(14, flags: [.maskCommand, .maskShift])
        repeatEvent.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        assertConsumed(send(tap, .keyDown, repeatEvent))
        flushToggle()
        XCTAssertFalse(tap.inputMethodManager.isVietnamese)
    }

    // MARK: - Modifier-only custom hotkey (chord tap, issue #14)

    /// Arms a modifier-only binding (no key — recorded via the recorder's
    /// Done button). It fires when the recorded modifiers are tapped:
    /// pressed and released with no other key in between.
    private func armChordHotkey(_ flags: CGEventFlags) {
        tap.customHotkeyEnabled = true
        tap.customHotkeyKeyCode = Int64(HotkeyBinding.modifierOnlyKeyCode)
        tap.customHotkeyFlags = flags
    }

    func test_modifierOnlyChord_tapToggles() {
        armChordHotkey([.maskCommand, .maskShift])

        // Press ⌘, then ⇧ — chord complete, armed; nothing consumed.
        assertPassed(send(tap, .flagsChanged, keyDownEvent(55, flags: .maskCommand)))
        XCTAssertFalse(tap.customChordTapArmed)
        assertPassed(send(tap, .flagsChanged, keyDownEvent(56, flags: [.maskCommand, .maskShift])))
        XCTAssertTrue(tap.customChordTapArmed)
        XCTAssertTrue(sink.calls.isEmpty)

        // Partial release keeps the tap armed (release order must not matter).
        assertPassed(send(tap, .flagsChanged, keyDownEvent(56, flags: .maskCommand)))
        XCTAssertTrue(tap.customChordTapArmed)

        // Releasing everything with no key in between fires the toggle.
        assertPassed(send(tap, .flagsChanged, keyDownEvent(55, flags: [])))
        flushToggle()
        XCTAssertFalse(tap.inputMethodManager.isVietnamese)
        XCTAssertFalse(tap.customChordTapArmed)
    }

    func test_modifierOnlyChord_keyDownCancels() {
        armChordHotkey([.maskCommand, .maskShift])

        assertPassed(send(tap, .flagsChanged, keyDownEvent(55, flags: .maskCommand)))
        assertPassed(send(tap, .flagsChanged, keyDownEvent(56, flags: [.maskCommand, .maskShift])))
        XCTAssertTrue(tap.customChordTapArmed)

        // ⌘⇧N is a real app shortcut — the keyDown cancels the pending tap
        // and passes through to the app untouched.
        assertPassed(send(tap, .keyDown, keyDownEvent(45, flags: [.maskCommand, .maskShift])))
        XCTAssertFalse(tap.customChordTapArmed)

        assertPassed(send(tap, .flagsChanged, keyDownEvent(56, flags: .maskCommand)))
        assertPassed(send(tap, .flagsChanged, keyDownEvent(55, flags: [])))
        flushToggle()
        XCTAssertTrue(tap.inputMethodManager.isVietnamese)
    }

    func test_modifierOnlyChord_keyUpAlsoCancels() {
        armChordHotkey([.maskCommand, .maskShift])

        assertPassed(send(tap, .flagsChanged, keyDownEvent(55, flags: .maskCommand)))
        assertPassed(send(tap, .flagsChanged, keyDownEvent(56, flags: [.maskCommand, .maskShift])))

        // A keyUp while the chord is held (e.g. the tail of a fast shortcut)
        // also cancels the pending tap.
        assertPassed(send(tap, .keyUp, keyUpEvent(45, flags: [.maskCommand, .maskShift])))
        XCTAssertFalse(tap.customChordTapArmed)

        assertPassed(send(tap, .flagsChanged, keyDownEvent(56, flags: .maskCommand)))
        assertPassed(send(tap, .flagsChanged, keyDownEvent(55, flags: [])))
        flushToggle()
        XCTAssertTrue(tap.inputMethodManager.isVietnamese)
    }

    func test_modifierOnlyChord_neverConsumesKeyEvents() {
        armChordHotkey([.maskCommand, .maskShift])

        // Modifier-only bindings must never swallow key events — app
        // shortcuts (⌘⇧V) and normal typing keep working.
        assertPassed(send(tap, .keyDown, keyDownEvent(9, flags: [.maskCommand, .maskShift])))
        flushToggle()
        XCTAssertTrue(tap.inputMethodManager.isVietnamese)
    }

    // MARK: - Fn tap toggle

    func test_fnTap_globeKey_consumedAndToggles() {
        tap.fnHotkeyEnabled = true

        // Modern keyboards: Globe/Fn sends keyCode 179 down+up; both are
        // consumed (emoji-picker suppression), the toggle fires on release.
        assertConsumed(send(tap, .keyDown, keyDownEvent(179)))
        XCTAssertTrue(tap.fnIsDown)
        XCTAssertTrue(tap.fnWasTap)

        assertConsumed(send(tap, .keyUp, keyUpEvent(179)))
        flushToggle()
        XCTAssertFalse(tap.inputMethodManager.isVietnamese)
        XCTAssertFalse(tap.fnIsDown)
        XCTAssertFalse(tap.fnWasTap)
    }

    func test_fnTap_flagsChangedPath_togglesOnRelease() {
        tap.fnHotkeyEnabled = true

        // Older keyboards: Fn arrives only as flagsChanged — never consumed.
        assertPassed(send(tap, .flagsChanged, keyDownEvent(179, flags: .maskSecondaryFn)))
        XCTAssertTrue(tap.fnIsDown)
        XCTAssertTrue(tap.fnWasTap)

        assertPassed(send(tap, .flagsChanged, keyDownEvent(54, flags: [])))
        flushToggle()
        XCTAssertFalse(tap.inputMethodManager.isVietnamese)
        XCTAssertFalse(tap.fnIsDown)
    }

    func test_fnTap_realKeyBetweenPressAndRelease_cancelsTap() {
        tap.fnHotkeyEnabled = true

        assertConsumed(send(tap, .keyDown, keyDownEvent(179)))
        // Fn+key combination — the tap is no longer a bare Fn tap.
        assertPassed(send(tap, .keyDown, keyDownEvent(0, flags: .maskSecondaryFn, unicode: "a")))
        assertConsumed(send(tap, .keyUp, keyUpEvent(179)))
        flushToggle()
        XCTAssertTrue(tap.inputMethodManager.isVietnamese, "Fn+key must not toggle")
    }

    /// Fn+trackpad click is not a bare Fn tap. The mouse-down branch disarmed
    /// the modifier chord but left the Fn tap armed, so releasing Fn toggled
    /// the language (and beeped) without the user asking.
    func test_fnTap_mouseDownWhileHeld_cancelsTap() {
        tap.fnHotkeyEnabled = true

        assertConsumed(send(tap, .keyDown, keyDownEvent(179)))
        XCTAssertTrue(tap.fnWasTap)

        assertPassed(send(tap, .leftMouseDown, keyDownEvent(0)))
        XCTAssertFalse(tap.fnIsDown)
        XCTAssertFalse(tap.fnWasTap)

        assertConsumed(send(tap, .keyUp, keyUpEvent(179)))
        flushToggle()
        XCTAssertTrue(tap.inputMethodManager.isVietnamese, "Fn+click must not toggle")
    }

    /// The cancel must not require `fnIsDown`: a stale `fnWasTap` (the Fn
    /// press was seen, its release was lost to a tap disable) used to fire the
    /// toggle on the next key.
    func test_fnTap_keyEventWithStaleTapState_cancelsTap() {
        tap.fnHotkeyEnabled = true
        tap.fnWasTap = true
        tap.fnIsDown = false

        assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: "a")))
        XCTAssertFalse(tap.fnWasTap)
    }

    func test_fnTap_debouncedWithin200ms() {
        tap.fnHotkeyEnabled = true

        // First tap toggles.
        assertConsumed(send(tap, .keyDown, keyDownEvent(179)))
        assertConsumed(send(tap, .keyUp, keyUpEvent(179)))
        flushToggle()
        XCTAssertFalse(tap.inputMethodManager.isVietnamese)

        // The toggle wrote to UserDefaults, whose didChangeNotification
        // re-runs applyEngineSettings() and resets the cached flag from the
        // real (machine-specific) defaults — re-pin before the second tap.
        tap.fnHotkeyEnabled = true

        // A second tap inside the 0.2s debounce window is swallowed (some
        // keyboards deliver both flagsChanged AND keyCode 179 for one press).
        assertConsumed(send(tap, .keyDown, keyDownEvent(179)))
        assertConsumed(send(tap, .keyUp, keyUpEvent(179)))
        flushToggle()
        XCTAssertFalse(tap.inputMethodManager.isVietnamese)
    }

    func test_fnTap_staleFnState_doesNotToggleOnOtherModifiers() {
        // Bug #14 regression: stale fnIsDown + fnWasTap must not fire the
        // toggle when a Cmd/Shift/Option flagsChanged arrives after the tap
        // was disabled (Fn released unseen).
        tap.fnHotkeyEnabled = true
        tap.fnIsDown = true
        tap.fnWasTap = false

        assertPassed(send(tap, .flagsChanged, keyDownEvent(54, flags: .maskCommand)))
        flushToggle()
        XCTAssertTrue(tap.inputMethodManager.isVietnamese)
        XCTAssertFalse(tap.fnIsDown, "non-Fn flagsChanged clears stale Fn state")
    }

    func test_fnTap_disabled_globeKeyPassesThrough() {
        tap.fnHotkeyEnabled = false
        assertPassed(send(tap, .keyDown, keyDownEvent(179)))
        assertPassed(send(tap, .keyUp, keyUpEvent(179)))
        flushToggle()
        XCTAssertTrue(tap.inputMethodManager.isVietnamese)
    }

    // MARK: - English mode

    func test_englishMode_spaceAndBackspacePassThrough() {
        tap.inputMethodManager.isVietnamese = false

        assertPassed(send(tap, .keyDown, keyDownEvent(49)))
        assertPassed(send(tap, .keyDown, keyDownEvent(51)))
        XCTAssertTrue(sink.calls.isEmpty)
    }

    func test_englishMode_breakKeysPassThrough() {
        tap.inputMethodManager.isVietnamese = false

        for keyCode in [Int64(36), 48, 53, 123, 126] {
            assertPassed(send(tap, .keyDown, keyDownEvent(keyCode)))
        }
        XCTAssertTrue(sink.calls.isEmpty)
    }

    func test_englishMode_characterKeyUp_suppressed() {
        tap.inputMethodManager.isVietnamese = false

        assertConsumed(send(tap, .keyDown, keyDownEvent(9, unicode: "v")))
        XCTAssertEqual(sink.calls, [.text("v")])
        sink.reset()

        // The original keyUp is suppressed — the synthetic keyDown already
        // produced the character.
        assertConsumed(send(tap, .keyUp, keyUpEvent(9, unicode: "v")))
        XCTAssertTrue(sink.calls.isEmpty)
    }

    func test_englishMode_nonCharacterKey_passesThrough() {
        tap.inputMethodManager.isVietnamese = false

        // A keyDown whose unicode payload is empty (hardware function keys
        // arrive without characters) is not a character — passes through
        // untouched instead of being re-posted as a string event.
        assertPassed(send(tap, .keyDown, keyDownEvent(96, unicode: "")))
        XCTAssertTrue(sink.calls.isEmpty)
    }

    func test_englishMode_functionKeyGlyph_passesThrough() {
        tap.inputMethodManager.isVietnamese = false

        // Function keys translate to private-use unicode (0xF700–0xF8FF).
        // Re-posting them as string events would strip the keycode and break
        // app shortcuts (F5 refresh) — they must pass through untouched.
        assertPassed(send(tap, .keyDown, keyDownEvent(96, unicode: "\u{F708}")))
        XCTAssertTrue(sink.calls.isEmpty)
    }

    /// English mode must keep the sentence-start machine running: leaving it
    /// untouched kept `isAtSentenceStart` true for the whole English word, so
    /// the first Vietnamese letter typed afterwards was capitalized mid-word
    /// ("hello" in English, then "a" → "A").
    func test_englishMode_updatesSentenceStartState() {
        tap.autoCapitalizeEnabled = true
        tap.isAtSentenceStart = true
        tap.inputMethodManager.isVietnamese = false

        for ch in "hello" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: String(ch))))
        }
        XCTAssertFalse(tap.isAtSentenceStart)

        tap.inputMethodManager.isVietnamese = true
        sink.reset()
        assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: "a")))
        XCTAssertEqual(sink.calls, [.text("a")], "mid-word must not be capitalized")
    }

    /// Auto-capitalize is about the sentence, not the input method.
    func test_englishMode_capitalizesAtSentenceStart() {
        tap.autoCapitalizeEnabled = true
        tap.isAtSentenceStart = true
        tap.inputMethodManager.isVietnamese = false

        assertConsumed(send(tap, .keyDown, keyDownEvent(4, unicode: "h")))
        XCTAssertEqual(sink.calls, [.text("H")])
        XCTAssertFalse(tap.isAtSentenceStart)
    }

    func test_englishMode_enterStartsNewSentence() {
        tap.autoCapitalizeEnabled = true
        tap.isAtSentenceStart = false
        tap.inputMethodManager.isVietnamese = false

        assertPassed(send(tap, .keyDown, keyDownEvent(36)))
        XCTAssertTrue(tap.isAtSentenceStart)
    }

    // MARK: - Non-Latin layout auto-disable

    func test_nonLatinLayout_passesThroughAndResetsEngine() {
        for ch in "vie" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: String(ch))))
        }
        XCTAssertTrue(tap._engine.isComposing)

        tap.autoDisableOnNonLatinLayout = true
        tap.layoutMonitor.isNonLatinLayout = true

        assertPassed(send(tap, .keyDown, keyDownEvent(0, unicode: "a")))
        XCTAssertFalse(tap._engine.isComposing, "layout switch must reset stale composing state")
    }

    func test_latinLayout_stillProcesses() {
        tap.autoDisableOnNonLatinLayout = true
        tap.layoutMonitor.isNonLatinLayout = false

        assertConsumed(send(tap, .keyDown, keyDownEvent(0, unicode: "v")))
        XCTAssertEqual(sink.calls, [.text("v")])
    }

    // MARK: - Excluded-tap state

    func test_updateExcludedTapState_tracksStateWithoutTap() {
        // No real CGEventTap exists in tests — the state flip must not crash.
        detector.bundleID = "com.test.excluded"
        tap.cachedExcludedApps = ["com.test.excluded"]

        XCTAssertFalse(tap.lastExcludedState)
        tap.updateExcludedTapState()
        XCTAssertTrue(tap.lastExcludedState)

        detector.bundleID = "com.test.editor"
        tap.updateExcludedTapState()
        XCTAssertFalse(tap.lastExcludedState)
    }

    func test_sentenceStartMemory_savesAndRestoresPerApp() {
        tap.isAtSentenceStart = false
        tap.sentenceStartMemoryApp = "com.test.editor"

        // Switching to a new app saves the leaving app's state and loads the
        // entering app's remembered state.
        tap.sentenceStartMemory["com.test.other"] = true
        tap.handleSentenceStartAcrossAppSwitch(to: "com.test.other")
        XCTAssertEqual(tap.sentenceStartMemory["com.test.editor"], false)
        XCTAssertTrue(tap.isAtSentenceStart)
        XCTAssertEqual(tap.sentenceStartMemoryApp, "com.test.other")

        // Switching back restores the saved state.
        tap.handleSentenceStartAcrossAppSwitch(to: "com.test.editor")
        XCTAssertFalse(tap.isAtSentenceStart)
    }

    // MARK: - AX mode key-up paths

    func test_axApp_keyUpsRouteCorrectly() {
        detector.bundleID = "com.apple.Spotlight"

        // Character keyUp is suppressed (the synthetic keyDown already
        // produced the character via AX).
        assertConsumed(send(tap, .keyUp, keyUpEvent(9, unicode: "v")))

        // Backspace/space keyUps pass so the OS sees the full key cycle.
        assertPassed(send(tap, .keyUp, keyUpEvent(51)))
        assertPassed(send(tap, .keyUp, keyUpEvent(49)))
        XCTAssertEqual(axInjector.backspaceCount, 0)
        XCTAssertEqual(axInjector.commitCount, 0)
    }

    func test_axApp_nonLatinLayout_passesThrough() {
        detector.bundleID = "com.apple.Spotlight"
        tap.autoDisableOnNonLatinLayout = true
        tap.layoutMonitor.isNonLatinLayout = true

        assertPassed(send(tap, .keyDown, keyDownEvent(9, unicode: "v")))
        XCTAssertTrue(axInjector.fedChars.isEmpty)
    }

    // MARK: - UVie input source active

    /// While the UVie input method is the selected input source, its process
    /// owns the composing word through the text-input protocol: every
    /// keyboard event passes through unconsumed and nothing is injected.
    func test_inputSourceActive_lettersPassThroughUnconsumed() {
        tap.inputSourceActive = true

        for ch in "vieetj" {
            assertPassed(send(tap, .keyDown, keyDownEvent(9, unicode: String(ch))))
        }
        XCTAssertTrue(sink.calls.isEmpty)
        XCTAssertFalse(tap._engine.isComposing)
    }

    /// The language-toggle hotkey is the one event the tap still owns while
    /// the input method is active - the user must be able to flip languages
    /// no matter which input path renders the text.
    func test_inputSourceActive_customHotkeyStillToggles() {
        tap.inputSourceActive = true
        armCustomHotkey(keyCode: 14, flags: [.maskCommand, .maskShift]) // ⌘⇧E

        assertConsumed(send(tap, .keyDown, keyDownEvent(14, flags: [.maskCommand, .maskShift])))
        XCTAssertTrue(sink.calls.isEmpty)
        flushToggle()
        XCTAssertFalse(tap.inputMethodManager.isVietnamese)
    }

    /// Deactivating the UVie input source restores normal synthetic-event
    /// typing - the transition reset drops whatever the IM typed.
    func test_inputSourceActive_deactivateRestoresTyping() {
        tap.inputSourceActive = true
        assertPassed(send(tap, .keyDown, keyDownEvent(9, unicode: "v")))

        tap.inputSourceActive = false
        for (ch, keyCode) in zip("vieetj", [9, 8, 4, 4, 17, 38]) {
            assertConsumed(send(tap, .keyDown, keyDownEvent(Int64(keyCode), unicode: String(ch))))
        }
        XCTAssertFalse(sink.calls.isEmpty, "deactivating must restore injections")
        XCTAssertTrue(tap._engine.isComposing)
    }

    /// A full sentence plus every editing key passes through untouched
    /// while the input method owns typing: letters, backspace, space,
    /// return and arrows produce zero injections and the engine never
    /// starts composing.
    func test_inputSourceActive_fullSentenceAndEditingKeysPassThrough() {
        tap.inputSourceActive = true

        for (ch, keyCode) in zip("vieetj nam ", [9, 8, 4, 4, 17, 38, 49, 45, 0, 38, 49]) {
            assertPassed(send(tap, .keyDown, keyDownEvent(Int64(keyCode), unicode: String(ch))))
        }
        assertPassed(send(tap, .keyDown, keyDownEvent(51))) // backspace
        assertPassed(send(tap, .keyDown, keyDownEvent(36))) // return
        assertPassed(send(tap, .keyDown, keyDownEvent(123))) // left arrow
        XCTAssertTrue(sink.calls.isEmpty)
        XCTAssertFalse(tap._engine.isComposing)
    }

    /// The Fn tap toggle keeps working while the input method owns typing.
    func test_inputSourceActive_fnTapStillToggles() {
        tap.inputSourceActive = true
        tap.fnHotkeyEnabled = true

        assertConsumed(send(tap, .keyDown, keyDownEvent(179)))
        assertConsumed(send(tap, .keyUp, keyUpEvent(179)))
        flushToggle()
        XCTAssertFalse(tap.inputMethodManager.isVietnamese)
    }

    /// Handing over mid-word drops the tap's composition cleanly: the
    /// earlier half-word leaves no state behind for the next word.
    func test_inputSourceActive_handoverMidWord_resetsCleanly() {
        for (ch, keyCode) in zip("vie", [9, 8, 4]) {
            assertConsumed(send(tap, .keyDown, keyDownEvent(Int64(keyCode), unicode: String(ch))))
        }
        XCTAssertTrue(tap._engine.isComposing)

        let priorResets = axInjector.resetCount
        tap.inputSourceActive = true
        XCTAssertFalse(tap._engine.isComposing, "hand-over must drop the composition")
        XCTAssertEqual(tap.editCaretBack, 0)
        XCTAssertGreaterThan(axInjector.resetCount, priorResets)

        tap.inputSourceActive = false
        for (ch, keyCode) in zip("vieetj", [9, 8, 4, 4, 17, 38]) {
            send(tap, .keyDown, keyDownEvent(Int64(keyCode), unicode: String(ch)))
        }
        // No leftover "vie" may leak into the new word's render.
        XCTAssertEqual(tap._engine.currentOutput(), "việt")
        assertPassed(send(tap, .keyDown, keyDownEvent(49, unicode: " ")))
    }

    /// Selecting the input source must not itself change the language or
    /// trip the non-Latin auto-disable: our own input method is Latin.
    func test_inputSourceActive_doesNotChangeLanguageOrTripNonLatin() {
        let wasVietnamese = tap.inputMethodManager.isVietnamese
        tap.inputSourceActive = true
        assertPassed(send(tap, .keyDown, keyDownEvent(9, unicode: "v")))
        XCTAssertEqual(tap.inputMethodManager.isVietnamese, wasVietnamese)
        tap.inputSourceActive = false
        assertConsumed(send(tap, .keyDown, keyDownEvent(9, unicode: "v")))
    }

    // MARK: - v3.1.4 control-gap guard + exact separator undo

    /// A chat app may send the line on Return and clear the field: the
    /// newline the engine counted as a separator may never have landed on
    /// screen. A Backspace into that unconfirmed gap must go native and drop
    /// the ring - not undo a separator that is not there and arm edits on
    /// the sent message.
    func test_enterBackspace_dropsUnconfirmedGap() {
        pinEngineOptions()
        for ch in "chao" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        assertPassed(send(tap, .keyDown, keyDownEvent(36)))
        XCTAssertEqual(tap._engine.trailingGap, 1)
        XCTAssertTrue(tap._engine.trailingGapHasControl)

        assertPassed(send(tap, .keyDown, keyDownEvent(51)))
        XCTAssertEqual(tap._engine.trailingGap, 0, "the ring must be dropped, not shrunk")
        XCTAssertEqual(tap.editCaretBack, 0)

        // A following tone key is a plain fresh keystroke, not an edit on
        // the word the host already sent away.
        sink.reset()
        assertConsumed(send(tap, .keyDown, keyDownEvent(1, unicode: "s")))
        XCTAssertEqual(sink.calls, [.text("s")], "no ghost edit may reach the sent line")
    }

    /// Same unconfirmed gap, Left arrow: stepping left of the newline must
    /// not walk into geometry the app never confirmed.
    func test_enterLeftArrow_dropsUnconfirmedGap() {
        pinEngineOptions()
        for ch in "chao" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        assertPassed(send(tap, .keyDown, keyDownEvent(36)))
        XCTAssertTrue(tap._engine.trailingGapHasControl)

        assertPassed(send(tap, .keyDown, keyDownEvent(123)))
        XCTAssertEqual(tap._engine.trailingGap, 0, "the ring must be dropped")
        XCTAssertEqual(tap.editCaretBack, 0)
    }

    /// Deleting the separator at the END of the gap is an exact undo: the
    /// surviving ',' stays a known separator, so the retro restore rewrites
    /// "this" across it - identical to typing the comma directly.
    func test_separatorDeleteAtGapEnd_exactUndoKeepsCommaKnown() {
        tap.editCommittedEnabled = true
        pinEngineOptions()
        XCTAssertEqual(simulate("this, <is a test "), "this,is a test |")
    }

    /// A plain-space gap has no control separator: the guard must not
    /// change the old behavior - deleting the space lands the caret on the
    /// word end, edit-armed as before.
    func test_spaceGapBackspace_stillArmsPostCommitEdit() {
        tap.editCommittedEnabled = true
        pinEngineOptions()
        for ch in "don" {
            assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
        }
        assertPassed(send(tap, .keyDown, keyDownEvent(49)))
        XCTAssertEqual(tap.editCaretBack, -1)

        assertPassed(send(tap, .keyDown, keyDownEvent(51)))
        XCTAssertEqual(tap._engine.trailingGap, 0)
        XCTAssertEqual(tap.editCaretBack, 0, "the caret sits on the word end, edit-armed")

        sink.reset()
        assertConsumed(send(tap, .keyDown, keyDownEvent(keyCode(for: "j"), unicode: "j")),
                       "the word-end edit must still fire")
        XCTAssertEqual(sink.calls, [.backspaces(2), .text("ọn")])
    }

    /// Right at the field end drifts the tracked caret without moving the
    /// real one; Left then puts the real caret between ',' and ' ', so the
    /// Backspace deletes the comma. The drift must disable the exact
    /// separator undo (which would undo the surviving SPACE and record ','
    /// as known) - the conservative path keeps the comma unknown and no
    /// later restore may re-inject it.
    func test_arrowDriftBackspace_keepsCommaOutOfRestores() {
        tap.editCommittedEnabled = true
        pinEngineOptions()
        let result = simulate("this, }{<}is a test ")
        XCTAssertFalse(result.contains(","), "screen \(result)")
        XCTAssertTrue(result.contains(" "), "the surviving space must stay")
    }

    /// Left-then-Right puts the real caret back at the gap end but sets
    /// caretDrift: the Backspace deletes '.', and which separator died is
    /// uncertain - the ring drops, so the dot's stale code-token state
    /// cannot keep the next word raw ("dduwowcj" must render "được").
    func test_driftedSeparatorDelete_clearsCodeTokenDot() {
        pinEngineOptions()
        XCTAssertEqual(simulate("chaof.{}<, dduwowcj "), "chào, được |")
    }

    // MARK: - Fresh-field backspace-then-tone & RustDesk bypass

    func test_freshField_backspaceThenTone_keepsCaretBackZeroAndAppliesTone() {
        pinEngineOptions()
        XCTAssertEqual(tap.editCaretBack, 0)
        // Type "tieng", backspace 'g' -> "tien", type 's' -> "tiến"
        XCTAssertEqual(simulate("tieng<s "), "tiến |")
        XCTAssertEqual(tap.editCaretBack, -1)
    }

    func test_freshField_tonedWordBackspaceThenRetone_producesCorrectTone() {
        pinEngineOptions()
        XCTAssertEqual(tap.editCaretBack, 0)
        // Type "viets" -> "viét", backspace pops tone 's' -> "viet", type 'j' -> "việt"
        XCTAssertEqual(simulate("viets<j "), "việt |")
        // Type "vieetj" -> "việt", backspace pops tone 'j' -> "viêt", type 's' -> "viết"
        XCTAssertEqual(simulate("vieetj<s "), "viết |")
    }

    func test_rustDesk_bypassesIME_inVietnameseAndEnglishModes() {
        tap.cachedBypassApps = defaultBypassApps
        let bundleIDs = [
            "com.carriez.RustDesk",
            "com.carriez.flutterHbb",
            "com.thinhnnd.rustdesk",
        ]

        for bundleID in bundleIDs {
            detector.bundleID = bundleID
            tap.inputMethodManager.isVietnamese = true

            // Vietnamese mode: keys pass through untouched, no synthetic output
            for ch in "vieetj" {
                assertPassed(send(tap, .keyDown, keyDownEvent(keyCode(for: ch), unicode: String(ch))))
            }
            XCTAssertTrue(sink.calls.isEmpty, "\(bundleID) must bypass IME in Vietnamese mode")
            XCTAssertFalse(tap._engine.isComposing)

            // English mode: keys also pass through untouched
            tap.inputMethodManager.isVietnamese = false
            assertPassed(send(tap, .keyDown, keyDownEvent(9, unicode: "v")))
            assertPassed(send(tap, .keyUp, keyUpEvent(9, unicode: "v")))
            XCTAssertTrue(sink.calls.isEmpty, "\(bundleID) must bypass IME in English mode")
        }
    }

    func test_charPunctRepost_balancesKeyUpViaPassedThroughKeys() {
        pinEngineOptions()
        // Arm in-flight synthetic posts so punctuation takes the repost path
        tap.noteSyntheticPosts(1)
        assertConsumed(send(tap, .keyDown, keyDownEvent(47, unicode: ".")))
        XCTAssertTrue(tap.passedThroughKeys.contains(47))
        assertPassed(send(tap, .keyUp, keyUpEvent(47, unicode: ".")))
        XCTAssertFalse(tap.passedThroughKeys.contains(47))
    }
}
