import Cocoa

/// App-side controller for the optional input-source mode: installs,
/// selects and tracks the UVieIM input method's state for Settings.
@MainActor
final class InputSourceModeController: ObservableObject {
    enum State: Equatable {
        /// The mode is off (the synthetic-event path is the only one used).
        case off
        /// Install / select is in progress.
        case installing
        /// The UVie input method is enabled and selected.
        case active
        /// Enabled in UVie, but macOS is using another input source.
        case standby
        /// Install or select failed.
        case failed(String)
        /// No bundled IM exists (e.g. `swift run` without `UVIE_IM_BUNDLE`).
        case unavailable
    }

    static let shared = InputSourceModeController()

    private let installer: InputSourceInstalling
    private let defaults: UserDefaults
    private var pendingEnable: Task<Void, Never>?
    /// Select-retry policy - injectable so tests run without real sleeps.
    var retryCount = 10
    var retryDelayNanoseconds: UInt64 = 300_000_000

    @Published private(set) var state: State = .off
    @Published private(set) var hasInstalledBundle = false

    var canReselect: Bool {
        switch state {
        case .standby, .failed: return true
        default: return false
        }
    }

    init(installer: InputSourceInstalling = SystemInputSourceInstaller(),
         defaults: UserDefaults = .standard) {
        self.installer = installer
        self.defaults = defaults
    }

    /// Toggle the feature from Settings. On: write the flag, install the IM
    /// (fresh or when `needsUpdate`), then retry `enableAndSelect` - TIS
    /// registration is asynchronous and the input source may take a moment
    /// to appear. Off: deselect + disable and write the flag; the installed
    /// bundle stays on disk (`uninstall` is the explicit remove button).
    /// Returns the enable Task so callers/tests can await completion (nil
    /// when disabling - that path is synchronous).
    @discardableResult
    func setEnabled(_ on: Bool) -> Task<Void, Never>? {
        pendingEnable?.cancel()
        pendingEnable = nil
        if on {
            defaults.set(true, forKey: DefaultsKey.inputSourceModeEnabled)
            state = .installing
            let task = Task { await enable() }
            pendingEnable = task
            return task
        }
        installer.deselectAndDisable()
        defaults.set(false, forKey: DefaultsKey.inputSourceModeEnabled)
        state = .off
        return nil
    }

    private func enable() async {
        guard !Task.isCancelled else { return }
        guard installer.bundledAvailable else {
            state = .unavailable
            return
        }
        do {
            if !installer.isInstalled || installer.needsUpdate() {
                try installer.install()
            }
            hasInstalledBundle = true
            for attempt in 0..<retryCount {
                try Task.checkCancellation()
                if installer.enableAndSelect() {
                    state = .active
                    return
                }
                if attempt + 1 < retryCount && retryDelayNanoseconds > 0 {
                    try await Task.sleep(nanoseconds: retryDelayNanoseconds)
                }
            }
            // The bundle is installed - leave the flag on: once the user
            // finishes the selection by hand in System Settings, the event
            // tap hands over automatically.
            state = .failed(
                "Chưa bật được bộ gõ UVie. Hãy thêm \"UVie\" trong System Settings > Keyboard > Input Sources rồi chọn nó."
            )
        } catch is CancellationError {
            // A newer toggle or uninstall owns the state now.
            return
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// The "Gỡ bộ gõ" button: remove the installed bundle and drop the flag.
    func uninstall() {
        pendingEnable?.cancel()
        pendingEnable = nil
        installer.uninstall()
        hasInstalledBundle = false
        defaults.set(false, forKey: DefaultsKey.inputSourceModeEnabled)
        state = .off
    }

    /// A manual source change is intentional. Reflect it without fighting
    /// macOS, and only select UVie again on an explicit user action.
    func selectionChanged(_ selected: Bool) {
        guard defaults.bool(forKey: DefaultsKey.inputSourceModeEnabled) else { return }
        if selected {
            pendingEnable?.cancel()
            pendingEnable = nil
            state = .active
        } else if state == .active {
            state = .standby
        }
    }

    func selectIfNeeded() {
        guard defaults.bool(forKey: DefaultsKey.inputSourceModeEnabled),
              state != .installing else { return }
        if installer.isSelected {
            selectionChanged(true)
            return
        }
        setEnabled(true)
    }

    /// App launch: when the mode is enabled and the app was updated since
    /// the IM was installed, install the new copy. The IM is re-selected
    /// only if it was selected before the update.
    func refreshInstalledBundleIfNeeded() {
        hasInstalledBundle = installer.isInstalled
        guard defaults.bool(forKey: DefaultsKey.inputSourceModeEnabled) else {
            state = .off
            return
        }
        guard installer.needsUpdate() else {
            state = installer.isSelected ? .active : .standby
            return
        }
        let wasSelected = installer.isSelected
        do {
            try installer.install()
            if wasSelected && !installer.enableAndSelect() {
                setEnabled(true)
                return
            }
            state = installer.isSelected ? .active : .standby
        } catch {
            state = .failed(error.localizedDescription)
        }
    }
}
