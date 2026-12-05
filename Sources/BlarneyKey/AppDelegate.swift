import AppKit
import Combine
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = Store.shared
    private let dictation = DictationController()
    private let hotKey = HotKeyMonitor()
    private let pill = PillWindow()
    private let sendPill = SendPill()

    private let permissions = Permissions.shared
    private var statusItem: NSStatusItem!
    private var window: NSWindow?
    private var cancellables = Set<AnyCancellable>()
    private let escapeTap = EscapeTap()
    private let pasteLastShortcut = GlobalShortcut()

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        setIcon("waveform")
        buildMenu()

        dictation.requestMicrophoneAccess()
        // The user can switch the login item off in System Settings without telling us,
        // so trust macOS over our own stored flag.
        if store.settings.launchAtLogin != LoginItem.isEnabled {
            store.settings.launchAtLogin = LoginItem.isEnabled
            store.save()
        }
        wireHotKey()
        observeState()
        observeSend()
        observeAppearance()

        // A revoked grant looks identical to a first run, and both leave the app unable
        // to type, so both open the window where the banner explains it.
        permissions.$hasAccessibility
            .receive(on: RunLoop.main)
            .sink { [weak self] granted in
                self?.buildMenu()
                if !granted { self?.setIcon("exclamationmark.triangle.fill", tint: .systemOrange) }
            }
            .store(in: &cancellables)

        if !permissions.hasAccessibility {
            permissions.request()
        }

        // A double-click from Finder, Applications or Spotlight should open the window.
        // A quiet launch as a login item should not — it just lives in the menu bar.
        // macOS sets launchIsDefaultLaunchKey to false only for the login-item case.
        let launchedByUser = (notification.userInfo?["NSApplicationLaunchIsDefaultLaunchKey"] as? Bool) ?? true
        if launchedByUser || !permissions.hasAccessibility {
            openWindow()
        }
    }

    // While the app is already running, double-clicking it in Finder or clicking it in
    // the Dock just re-activates this instance — bring the window back up instead of
    // leaving the user to hunt for the menu-bar icon.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        openWindow()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotKey.stop()
        SendRunner.shared.cancel()
        SpeechServer.shared.stop()
        store.writeNow()
    }

    // MARK: - Hotkey wiring

    private func wireHotKey() {
        hotKey.bindings = store.settings.bindings
        hotKey.onPress = { [weak self] in
            guard let self else { return }
            // In locked mode a tap is the stop signal.
            if self.dictation.isLocked { self.dictation.stop() }
            else { self.dictation.begin(locked: false) }
        }
        hotKey.onRelease = { [weak self] in self?.dictation.endIfHolding() }
        hotKey.onDoubleTap = { [weak self] in
            guard let self else { return }
            if self.dictation.isRecording { self.dictation.stop() }
            else if self.store.settings.doubleTapToLock { self.dictation.begin(locked: true) }
            else { self.dictation.begin(locked: false) }
        }
        hotKey.commandBindings = store.settings.commandBindings
        hotKey.onCommandPress = { [weak self] in self?.dictation.begin(locked: false, command: true) }
        hotKey.onCommandRelease = { [weak self] in self?.dictation.endIfHolding() }
        hotKey.onShiftWhileHeld = { [weak self] in self?.dictation.upgradeToCommand() }
        hotKey.onOptionWhileHeld = { [weak self] in self?.dictation.upgradeToSend() }
        hotKey.onEscape = { [weak self] in self?.dictation.cancel() }
        escapeTap.onEscape = { [weak self] in self?.dictation.cancel() }
        escapeTap.takesV = { [weak self] in self?.dictation.isHolding ?? false }
        escapeTap.onPasteLast = { [weak self] in self?.dictation.pasteLastInsteadOfRecording() }
        hotKey.start()

        store.$settings
            .map(\.commandBindings)
            .removeDuplicates()
            .sink { [weak self] keys in self?.hotKey.commandBindings = keys }
            .store(in: &cancellables)

        ClipboardWatcher.shared.start()
        pasteLastShortcut.onFire = { [weak self] in self?.dictation.pasteLast() }
        store.$settings
            .map(\.pasteLastShortcut)
            .removeDuplicates()
            .sink { [weak self] enabled in self?.pasteLastShortcut.setEnabled(enabled) }
            .store(in: &cancellables)

        // Start the engine now and keep it matching the model and on/off settings.
        store.$settings
            .map(SpeechServer.Config.init)
            .removeDuplicates()
            .sink { [weak self] _ in
                guard let self else { return }
                DispatchQueue.main.async { SpeechServer.shared.sync(self.store.settings) }
            }
            .store(in: &cancellables)

        // Keep the monitor in step when the hotkey is changed in Settings.
        store.$settings
            .map(\.bindings)
            .removeDuplicates()
            .sink { [weak self] keys in
                self?.hotKey.bindings = keys
                self?.buildMenu()
            }
            .store(in: &cancellables)
    }

    /// nil appearance means "follow the system", which is the default.
    private func observeAppearance() {
        store.$settings
            .map(\.appearance)
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { mode in
                switch mode {
                case .system: NSApp.appearance = nil
                case .light: NSApp.appearance = NSAppearance(named: .aqua)
                case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - State to menu bar and pill

    private func observeState() {
        dictation.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                guard let self else { return }
                switch state {
                case .recording, .transcribing: self.escapeTap.setActive(true)
                default: self.escapeTap.setActive(false)
                }
                switch state {
                case .idle:
                    self.setIcon("waveform")
                    self.pill.hide()
                case .recording:
                    self.setIcon("mic.fill", tint: .systemRed)
                    if self.store.settings.showPill { self.pill.show(controller: self.dictation) }
                case .transcribing:
                    self.setIcon("ellipsis.circle", tint: .systemBlue)
                    self.pill.hide()
                case .failed:
                    self.setIcon("exclamationmark.triangle.fill", tint: .systemOrange)
                    self.pill.hide()
                }
                self.buildMenu()
            }
            .store(in: &cancellables)
    }

    /// What the send command last printed, on its own pill.
    private func observeSend() {
        SendRunner.shared.$status
            .receive(on: RunLoop.main)
            .sink { [weak self] status in
                guard let self else { return }
                if let status, self.store.settings.showPill || status.failed {
                    self.sendPill.show(status) { SendRunner.shared.cancel() }
                } else {
                    self.sendPill.hide()
                }
            }
            .store(in: &cancellables)
    }

    private func setIcon(_ symbol: String, tint: NSColor? = nil) {
        guard let button = statusItem.button else { return }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "BlarneyKey")
        image?.isTemplate = tint == nil
        button.image = image
        button.contentTintColor = tint
    }

    // MARK: - Menu

    private func buildMenu() {
        let menu = NSMenu()

        switch dictation.state {
        case .failed(let message):
            menu.addItem(disabled(message))
        case .recording(let locked):
            menu.addItem(disabled(locked ? "Recording — locked on" : "Recording…"))
        case .transcribing:
            menu.addItem(disabled("Transcribing…"))
        case .idle:
            menu.addItem(disabled("Hold \(store.settings.bindingLabel) to talk"))
        }

        if !permissions.hasAccessibility {
            menu.addItem(disabled("Cannot type — no Accessibility permission"))
            menu.addItem(item("Fix Accessibility permission…", #selector(promptForAccessibility)))
        }

        menu.addItem(.separator())
        let toggle = item(dictation.isRecording ? "Stop dictation" : "Start dictation",
                          #selector(toggleDictation))
        toggle.keyEquivalent = "d"
        menu.addItem(toggle)
        let pasteLast = item("Paste last dictation", #selector(pasteLastDictation))
        if store.settings.pasteLastShortcut {
            pasteLast.keyEquivalent = "v"
            pasteLast.keyEquivalentModifierMask = [.control, .option]
        }
        menu.addItem(pasteLast)
        if dictation.canRetry {
            menu.addItem(item("Retry last recording", #selector(retryLast)))
        }

        // Always reachable with the mouse, so a badly chosen key is one click from fixed.
        if store.settings.bindings != [.default] {
            menu.addItem(item("Reset to one key: \(KeyBinding.default.shortLabel)",
                              #selector(resetHotKey)))
        }

        menu.addItem(.separator())
        let open = item("Open BlarneyKey", #selector(openWindow))
        open.keyEquivalent = "o"
        menu.addItem(open)

        menu.addItem(.separator())
        let quit = item("Quit BlarneyKey", #selector(quit))
        quit.keyEquivalent = "q"
        menu.addItem(quit)

        statusItem.menu = menu
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    // MARK: - Actions

    @objc private func toggleDictation() {
        dictation.toggleLocked()
    }

    @objc private func pasteLastDictation() {
        dictation.pasteLast()
    }

    @objc private func retryLast() {
        dictation.retryLast()
    }

    @objc private func resetHotKey() {
        store.settings.bindings = [.default]
        store.writeNow()
        buildMenu()
    }

    @objc private func openWindow() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }

        let hosting = NSHostingView(rootView: RootView(store: store, dictation: dictation))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.title = "BlarneyKey"
        // The sidebar already brands the window, so the title text in the toolbar is
        // redundant — and it renders dark-on-dark over the hero tile, which slides up
        // under the unified titlebar. Hide the text; the traffic lights stay.
        window.titleVisibility = .hidden
        // Full-size content with a transparent titlebar, so the parchment sidebar paints
        // all the way to the top edge and no dark window chrome ever shows above it. The
        // title text is hidden, so nothing sits over the scrolling content underneath.
        window.titlebarAppearsTransparent = true
        // A parchment window background, matching the design system's surface in both
        // appearances, so any sliver the content does not cover reads as parchment, never
        // black.
        window.backgroundColor = NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return NSColor(hex: isDark ? 0x2C2C2E : 0xF5F5F7)
        }
        window.contentView = hosting
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        self.window = window
    }

    @objc private func promptForAccessibility() {
        permissions.request()
        openWindow()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
