import AppKit
import Combine
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = EventStore()
    private var codexWatcher: CodexWatcher!
    private var antigravityWatcher: AntigravityWatcher!
    private var ntfyReplies: NtfyReplyWatcher!
    private var discovery: DiscoveryWatcher!
    private var voice: VoiceController!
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
            voice = VoiceController()
            store.onWaiting = { [weak self] session in
                self?.notifier.sessionNeedsInput(session)
                self?.panel?.expandForAttention()
                self?.pet?.alert()
                self?.touchBar?.alert()
            }
            store.onTurnFinished = { [weak self] session in
                self?.voice?.announce(session)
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

// Renders the real island views with demo sessions to a PNG for the README.
// Rendering the actual SwiftUI components rather than mocking them means the
// screenshot cannot drift away from what the app looks like — and it needs no
// screen capture, so nothing from the user's desktop can leak into it.
//   ISLAND_SHOT=docs/island.png .build/debug/AIIsland
if let shotPath = ProcessInfo.processInfo.environment["ISLAND_SHOT"] {
    _ = NSApplication.shared
    let store = EventStore()
    let usage = UsageMonitor()
    usage.setUsageForRender([
        .claudeCode: [UsageWindow(label: "5h", percent: 56, resetsAt: nil),
                      UsageWindow(label: "7d", percent: 13, resetsAt: nil)],
        .codex: [UsageWindow(label: "7d", percent: 31, resetsAt: nil)],
    ])
    usage.setAppUsageForRender([UsageWindow(label: "5h", percent: 64, resetsAt: nil),
                                UsageWindow(label: "7d", percent: 9, resetsAt: nil)])
    func send(_ event: AgentEvent) { store.handle(event: event) { _, _ in } }

    send(AgentEvent(agent: .claudeCode, sessionId: "demo-1", eventType: .sessionStart,
                    cwd: "/Users/dev/billing-api", sessionTitle: "Fix invoice rounding",
                    userPrompt: "invoices are off by a cent on multi-currency orders",
                    origin: "warp"))
    send(AgentEvent(agent: .claudeCode, sessionId: "demo-1", eventType: .toolStart,
                    toolName: "Bash", toolInputSummary: "npm test -- rounding",
                    cwd: "/Users/dev/billing-api",
                    tasks: [TaskItem(subject: "Reproduce with a failing test", status: "done"),
                            TaskItem(subject: "Fix the rounding helper", status: "in_progress"),
                            TaskItem(subject: "Check the other currencies", status: "open")],
                    origin: "warp", model: "claude-opus-4-8"))

    send(AgentEvent(agent: .codex, sessionId: "demo-2", eventType: .sessionStart,
                    cwd: "/Users/dev/web-frontend",
                    userPrompt: "ship the release branch", origin: "ghostty",
                    model: "gpt-5.5"))
    send(AgentEvent(agent: .codex, sessionId: "demo-2", eventType: .permissionRequest,
                    toolName: "Bash", toolInputSummary: "git push origin main --force",
                    cwd: "/Users/dev/web-frontend", origin: "ghostty"))

    send(AgentEvent(agent: .gemini, sessionId: "demo-3", eventType: .notification,
                    cwd: "/Users/dev/data-pipeline", status: "done",
                    assistantReply: "Backfill finished — 41,802 rows written, no errors.",
                    origin: "iterm"))

    // ImageRenderer is main-actor isolated; top-level code is not, but it does
    // run on the main thread, so the assumption holds.
    let rendered: (Data, Int, Int)? = MainActor.assumeIsolated {
        let island = ZStack(alignment: .top) {
            IslandSurface(bottomRadius: 18)
                .fill(.black)
                .overlay(IslandSurface(bottomRadius: 18).stroke(.white.opacity(0.06), lineWidth: 1))
            VStack(spacing: 0) {
                Color.clear.frame(height: 42)
                IslandPanelView(store: store, usageMonitor: usage, embedded: true)
            }
        }
        .frame(width: 480)
        let content = island
            .padding(.horizontal, 24).padding(.top, 8).padding(.bottom, 24)
            .background(Color(white: 0.10))
            .environment(\.colorScheme, .dark)
            .environment(\.docsRender, true)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        guard let image = renderer.nsImage,
              let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return nil }
        return (png, rep.pixelsWide, rep.pixelsHigh)
    }
    guard let (png, w, h) = rendered else {
        FileHandle.standardError.write(Data("render failed\n".utf8))
        exit(1)
    }
    let url = URL(fileURLWithPath: shotPath)
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                             withIntermediateDirectories: true)
    try! png.write(to: url)
    print("wrote \(url.path) (\(w)x\(h))")
    exit(0)
}

// Dev aid: render every agent creature (both frames) so the designs can be
// judged offline.  ISLAND_CREATURES=out.png .build/debug/AIIsland
if let path = ProcessInfo.processInfo.environment["ISLAND_CREATURES"] {
    _ = NSApplication.shared
    let out: (Data, Int, Int)? = MainActor.assumeIsolated {
        let cell: CGFloat = 12
        let grid = HStack(alignment: .top, spacing: 22) {
            ForEach(AgentKind.allCases, id: \.self) { agent in
                VStack(spacing: 8) {
                    ForEach([0, 1], id: \.self) { frame in
                        Canvas { ctx, _ in
                            let g = AgentCreatures.grid(for: agent, frame: frame)
                            for (r, row) in g.enumerated() {
                                for (c, on) in row.enumerated() where on {
                                    ctx.fill(Path(CGRect(x: CGFloat(c) * cell, y: CGFloat(r) * cell,
                                                         width: cell - 1, height: cell - 1)),
                                             with: .color(AgentCreatures.tint(for: agent)))
                                }
                            }
                        }
                        .frame(width: CGFloat(AgentCreatures.cols(for: agent)) * cell,
                               height: CGFloat(AgentCreatures.rows(for: agent)) * cell)
                    }
                    Text(agent.displayName)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
        }
        .padding(28)
        .background(Color(red: 0.075, green: 0.078, blue: 0.085))
        let r = ImageRenderer(content: grid)
        r.scale = 2
        guard let img = r.nsImage, let tiff = img.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return nil }
        return (png, rep.pixelsWide, rep.pixelsHigh)
    }
    guard let (png, w, h) = out else { FileHandle.standardError.write(Data("fail\n".utf8)); exit(1) }
    try! png.write(to: URL(fileURLWithPath: path))
    print("wrote \(path) (\(w)x\(h))")
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
