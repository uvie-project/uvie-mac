import Foundation

/// Shared default app lists used by both EventTap (engine runtime) and
/// AppsPane (Settings UI). Keeping them in one place prevents drift between
/// what the engine actually uses and what the UI displays/resets to.
enum AppDefaults {
    /// Apps that need the empty-character sentinel before backspace to
    /// invalidate their autocomplete dropdown (Safari, Notes, TextEdit, Mail,
    /// iWork, and all Chromium browsers whose omnibox swallows synthetic
    /// backspaces).
    static let compoundApps: Set<String> = [
        "com.apple.Safari",
        "com.apple.Notes",
        "com.apple.TextEdit",
        "com.apple.mail",
        "com.apple.iWork",
        // Chromium browsers
        "com.google.Chrome",
        "org.chromium.Chromium",
        "com.brave.Browser",
        "com.microsoft.edgemac",
        "com.vivaldi.Vivaldi",
        "company.thebrowser.Browser", // Arc
        "ai.perplexity.comet", // Comet
        "com.openai.atlas", // ChatGPT Atlas
        "com.browseros.BrowserOS", // BrowserOS
    ]

    /// Chromium-based browsers that need Shift+Left selection + overwrite
    /// (instead of plain backspace) when replacing text, to avoid duplicate
    /// characters in the omnibox.
    static let chromiumBrowsers: Set<String> = [
        "com.google.Chrome",
        "org.chromium.Chromium",
        "com.brave.Browser",
        "com.microsoft.edgemac",
        "com.vivaldi.Vivaldi",
        "company.thebrowser.Browser", // Arc
        "ai.perplexity.comet", // Comet
        "com.openai.atlas", // ChatGPT Atlas
        "com.browseros.BrowserOS", // BrowserOS
    ]

    /// Apps that bypass IME entirely (system UI, lock screen, etc.).
    /// The iOS Simulator is included because it does not forward synthetic
    /// CGEvents (posted at `.cgSessionEventTap`) to the guest OS — it uses
    /// its own keyboard routing via simctl/HID. Without bypass, UVieMac
    /// intercepts keystrokes, consumes the original keyDown, and posts a
    /// synthetic replacement that the Simulator host receives but never
    /// delivers to the simulated device, making typing impossible.
    /// RustDesk (`com.carriez.RustDesk`), Flutter macOS Runner
    /// (`com.carriez.flutterHbb`), and RustDesk Gold (`com.thinhnnd.rustdesk`)
    /// forward physical hardware keyCodes and keyUp events to remote sessions
    /// and drop or mangle `virtualKey: 0` synthetic Unicode events, causing
    /// swallowed characters.
    static let bypassApps: Set<String> = [
        "com.apple.loginwindow",
        "com.apple.securityagent",
        "com.apple.ScreenSaver.Engine",
        "com.apple.systemuiserver",
        "com.apple.iphonesimulator",
        "com.carriez.RustDesk",
        "com.carriez.flutterHbb",
        "com.thinhnnd.rustdesk",
    ]

    /// Apps that need Accessibility text injection instead of CGEventTap.
    ///
    /// Spotlight accepts synthetic unicode-string events but ignores synthetic
    /// keycode events (backspace), so the CGEvent path appended the transform
    /// output without deleting the old character ("ows" → "oớ"). The AX path
    /// rewrites the field value instead.
    ///
    /// macOS 26 (Tahoe) moved the Spotlight panel into `com.apple.campo` (the
    /// Apple Intelligence / Siri host); `com.apple.Spotlight` no longer appears
    /// as the focused application, so both are listed. Verified from the AX
    /// refresh log: Cmd+Space reports `com.apple.campo` as the focused app.
    static let axApps: Set<String> = [
        "com.apple.Spotlight",
        "com.apple.campo",
    ]

    /// Terminal emulators. Keys there drive programs, not a text field:
    /// Escape leaves vim's insert mode, so it must always reach the app (the
    /// "Escape restores the raw keys" feature consumed it and vim stayed in
    /// insert mode), and Shift+Left selection does not exist (they already
    /// take plain backspaces since none is a compound app).
    static let terminalApps: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty",
        "org.alacritty",
        "io.alacritty",
        "com.github.wez.wezterm",
        "dev.warp.Warp-Stable",
        "dev.warp.Warp",
        "co.zeit.hyper",
        "org.tabby",
        "com.raphaelamorim.rio",
    ]
}
