import Cocoa
import Carbon
import Combine

// MARK: - EventTap

final class EventTap: ObservableObject {
    @Published var isEnabled = true

    var tap: CFMachPort?
    var runLoopSource: CFRunLoopSource?
    /// The runloop that hosts the `CGEventTap` callback. Tracked so `stop()`
    /// can remove the source from the *correct* runloop instead of the caller's
    /// runloop (Bug #8: removing from the wrong runloop is a no-op and leaves
    /// the tap firing into a deallocated `self`, causing occasional crashes).
    var tapRunLoop: CFRunLoop?
    let _engine = EngineBridge()
    var engine: EngineBridge { _engine }
    let eventSource: CGEventSource?

    let inputMethodManager: InputMethodManager
    var appDetector: AppContextDetecting
    /// Test seam: `IsSecureEventInputEnabled()` is system state (true while
    /// the screen is locked or a password field holds focus), so tests
    /// substitute a fixed value instead of depending on the session state.
    var isSecureEventInputEnabled: () -> Bool = IsSecureEventInputEnabled
    var axInjector: AXTextInjecting
    /// Synthetic-event sink — `self` (real CGEvent posting) in production,
    /// a recording stub in tests. `unowned` so the reference to `self` does
    /// not create a retain cycle (a strong one kept `EventTap` alive forever,
    /// so `deinit` and the observer cleanup in it never ran). IUO because
    /// it references `self`, which is only assignable after all stored
    /// properties are initialized.
    unowned var outputSink: SyntheticOutputSink!
    let macroManager = MacroManager.shared
    let layoutMonitor = KeyboardLayoutMonitor.shared

    /// Tag synthetic events so we don't process our own output.
    let syntheticTag: Int64 = 0x55564945 // "UVIE"

    /// Observer token for UserDefaults runtime changes.
    var defaultsObserver: NSObjectProtocol?

    /// Fn-key hotkey state (event-tap callback thread only).
    var fnIsDown = false
    var fnWasTap = false
    var lastToggleTime: Date?

    /// Cached `inputMethodHotkeyEnabled` flag. Avoids a UserDefaults disk read
    /// on every event-tap callback (including flagsChanged for Cmd/Shift/Option),
    /// which on macOS 15 can be slow enough to trigger a tap timeout. Refreshed
    /// in `applyEngineSettings()` when settings change.
    var fnHotkeyEnabled = false

    /// Cached `uppercaseFirstChar` flag. Avoids a UserDefaults read on every
    /// character keystroke (same rationale as `fnHotkeyEnabled`). Refreshed in
    /// `applyEngineSettings()` when settings change.
    var autoCapitalizeEnabled = false

    /// Cached `autoDisableOnNonLatinLayout` flag. Avoids a UserDefaults read
    /// on every keyDown (same rationale as `fnHotkeyEnabled`). Refreshed in
    /// `applyEngineSettings()` when settings change.
    var autoDisableOnNonLatinLayout = false

    /// Cached `editCommittedWords` flag (LabanKey-style post-commit editing:
    /// arrow back onto a committed word and type a tone key to re-render it).
    /// Refreshed in `applyEngineSettings()` when settings change.
    var editCommittedEnabled = true

    /// Cached custom toggle-hotkey binding for in-tap detection. The Carbon
    /// `RegisterEventHotKey` registration in `GlobalHotkeyManager` only fires
    /// when the frontmost app reports the key unhandled — apps with custom
    /// text engines that consume every keyDown (MS Word, Zed, terminals,
    /// Chromium content) swallow it before Carbon sees it, so the shortcut
    /// silently does nothing there. The event tap sees the keyDown before
    /// ANY app, so matching the recorded binding here makes the shortcut
    /// work everywhere. `customHotkeyFlags` is the recorded Carbon modifier
    /// mask converted to `CGEventFlags`; refreshed in `applyEngineSettings()`.
    var customHotkeyEnabled = false
    var customHotkeyKeyCode: Int64 = -1
    var customHotkeyFlags: CGEventFlags = []
    var heldCustomHotkey: Int64?

    /// Modifier-only chord-tap tracking (see `handleCustomHotkey`): true
    /// while the recorded modifiers are held and no other key has been
    /// pressed since the chord completed. The toggle fires when all
    /// modifiers are released with nothing pressed in between. Event-tap
    /// callback state, like `fnIsDown` — reset on app switch, tap
    /// disable/timeout, and mouse down.
    var customChordTapArmed = false

    /// The four chord modifiers compared when matching the custom hotkey.
    /// Hardware padding flags on the event (`.maskNumericPad`,
    /// `.maskSecondaryFn`, CapsLock) are ignored so e.g. an Fn-layer arrow
    /// or a left/right modifier distinction can't break the match.
    static let chordModifierMask: CGEventFlags =
        [.maskCommand, .maskControl, .maskAlternate, .maskShift]

