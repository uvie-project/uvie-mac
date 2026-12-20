import Combine
import SwiftUI
import Sparkle

struct UVieMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        // Onboarding window — only visible when the user hasn't completed
        // setup. Uses a native SwiftUI WindowGroup so macOS handles window
        // activation, focus, and lifecycle correctly (manual NSWindow from
        // an accessory-policy app fails to come to front on macOS 26).
        WindowGroup("UVieMac Setup", id: "onboarding") {
            OnboardingView()
                .background(WindowAccessor { window in
                    // Float above other apps so the user sees onboarding even
                    // if they launched UVieMac from Finder while another app
                    // was focused.
                    window.level = .floating
                })
        }
        .windowResizability(.contentSize)
        .defaultSize(width: 560, height: 520)
        .windowToolbarStyle(.unified(showsTitle: false))
        .defaultPosition(.center)

        Settings {
            SettingsView()
        }
    }
}

extension Notification.Name {
    static let onboardingCompleted = Notification.Name("UVieMacOnboardingCompleted")
}

/// SwiftUI helper to grab the underlying NSWindow so we can set properties
/// not yet exposed by SwiftUI (e.g. `.level` on macOS 13/14).
private struct WindowAccessor: NSViewRepresentable {
    let callback: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in
            guard let view, let window = view.window else { return }
            callback(window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    private var menuBar: MenuBarController?
    /// Lazy: `MemoryManager.init` reads the `smartSwitchKey` enabled flag, and
    /// the factory defaults are only registered in
    /// `applicationDidFinishLaunching`. Building it at `AppDelegate` init read
    /// the key before registration → `isEnabled == false` on a fresh install,
    /// so per-app language memory was dead until the first settings change.
    /// The first access comes from `inputMethodManager` (also lazy) after the
    /// registration ran.
    private lazy var memory = MemoryManager()
    private lazy var inputMethodManager = InputMethodManager(memory: memory)
    private lazy var eventTap = EventTap(inputMethodManager: inputMethodManager)
    private lazy var settingsBroadcaster = SharedSettingsBroadcaster(inputMethodManager: inputMethodManager)
    private let inputSourceMode = InputSourceModeController.shared
    private var sourceObservation: AnyCancellable?
    private var languageObservation: AnyCancellable?
    private let updateChecker = UpdateChecker.shared
    private let hotkeyManager = GlobalHotkeyManager.shared
    private var updaterController: SPUStandardUpdaterController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Sparkle requires a proper .app bundle with Info.plist
        // (CFBundleIdentifier, CFBundleVersion, SUFeedURL). Skip in dev
        // builds where the binary runs from .build/.../debug/ directly.
        if Bundle.main.bundleIdentifier != nil,
           Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") != nil,
           Bundle.main.url(forResource: "SUFeedURL", withExtension: nil) != nil || Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil {
            updaterController = SPUStandardUpdaterController(startingUpdater: true,
                                                             updaterDelegate: UpdateManager.shared,
                                                             userDriverDelegate: nil)
            UpdateManager.shared.register(updaterController!)
        }

        // Register factory defaults - only applied if key has never been set
        registerFactoryDefaults()

        // Optional input-source mode: refresh an outdated installed IM
        // bundle, and run the settings broadcaster only while the feature
        // flag is on (flag changes re-evaluate it below).
        inputSourceMode.refreshInstalledBundleIfNeeded()
        sourceObservation = KeyboardLayoutMonitor.shared.$isUVieInputSourceActive
            .sink { [weak self] selected in self?.inputSourceMode.selectionChanged(selected) }
        languageObservation = NotificationCenter.default.publisher(for: .resetEngineForLanguageSwitch)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.inputMethodManager.isVietnamese else { return }
                self.inputSourceMode.selectIfNeeded()
            }
        settingsBroadcaster.setEnabled(
            UserDefaults.standard.bool(forKey: DefaultsKey.inputSourceModeEnabled)
        )
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.settingsBroadcaster.setEnabled(
                    UserDefaults.standard.bool(forKey: DefaultsKey.inputSourceModeEnabled)
                )
            }
        }

        menuBar = MenuBarController()
        menuBar?.setEventTap(eventTap)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onOnboardingCompleted),
            name: .onboardingCompleted,
            object: nil
        )

        let onboardingDone = UserDefaults.standard.bool(forKey: DefaultsKey.onboardingCompleted)
        if onboardingDone {
            // Hide dock icon — no onboarding to show.
            NSApp.setActivationPolicy(.accessory)
            // The onboarding WindowGroup auto-opens its window on every launch.
            // For returning users, close that stale window (also handled in
            // OnboardingView.onAppear, but we do it here too for robustness).
            DispatchQueue.main.async {
                for window in NSApp.windows where window.title == "UVieMac Setup" {
                    window.close()
                }
            }
            // On macOS 26 (and sometimes 15+), `AXIsProcessTrustedWithOptions`
            // returns a cached value that lags the user's actual grant. Poll
            // briefly so a user who granted permission between launches is
            // picked up without having to reopen the app (Bug #10).
            AccessibilityChecker.pollForAccess(timeout: 10) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if granted {
                        self.eventTap.start()
                    }
                    // If not granted, the onboarding WindowGroup is still
                    // open (it stays visible until the user completes it).
                }
            }
        } else {
            // Onboarding WindowGroup auto-opens on first launch because it's
            // the only window scene. Keep .regular activation policy so the
            // Dock icon appears and the window can be focused.
            NSApp.setActivationPolicy(.regular)
        }

        // Start periodic update checks (every 24h, fires once immediately).
        updateChecker.start()

        // Wire the custom global hotkey to toggle Vietnamese/English.
        hotkeyManager.onTrigger = { [weak self] in
            guard let self else { return }
            self.inputMethodManager.toggle()
            // Sync the menu bar icon immediately — the Combine pipeline
            // updates it asynchronously, which can lag on macOS 15+.
            self.menuBar?.syncFromInputMethod()
            NSSound.beep()
        }
        hotkeyManager.loadFromDefaults()
    }

    @objc private func onOnboardingCompleted() {
        // Switch back to accessory (no Dock icon) now that onboarding is done.
        NSApp.setActivationPolicy(.accessory)
        eventTap.start()
    }
}
