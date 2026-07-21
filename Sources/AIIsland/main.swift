import AppKit
import Combine
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = EventStore()
    private var codexWatcher: CodexWatcher!
    private var antigravityWatcher: AntigravityWatcher!
    private var ntfyReplies: NtfyReplyWatcher!
    private var discovery: DiscoveryWatcher!
    private var sigToggle: DispatchSourceSignal?
    private var pet: PetController?
    private var touchBar: TouchBarController?
    private var server: HTTPServer!
    private var panel: PanelController?
    private var notifier: Notifier!
    private var usageMonitor: UsageMonitor!
    private let settingsController = SettingsWindowController()
    let updateChecker = UpdateChecker()
    private var statusItem: NSStatusItem?
    private var cancellable: AnyCancellable?
    /// Smoke-test mode: server + store + watchers only, no UI, no network extras.
    private let headless = ProcessInfo.processInfo.environment["ISLAND_HEADLESS"] != nil

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Single-instance guard: if another AI Island already answers on the
        // port, this copy quits instead of running deaf.
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(HTTPServer.port)/health")!)
        req.timeoutInterval = 1
        URLSession.shared.dataTask(with: req) { data, _, _ in
            if let data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               obj["app"] as? String == "AIIsland",
               obj["instance"] as? String != HTTPServer.instanceID {
                DispatchQueue.main.async {
                    Log.info("another instance is running — quitting this copy")
                    NSApp.terminate(nil)
                }
            }
        }.resume()

        if !headless {
            notifier = Notifier()
            usageMonitor = UsageMonitor()
            usageMonitor.start()
            panel = PanelController(store: store, usageMonitor: usageMonitor)

            statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            if let button = statusItem?.button {
                button.image = NSImage(
                    systemSymbolName: "circle.grid.2x2",
                    accessibilityDescription: "AI Island"
                )
                button.imagePosition = .imageLeft
                button.target = self
                button.action = #selector(toggle)
                button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            }

            NotchRootView.hoverSink = { [weak self] inside in
                self?.panel?.hoverChanged(inside)
            }
            pet = PetController(store: store)
            pet?.applyPreference()
            touchBar = TouchBarController(store: store)
            touchBar?.applyPreference()
            store.onWaiting = { [weak self] session in
                self?.notifier.sessionNeedsInput(session)
                self?.panel?.expandForAttention()
                self?.pet?.alert()
                self?.touchBar?.alert()
            }
            store.onChange = { [weak self] in
                self?.refreshStatusItem()
                self?.touchBar?.refresh()
                if self?.panel?.isVisible == true { self?.panel?.layout() }
            }
            // Rows added/removed/renamed via @Published — keep panel sized.
            cancellable = store.objectWillChange
                .receive(on: DispatchQueue.main)
                .sink { [weak self] in
                    DispatchQueue.main.async {
                        if self?.panel?.isVisible == true { self?.panel?.layout() }
                        self?.refreshStatusItem()
                    }
                }
        }

        server = HTTPServer(store: store)
        do {
            try server.start()
        } catch {
            Log.error("cannot start server on port \(HTTPServer.port): \(error)")
            let alert = NSAlert()
            alert.messageText = "AI Island cannot start"
            alert.informativeText = "Port \(HTTPServer.port) is unavailable. Is another copy running?\n\n\(error.localizedDescription)"
            alert.runModal()
            NSApp.terminate(nil)
        }
        codexWatcher = CodexWatcher(store: store)
        codexWatcher.start()
        antigravityWatcher = AntigravityWatcher(store: store)
        antigravityWatcher.start()
        ntfyReplies = NtfyReplyWatcher(store: store)
        ntfyReplies.start()
        store.restore()
        store.startLivenessTimer()
        guard !headless else { return }
        updateChecker.start()
        SettingsView.sharedUpdateChecker = updateChecker
        SettingsView.sharedStore = store
        NotificationCenter.default.addObserver(
            forName: .init("islandHiddenChanged"), object: nil, queue: .main
        ) { [weak self] _ in
            self?.panel?.applyHiddenPreference()
        }
        NotificationCenter.default.addObserver(
            forName: .init("openSettings"), object: nil, queue: .main
        ) { [weak self] _ in
            self?.settingsController.show()
        }
        NotificationCenter.default.addObserver(
            forName: .init("petPreferenceChanged"), object: nil, queue: .main
        ) { [weak self] note in
            if note.userInfo?["reset"] as? Bool == true {
                self?.pet?.resetPosition()
            }
            self?.pet?.applyPreference()
            self?.touchBar?.applyPreference()
        }
        // Discovery is a UI-facing convenience and reads host-wide process
        // state, so it stays out of headless runs — a sandboxed test instance
        // must not ingest whatever agents happen to be running on the machine.
        discovery = DiscoveryWatcher(store: store)
        discovery.start()
        installPanelSignal()
        refreshStatusItem()
        panel?.show()   // island is persistent — visible from launch
    }

    /// `kill -USR1 <pid>` toggles the panel. Lets the smoke tests open and
    /// close the island without synthesising mouse or keyboard input.
    private func installPanelSignal() {
        signal(SIGUSR1, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        source.setEventHandler { [weak self] in self?.panel?.toggle() }
        source.resume()
        sigToggle = source
    }

    @objc private func toggle() {
        // Right-click opens the utility menu; left-click toggles the island.
        if NSApp.currentEvent?.type == .rightMouseUp {
            showMenu()
            return
        }
        panel?.toggle()
    }

    private func showMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: "Toggle Island", action: #selector(menuToggle), keyEquivalent: "")
        menu.addItem(withTitle: PanelController.islandHidden ? "Show Island (leave hidden mode)" : "Hide Island (menu-bar only)",
                     action: #selector(menuHide), keyEquivalent: "")
        menu.addItem(withTitle: PetController.enabled ? "Hide floating pet" : "Show floating pet",
                     action: #selector(menuPet), keyEquivalent: "")
        menu.addItem(withTitle: "Settings…", action: #selector(menuSettings), keyEquivalent: ",")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit AI Island", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        for item in menu.items { item.target = item.action == #selector(NSApplication.terminate(_:)) ? NSApp : self }
        statusItem?.menu = menu
        statusItem?.button?.performClick(nil)
        statusItem?.menu = nil   // restore left-click action behavior
    }

    @objc private func menuToggle() { panel?.toggle() }
    @objc private func menuHide() {
        PanelController.islandHidden.toggle()
        panel?.applyHiddenPreference()
    }
    @objc private func menuPet() {
        UserDefaults.standard.set(!PetController.enabled, forKey: "showPet")
        pet?.applyPreference()
    }
    @objc private func menuSettings() { settingsController.show() }

    private func refreshStatusItem() {
        guard let button = statusItem?.button else { return }
        let waiting = store.waitingCount
        let active = store.activeCount
        if waiting > 0 {
            button.image = NSImage(
                systemSymbolName: "exclamationmark.circle.fill",
                accessibilityDescription: "sessions waiting"
            )
            button.contentTintColor = .systemOrange
            button.title = " \(waiting)"
        } else {
            button.image = NSImage(
                systemSymbolName: active > 0 ? "circle.grid.2x2.fill" : "circle.grid.2x2",
                accessibilityDescription: "AI Island"
            )
            button.contentTintColor = nil
            button.title = active > 0 ? " \(active)" : ""
        }
    }
}

// Prints what process discovery currently sees and exits. Touches no state —
// used by the smoke suite and for diagnosing "why is my agent not showing up".
if ProcessInfo.processInfo.environment["ISLAND_DISCOVERY_DUMP"] != nil {
    for d in ProcessDiscovery.scan() {
        print("\(d.kind.rawValue)\tpid=\(d.pid)\ttty=\(d.tty)\tbusy=\(d.looksBusy)"
              + "\tcwd=\(d.cwd ?? "-")\ttranscript=\(d.transcriptPath ?? "-")")
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