    /// Caret distance (in screen characters) between the insertion point and
    /// the end of the engine's newest committed word. 0 = caret sits exactly
    /// at that word's end (edit-armed); negative = caret is right of it
    /// (normal typing position after a commit space); positive = caret moved
    /// back into earlier text. Tracked in the arrow/backspace/character
    /// handlers; invalidated (reset to 0) wherever the engine is reset.
    var editCaretBack = 0 {
        didSet {
            // A confirmed re-anchor (full reset, or an offset the engine
            // itself reported) ends any arrow drift.
            if editCaretBack == 0 { caretDrift = false }
        }
    }

    /// An arrow key moved the tracked caret since the newest word's gap was
    /// committed - whether the real caret actually moved is unconfirmable
    /// (Right at the end of the field does nothing on screen). While set, a
    /// Backspace delete at what we believe is the end of the gap cannot be
    /// trusted to have removed the last separator, so the exact
    /// `removeLastSeparator` undo is not used.
    var caretDrift = false

    /// Key codes whose keyDown was passed through to the app untouched
    /// (untranslatable glyph, engine-idle empty diff, AX injection declined).
    /// Their keyUps must also pass through — suppressing them would leave the
    /// app with a keyDown it never saw released (unbalanced key cycle).
    /// Entries are removed as the matching keyUp arrives.
    var passedThroughKeys = Set<Int64>()

    /// Cached `KeyboardLayoutMonitor.isUVieInputSourceActive`. While true the
    /// UVie input method owns the composing word, so `handle()` passes every
    /// keyboard event through untouched (the language-toggle hotkey still
    /// runs). Internal-settable so tests can drive the flag without a real
    /// input-source switch.
    var inputSourceActive = false {
        didSet {
            if oldValue != inputSourceActive {
                resetInputSession()
            }
        }
    }
    private var inputSourceActiveCancellable: AnyCancellable?

    /// Number of synthetic keyDown events this tap has posted that have not
    /// come back through it yet. Every post targets `.cgSessionEventTap` - the
    /// same location the tap is head-inserted at - so the tap observes its own
    /// events (the `syntheticTag` check in `handle` proves it) and counts them
    /// down as they return. While the count is non-zero the app has not
    /// applied the newest replace yet, so a key passed through natively would
    /// reach it FIRST and land in the middle of the rewrite: fast typing glued
    /// letters and the Space ended up inside the word ("tieengs " ->
    /// "tiến g"). Such keys are consumed and re-posted behind the queue
    /// instead - see `repostWhileSyntheticPending`.
    var pendingSynthetic = 0

    /// Time of the most recent synthetic post - the safety valve for
    /// `pendingSynthetic`. A post the tap never sees return (dropped event,
    /// busy app, tap disabled mid-flight) must not leave typing stuck on the
    /// re-post path forever.
    var lastSyntheticPostTime: CFAbsoluteTime = 0

    /// How long after the last post an unseen synthetic event is presumed
    /// lost. Well above the dispatch latency of a healthy session, small
    /// enough that a lost event costs at most one keystroke of ordering.
    static let pendingSyntheticTimeout: CFAbsoluteTime = 0.25

    /// Remaining one-shot AX bundleID refresh attempts. Armed (set to
    /// `axRefreshMaxAttempts`) when a potential app-switch trigger is
    /// observed (Cmd/Ctrl/Fn flagsChanged, mouse down). Each keyDown in an
    /// unclassified app spends one attempt on a fresh AX lookup; the counter
    /// clears as soon as the lookup finds a DIFFERENT app.
    ///
    /// A single attempt is NOT enough for Cmd+Space: the Space keyDown itself
    /// spends one while Spotlight is still opening (AX still reports the
    /// previous app), and the panel's AX focus settles only a few hundred ms
    /// later. The old per-keyDown refresh survived that because every
    /// keystroke retried; the budget keeps that retry behavior while capping
    /// the AX cost at N lookups per trigger. Event-tap callback state, like
    /// `fnIsDown`.
    var axRefreshAttempts = 0

    /// AX lookups budgeted per armed trigger — see `axRefreshAttempts`.
    static let axRefreshMaxAttempts = 3

    /// Upper bound on the invisible-raw-key drain in `handleBackspace`: the
    /// engine's raw buffer holds at most one word (24 keystrokes), so this
    /// can never spin on a stuck engine.
    static let maxBackspaceDrain = 24

    /// Timeout (seconds) applied to AX IPC on the event-tap callback. AX
    /// round-trips are synchronous; without a bound, a hung target app stalls
    /// the callback long enough for the system to disable the tap entirely
    /// (all keyboard input appears frozen until the next event re-enables it).
    /// 150ms is generous for a healthy app yet small enough that several
    /// budgeted lookups cannot accumulate into a tap timeout.
    static let axMessagingTimeout: Float = 0.15

    /// Retry state for `start()` (Bug #1, #6, #10). After a fresh login or
    /// onboarding, `AXIsProcessTrustedWithOptions` can return true from a
    /// stale cache while `CGEvent.tapCreate` still fails — the accessibility
    /// grant has not yet propagated to the event-tap subsystem. We retry with
    /// exponential backoff for up to 60s, re-checking trust each attempt,
    /// and stop retrying once the tap is created or the engine is stopped.
    var startRetryWorkItem: DispatchWorkItem?

    /// Periodic tap health check (`checkTapHealth`). The system can disable
    /// the tap without ever delivering the "disabled" event to the callback
    /// (it only arrives with the NEXT event, and never when the mach port
    /// itself died: sleep/wake, an Accessibility re-grant after an update,
    /// a WindowServer hiccup). Typing then silently stopped working until
    /// the app was restarted. The watchdog re-enables or rebuilds the tap.
    var healthTimer: Timer?
    var wakeObserver: NSObjectProtocol?
    static let healthCheckInterval: TimeInterval = 2.0

    /// The input method last pushed to the engine, so a change resets the
    /// composing word (comparing against `InputMethodManager.inputMethod`
    /// never fired: it reads the same UserDefaults key that just changed).
    var lastAppliedInputMethod: InputMethod?
    static let startRetryMaxAttempts = 8
    static let startRetryDelays: [TimeInterval] = [0.5, 1, 1.5, 2, 3, 5, 8, 10]

    /// Auto-capitalize state: track if we're at the start of a sentence
    var isAtSentenceStart = true

    /// Saved `isAtSentenceStart` from before a mouse-down reset. If an app
    /// switch follows the mouse down (clicking on another app's window),
    /// `handleSentenceStartAcrossAppSwitch` restores this value — the click
    /// was an app-switch, not a cursor reposition within the current app, so
    /// the pre-click state belongs to the app being left and must survive.
    /// If no switch follows, the next keyDown discards it and the reset to
    /// `true` stays (safe default for a new text field). Only saved on the
    /// initial mouse down — dragged events fire repeatedly during a drag and
    /// would overwrite the pre-click value with the already-reset `true`.
    var savedIsAtSentenceStart: Bool? = nil

    /// Per-app sentence-start memory: bundleID → `isAtSentenceStart` as it
    /// was when the app lost focus, restored on re-activation. Without this,
    /// the state of the app we are LEAVING bleeds into the app we ENTER
    /// (e.g. typing "ok. " in app B then clicking back to mid-sentence app A
    /// would capitalize A's next letter). Session-scoped, not persisted — a
    /// restart resets to the `true` default, which is safe.
    var sentenceStartMemory: [String: Bool] = [:]

    /// The app whose sentence-start state currently lives in
    /// `isAtSentenceStart`. Initialized in `startTap()` (after
    /// `appDetector.start()` has resolved the focused app) so the FIRST
    /// app switch already saves the initial app's state.
    var sentenceStartMemoryApp: String = ""

    /// App switch detection: prevent ghost characters from previous app
    var engineResetObserver: NSObjectProtocol?
    var appSwitchObserver: NSObjectProtocol?
    /// Observer for language changes made outside `triggerToggle` (menu bar,
    /// popover, Settings, Carbon hotkey). See `observeLanguageSwitch`.
    var languageSwitchObserver: NSObjectProtocol?

    /// Performance logging for keystroke latency (only logs slow / high-event paths).
    /// Backed by `Logger.shared` so concurrent writes are serialized on a
    /// dedicated queue (Bug #8: previous `FileHandle` was written from the
    /// event-tap runloop without locking, which could crash).
    var perfEventCount = 0
    var perfStartTime: CFAbsoluteTime = 0

    /// Cached app classification sets. Reading from UserDefaults on every
    /// event tap callback is expensive (disk-backed store + Set allocation)
    /// and can cause the callback to exceed the system's timeout, leading
    /// to the tap being disabled — which blocks all keyboard input including
    /// copy/paste. Cache the sets and reload only on settings change.
    var cachedExcludedApps: Set<String> = []
    var cachedCompoundApps: Set<String> = []
    var cachedChromiumApps: Set<String> = []
    /// Apps that bypass the IME entirely (system UI + user-added apps that
    /// ignore synthetic events). Cached for the same reason as the sets
    /// above — `shouldBypass` runs on every event.
    var cachedBypassApps: Set<String> = []
    /// Tracks whether the CGEventTap is currently disabled for an excluded app.
    /// Prevents redundant `CGEvent.tapEnable` calls on every app switch.
    var lastExcludedState = false

    /// Cached result of `isFocusedFieldWebContent()`. The focused field only
    /// changes on mouse down, app switch, or cursor-movement keys — all of
    /// which already reset the engine and call `invalidateWebContentCache()`.
    /// This avoids a ~5ms AX parent-chain walk on every compound backspace.
    var cachedIsWebContent: Bool? = nil

    /// Reusable UTF-16 scratch buffer for `characterFromCGEvent`. The tap
    /// callback runs on the main runloop only (see `startTap`), so a single
    /// buffer is safe — avoids a heap alloc per keystroke.
    var charBuffer = [UniChar](repeating: 0, count: 4)

    init(inputMethodManager: InputMethodManager) {
        self.inputMethodManager = inputMethodManager
        eventSource = CGEventSource(stateID: .privateState)
        appDetector = AppContextDetector()
        axInjector = AXTextInjector(engine: _engine)
        // All stored properties are initialized — `self` is now capturable.
        outputSink = self
        applyEngineSettings()
        reloadAppCaches()
        observeSettingsChanges()
        observeEngineResetNotification()
        observeAppSwitch()
        observeLanguageSwitch()
        inputSourceActive = layoutMonitor.isUVieInputSourceActive
        inputSourceActiveCancellable = layoutMonitor.$isUVieInputSourceActive
            .sink { [weak self] active in
                self?.inputSourceActive = active
            }
    }

    deinit {
        stop()
        appDetector.stop()
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
        }
        if let engineResetObserver {
            NotificationCenter.default.removeObserver(engineResetObserver)
        }
        if let languageSwitchObserver {
            NotificationCenter.default.removeObserver(languageSwitchObserver)
        }
        if let appSwitchObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(appSwitchObserver)
        }
    }

    // MARK: - Lifecycle

    func start() {
        guard tap == nil else { return }
        // Cancel any pending retry before a fresh attempt.
        startRetryWorkItem?.cancel()
        startRetryWorkItem = nil

        guard AccessibilityChecker.isTrusted else {
            Logger.shared.warn("EventTap.start: Accessibility not granted, scheduling retry")
            scheduleStartRetry(attempt: 0)
            return
        }

        appDetector.start()
        Logger.shared.info("EventTap.start: creating CGEventTap")
        startTap()
    }

    /// Attempts to create the `CGEventTap`. On failure, schedules a retry with
    /// exponential backoff. Called from `start()` and from the retry path.
    private func startTap() {
        guard tap == nil else { return }

        let callback: CGEventTapCallBack = { proxy, type, event, refcon in
            guard let refcon else { return .passUnretained(event) }
            let myself = Unmanaged<EventTap>.fromOpaque(refcon).takeUnretainedValue()
            guard let output = myself.handle(proxy: proxy, type: type, event: event) else { return nil }
            // Quartz already owns the incoming event. Only a replacement
            // transfers a new reference to the caller.
            return output === event ? .passUnretained(event) : .passRetained(output)
        }

        let eventMask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.leftMouseDragged.rawValue) |
            (1 << CGEventType.rightMouseDragged.rawValue) |
            (1 << CGEventType.otherMouseDown.rawValue)

        guard let newTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            Logger.shared.error("EventTap.startTap: CGEvent.tapCreate returned nil — accessibility grant may not be active yet, scheduling retry")
            scheduleStartRetry(attempt: 0)
            return
        }

        self.tap = newTap
        // `appDetector.start()` has resolved the focused app by now (both
        // call paths — start() and the retry — run it before startTap()).
        // Seed the per-app sentence-start memory so the FIRST app switch
        // already saves the initial app's state.
        sentenceStartMemoryApp = appDetector.bundleID
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, newTap, 0)
        self.runLoopSource = source
        // Add the source to the MAIN runloop (same as the original design).
        // The CGEventTap callback fires on the runloop that owns the source;
        // keeping it on main avoids thread-safety issues with AppKit state
        // accessed inside `handle()` (NSApp, NSEvent, AXUIElement, etc.).
        // The main runloop is already driven by NSApplication.run(), so no
        // background CFRunLoopRun() is needed.
        let mainRunLoop = CFRunLoopGetMain()
        CFRunLoopAddSource(mainRunLoop, source, .commonModes)
        self.tapRunLoop = mainRunLoop
        CGEvent.tapEnable(tap: newTap, enable: true)
        // Absorb the one-time keycode-post drop a freshly-rebuilt binary can
        // hit (first synthetic backspace after launch was swallowed —
        // "việt" typed fast became "vieệt"). See warmUpSyntheticKeycodePath.
        warmUpSyntheticKeycodePath()

        // Success — clear any pending retry and notify the host.
        startRetryWorkItem?.cancel()
        startRetryWorkItem = nil
        startHealthCheck()
        Logger.shared.info("EventTap: tap created successfully")
        NotificationCenter.default.post(name: .eventTapDidStart, object: nil)
    }

    /// Schedule a `start()` retry after `delay`. Re-checks accessibility trust
    /// before each attempt so a user granting permission mid-retry is picked up.
    private func scheduleStartRetry(attempt: Int) {
        guard attempt < Self.startRetryMaxAttempts else {
            Logger.shared.error("EventTap: gave up after \(Self.startRetryMaxAttempts) retry attempts — user must restart UVieMac after granting Accessibility")
            NotificationCenter.default.post(name: .eventTapStartFailed, object: nil)
            return
        }
        let delay = Self.startRetryDelays[min(attempt, Self.startRetryDelays.count - 1)]
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.tap == nil else { return }
            guard AccessibilityChecker.isTrusted else {
                Logger.shared.warn("EventTap: still not trusted on retry #\(attempt + 1)")
                self.scheduleStartRetry(attempt: attempt + 1)
                return
            }
            Logger.shared.info("EventTap: retry #\(attempt + 1) creating tap")
            // Start the app detector on the retry path too — start() skips it
            // when accessibility isn't granted, so without this the bundleID
            // stays empty forever and app classification never works.
            self.appDetector.start()
            self.startTap()
        }
        startRetryWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    func stop() {
        startRetryWorkItem?.cancel()
        startRetryWorkItem = nil
        stopHealthCheck()
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let runLoopSource, let tapRunLoop {
            CFRunLoopRemoveSource(tapRunLoop, runLoopSource, .commonModes)
        }
        tap = nil
        runLoopSource = nil
        tapRunLoop = nil
        // Events posted by the tap can no longer be observed coming back, so
        // the in-flight count can never drain. Drop it rather than waiting for
        // the safety valve after a restart.
        pendingSynthetic = 0
        appDetector.stop()
        Logger.shared.info("EventTap.stop: tap released")
    }

    // MARK: - Tap health

    private func startHealthCheck() {
        stopHealthCheck()
        let timer = Timer(timeInterval: Self.healthCheckInterval, repeats: true) { [weak self] _ in
            self?.checkTapHealth()
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        healthTimer = timer
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.checkTapHealth()
        }
    }

    private func stopHealthCheck() {
        healthTimer?.invalidate()
        healthTimer = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        wakeObserver = nil
    }

    /// Re-enable a tap the system disabled behind our back, or rebuild one
    /// whose mach port died. Cheap (two flag reads) — runs every 2 s.
    /// Internal so tests could drive it; a no-op without a real tap.
    func checkTapHealth() {
        guard let tap else { return }
        if !CFMachPortIsValid(tap) {
            Logger.shared.warn("EventTap: mach port invalid, rebuilding the tap")
            stop()
            resetAfterTapInterruption()
            start()
            return
        }
        // The excluded-app flag can be stale (set by a keyDown's AX refresh,
        // never cleared because no activation followed): trust the current
        // app, not the flag.
        let excluded = cachedExcludedApps.contains(appDetector.bundleID)
        if !excluded, !CGEvent.tapIsEnabled(tap: tap) {
            Logger.shared.warn("EventTap: tap found disabled by the watchdog, re-enabling")
            lastExcludedState = false
            CGEvent.tapEnable(tap: tap, enable: true)
            resetAfterTapInterruption()
        }
    }

    /// A disabled tap can miss both modifier releases and synthetic echoes.
    /// The callback and the watchdog must recover even if the port is gone.
    func resetAfterTapInterruption() {
        resetInputSession()
        pendingSynthetic = 0
        heldCustomHotkey = nil
        fnIsDown = false
        fnWasTap = false
        customChordTapArmed = false
    }

    // MARK: - Helpers

    func getCurrentText() -> String {
        // Macro matching must consider the full on-screen text: the V-C-V
        // auto-committed prefix (diff_committed) plus the current composing
        // portion. Using currentOutput() alone misses the committed prefix,
        // so a macro typed across a V-C-V split (e.g. "neebo" → "nê" + "bo")
        // would only match against "bo" instead of "nêbo".
        let committed = _engine.committedText()
        let composing = _engine.currentOutput()
        return committed + composing
    }

    // MARK: - Performance Logging

    func perfBegin() {
        perfStartTime = CFAbsoluteTimeGetCurrent()
        perfEventCount = 0
    }

    func perfNoteEvent(_ count: Int = 1) {
        perfEventCount += count
    }

    func perfEnd(_ label: String, keyCode: Int64, app: String) {
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - perfStartTime) * 1000
        // Log anything that takes >5ms or posts >4 synthetic events (normal path is 1 event).
        guard elapsedMs > 5.0 || perfEventCount > 4 else { return }
        Logger.shared.debug(String(
            format: "[perf %.3f ms] %@ keyCode=%lld events=%d app=%@",
            elapsedMs, label, keyCode, perfEventCount, app
        ))
    }

    // MARK: - Settings

    /// Read all engine-relevant settings from UserDefaults and push to the
    /// shared engine. Called on init and whenever defaults change at runtime.
    func applyEngineSettings() {
        let defaults = UserDefaults.standard
        let method = defaults.string(forKey: DefaultsKey.inputMethod) ?? "telex"
        let newMethod = InputMethod(rawValue: method) ?? .telex
        // Reset the engine when the input method changes — stale composing
        // state from the old method (e.g. Telex tone keys 's','f','r') would
        // be misinterpreted in the new method (VNI digits '1','2','3'),
        // producing ghost characters or wrong output.
        if let last = lastAppliedInputMethod, newMethod != last {
            _engine.reset()
            editCaretBack = 0
        }
        lastAppliedInputMethod = newMethod
        EngineSettings.apply(to: _engine, defaults: defaults)
        // Cache the post-commit-editing flag too — read on the character-key
        // hot path from the event-tap callback.
        editCommittedEnabled = defaults.object(forKey: DefaultsKey.editCommittedWords) == nil
            || defaults.bool(forKey: DefaultsKey.editCommittedWords)
        // Cache the Fn hotkey flag so handleHotkey() doesn't read UserDefaults
        // on every event-tap callback (flagsChanged for any modifier key).
        fnHotkeyEnabled = defaults.bool(forKey: DefaultsKey.inputMethodHotkeyEnabled)
        // Cache the custom global hotkey for in-tap detection — see the
        // comment on `customHotkeyKeyCode` for why the Carbon registration
        // alone is unreliable.
        customHotkeyEnabled = defaults.bool(forKey: DefaultsKey.customToggleEnabled)
        customHotkeyKeyCode = Int64(defaults.integer(forKey: DefaultsKey.customToggleKeyCode))
        let carbonMods = defaults.integer(forKey: DefaultsKey.customToggleModifiers)
        var chord: CGEventFlags = []
        if carbonMods & cmdKey != 0     { chord.insert(.maskCommand) }
        if carbonMods & shiftKey != 0   { chord.insert(.maskShift) }
        if carbonMods & optionKey != 0  { chord.insert(.maskAlternate) }
        if carbonMods & controlKey != 0 { chord.insert(.maskControl) }
        customHotkeyFlags = chord
        // Cache the auto-capitalize + non-Latin-layout flags too — both are
        // read on every keystroke from the event-tap callback (same rationale
        // as `fnHotkeyEnabled` above).
        autoCapitalizeEnabled = defaults.bool(forKey: DefaultsKey.uppercaseFirstChar)
        autoDisableOnNonLatinLayout = defaults.bool(forKey: DefaultsKey.autoDisableOnNonLatinLayout)
        // Reload app classification caches too — user may have added/removed
        // excluded or compound apps in Settings.
        reloadAppCaches()
    }

    /// IMK or native input may have changed the text while the tap was idle.
    private func resetInputSession() {
        _engine.reset()
        axInjector.reset()
        editCaretBack = 0
        invalidateWebContentCache()
        passedThroughKeys.removeAll()
    }

    /// Reload cached app classification sets from UserDefaults. Called on
    /// init and whenever settings change. Avoids per-event UserDefaults
    /// reads that can cause event tap timeouts.
    private func reloadAppCaches() {
        cachedExcludedApps = getExcludedApps()
        cachedCompoundApps = getCompoundApps()
        cachedChromiumApps = getChromiumBrowsers()
        cachedBypassApps = getBypassApps()
    }

    /// Observe runtime setting changes so toggling Quick Telex, Modern
    /// Orthography, etc. in Settings takes effect without restart.
    private func observeSettingsChanges() {
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.applyEngineSettings()
        }
    }

    /// Observe app switches directly (NSWorkspace notification) to update
    /// the excluded tap state before any events arrive. This is separate
    /// from `observeEngineResetNotification` because the Combine sink order
    /// between AppContextDetector and InputMethodManager is not guaranteed
    /// — appDetector.bundleID could be stale when the reset notification fires.
    private func observeAppSwitch() {
        appSwitchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                          as? NSRunningApplication else { return }
            self.appDetector.updateBundleID(app)
            self.handleSentenceStartAcrossAppSwitch(to: app.bundleIdentifier ?? "")
            // Reset Fn tracking on app switch — if the user released Fn while
            // the tap was disabled (excluded app), fnIsDown would be stale.
            self.fnIsDown = false
            self.fnWasTap = false
            // Same for the modifier-only chord tap.
            self.customChordTapArmed = false
            self.heldCustomHotkey = nil
            // Key cycles tracked for the app we just left are over — their
            // keyUps belong to another window (or will never arrive).
            self.passedThroughKeys.removeAll()
            // Focus moved to a different app — the web-content cache is stale.
            self.invalidateWebContentCache()
            self.updateExcludedTapState()
        }
    }

    /// Undo a click-initiated mouse-down reset: if a mouse down recently
    /// saved the sentence-start state, restore it. The click was an
    /// app-switch, not a cursor reposition within the current app, so the
    /// pre-click state belongs to the app being left. Called from
    /// `handleSentenceStartAcrossAppSwitch` before the per-app memory swap.
    func restoreSentenceStartAfterAppSwitch() {
        if let saved = savedIsAtSentenceStart {
            isAtSentenceStart = saved
            savedIsAtSentenceStart = nil
        }
    }

    /// Swap the sentence-start state across an app activation. After
    /// restoring any click-saved state (so it reflects the LEAVING app's
    /// pre-click value), save it under the leaving app's bundleID and load
    /// the entering app's state from memory. An app with no memory yet keeps
    /// the current state — matching the previous persist-across-switch
    /// behavior for first visits.
    func handleSentenceStartAcrossAppSwitch(to newBundleID: String) {
        restoreSentenceStartAfterAppSwitch()
        let oldApp = sentenceStartMemoryApp
        if oldApp != newBundleID {
            if !oldApp.isEmpty {
                sentenceStartMemory[oldApp] = isAtSentenceStart
            }
            if let remembered = sentenceStartMemory[newBundleID] {
                isAtSentenceStart = remembered
            }
        }
        sentenceStartMemoryApp = newBundleID
    }

    private func observeEngineResetNotification() {
        engineResetObserver = NotificationCenter.default.addObserver(
            forName: .resetEngineAfterAppSwitch,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            // Reset engine to clear ghost characters from previous app
            self._engine.reset()
            // Focus moved to another app: the AX field cache belongs to the
            // field we left, so the next AX write must not append to it.
            self.axInjector.reset()
            self.editCaretBack = 0
            // Focus moved — the web-content cache is stale.
            self.invalidateWebContentCache()
            // Reset Fn tracking — Fn may have been released while the tap was
            // disabled for an excluded app, leaving fnIsDown stale.
            self.fnIsDown = false
            self.fnWasTap = false
            // Same for the modifier-only chord tap.
            self.customChordTapArmed = false
            self.heldCustomHotkey = nil
            // Do NOT reset isAtSentenceStart here — it should only be set
            // by sentence delimiters (. ! ?), Enter key, or app launch.
            // Resetting on every app switch causes wrong capitalization
            // when switching back to an app mid-sentence.
            self.updateExcludedTapState()
        }
    }

    /// Observe language-mode changes made outside `triggerToggle`: the menu
    /// bar / popover toggle, the Settings master toggle, and the Carbon global
    /// hotkey all flip `InputMethodManager.isVietnamese` directly. Those paths
    /// used to leave the composing word live, so the first keystroke in the
    /// new language applied a diff computed against the old one (ghost text).
    /// Only the engine/caret state is dropped: sentence-start memory belongs
    /// to the language, not the composition.
    private func observeLanguageSwitch() {
        languageSwitchObserver = NotificationCenter.default.addObserver(
            forName: .resetEngineForLanguageSwitch,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self._engine.reset()
            self.editCaretBack = 0
            self.invalidateWebContentCache()
        }
    }

    /// Toggle the CGEventTap on/off based on whether the current frontmost
    /// app is in the excluded list. When excluded, the tap is disabled
    /// entirely so events flow through natively (no interception overhead,
    /// no timeout risk). Re-enables when switching back to a normal app.
    /// Internal so tests can drive the state flip without a real tap.
    func updateExcludedTapState() {
        let bundleID = appDetector.bundleID
        let excluded = cachedExcludedApps.contains(bundleID)
        if excluded != lastExcludedState {
            lastExcludedState = excluded
            // The tap is disabled/re-enabled here, so any key cycle still
            // marked as passed-through was interrupted: forget it rather than
            // letting a stale entry suppress a later key's keyUp.
            passedThroughKeys.removeAll()
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: !excluded)
                Logger.shared.info("EventTap: \(excluded ? "disabled" : "enabled") for app \(bundleID)")
            }
        }
    }

    // MARK: - App classification helpers

    let breakKeyCodes: Set<Int64> = [
        36,  48,  53,  116, 121, 123, 124, 125, 126, 115, 119, 114, 117, 76,
    ]

    func isBreakKey(_ keyCode: Int64) -> Bool {
        breakKeyCodes.contains(keyCode)
    }

    /// Arrow key codes: left=123, right=124, down=125, up=126.
    /// These move the cursor within text, so the engine must reset (not commit)
    /// to avoid applying stale composing state at the new cursor position.
    func isArrowKey(_ keyCode: Int64) -> Bool {
        keyCode == 123 || keyCode == 124 || keyCode == 125 || keyCode == 126
    }

    /// Cursor-movement key codes: arrows plus Home(115), End(119),
    /// PageUp(116), PageDown(121). With a movement modifier (Cmd/Ctrl/Option/
    /// Fn) these jump the cursor to a position the diff engine cannot track,
    /// so the engine must reset to avoid ghost characters at the new cursor.
    func isCursorMovementKey(_ keyCode: Int64) -> Bool {
        isArrowKey(keyCode)
            || keyCode == 115
            || keyCode == 119
            || keyCode == 116
            || keyCode == 121
    }

    /// Detects whether the currently focused AX text field is web content
    /// (e.g. a Google Docs `contenteditable` div) vs a native UI text field
    /// (e.g. the Chromium omnibox/address bar).
    ///
    /// Chromium exposes web content under an `AXWebArea` role. The omnibox is
    /// a native `AXTextField` whose parent chain contains no `AXWebArea`.
    /// Synthetic Shift+Left selection works in native fields but NOT in web
    /// contenteditable (the selection isn't established, so `postText` appends
    /// instead of replacing). This distinction lets us pick the right
    /// backspace strategy per field within the same Chromium browser.
    ///
    /// Result is cached in `cachedIsWebContent` and invalidated by
    /// `invalidateWebContentCache()` on focus-changing events.
    func isFocusedFieldWebContent() -> Bool {
        if let cached = cachedIsWebContent {
            return cached
        }
        let result = computeIsFocusedFieldWebContent()
        cachedIsWebContent = result
        return result
    }

    /// Clear the cached web-content flag. Called on mouse down, app switch,
    /// cursor-movement keys, and engine reset — all events that can move the
    /// focus to a different field.
    func invalidateWebContentCache() {
        cachedIsWebContent = nil
    }

    /// Walk the focused element's parent chain (up to 8 levels) looking for
    /// an `AXWebArea` role. Returns `false` if AX is unavailable or the
    /// focused element can't be resolved (safe default — native field path
    /// uses selection-based backspace which is the less destructive option).
    private func computeIsFocusedFieldWebContent() -> Bool {
        let systemWide = AXUIElementCreateSystemWide()
        // Bound every AX round-trip on the event-tap callback: a hung target
        // app would otherwise stall the tap past the system timeout and get
        // it disabled — freezing all typing.
        AXUIElementSetMessagingTimeout(systemWide, EventTap.axMessagingTimeout)
        var focused: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedUIElementAttribute as CFString,
            &focused
        )
        guard result == .success, let focused = focused else { return false }
        // AXUIElement is a CoreFoundation type — `as?` is treated as always
        // succeeding by the compiler, so verify the actual CFTypeID before
        // treating `focused` as an AXUIElement. A mismatch (e.g. a CFString
        // returned for a broken AX hierarchy) would otherwise crash the
        // event-tap callback.
        guard CFGetTypeID(focused) == AXUIElementGetTypeID() else { return false }
        var element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, EventTap.axMessagingTimeout)

        for _ in 0..<64 {
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
            if let roleStr = role as? String {
                if roleStr == "AXWebArea" {
                    return true
                }
                if roleStr == "AXWindow" || roleStr == "AXApplication" {
                    return false
                }
            }
            // Walk up to parent.
            var parent: CFTypeRef?
            let parentResult = AXUIElementCopyAttributeValue(
                element,
                kAXParentAttribute as CFString,
                &parent
            )
            guard parentResult == .success, let parent = parent,
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else {
                return false
            }
            element = parent as! AXUIElement
            AXUIElementSetMessagingTimeout(element, EventTap.axMessagingTimeout)
        }
        return false
    }

    var isCompoundApp: Bool {
        cachedCompoundApps.contains(appDetector.bundleID)
    }

    var isChromium: Bool {
        cachedChromiumApps.contains(appDetector.bundleID)
    }

    var isExcludedApp: Bool {
        cachedExcludedApps.contains(appDetector.bundleID)
    }

    var isAXApp: Bool {
        axApps.contains(appDetector.bundleID)
    }

    var isTerminalApp: Bool {
        AppDefaults.terminalApps.contains(appDetector.bundleID)
    }

    var shouldBypass: Bool {
        cachedBypassApps.contains(appDetector.bundleID)
    }
}
