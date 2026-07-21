import AppKit
import SwiftUI

struct SettingsView: View {
    // Injected by AppDelegate at launch (SwiftUI window created lazily).
    static var sharedUpdateChecker: UpdateChecker?
    static var sharedStore: EventStore?

    @AppStorage("muted") private var muted = false
    @AppStorage("centerLabel") private var centerLabel = true
    @AppStorage("hideIsland") private var hideIsland = false
    @AppStorage("showPet") private var showPet = false
    @AppStorage("showTouchBar") private var showTouchBar = false
    @AppStorage("ntfyTopic") private var ntfyTopic = ""
    @AppStorage("ntfyServer") private var ntfyServer = "https://ntfy.sh"
    @AppStorage("ntfyReplies") private var ntfyReplies = false
    @AppStorage("ntfyReplyTopic") private var ntfyReplyTopic = ""
    @State private var pushStatus = ""
    @State private var health: [HealthItem] = []
    @State private var installerOutput = ""
    @State private var installerRunning = false
    @State private var ignored: [String] = []
    @ObservedObject private var updates = SettingsView.sharedUpdateChecker ?? UpdateChecker()

    var body: some View {
        Form {
            if let available = updates.available {
                Section {
                    HStack {
                        Image(systemName: "arrow.down.circle.fill").foregroundStyle(.blue)
                        Text("Update available: v\(available.version) (running v\(updates.currentVersion))")
                            .font(.system(size: 12, weight: .semibold))
                        Spacer()
                        Button("Download") { NSWorkspace.shared.open(available.url) }
                    }
                }
            }
            Section("Surfaces") {
                Text("The island and the pet are independent — run either, both, or neither. The menu-bar icon is always there as a fallback.")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                Toggle("Show island (notch / top bar)", isOn: $hideIsland.inverted)
                Toggle("Show floating pet (drag anywhere, click for details)", isOn: $showPet)
                    .onChange(of: showPet) { _ in
                        NotificationCenter.default.post(name: .init("petPreferenceChanged"), object: nil)
                    }
                if TouchBarController.isSupported {
                    Toggle("Show in Touch Bar (Control Strip)", isOn: $showTouchBar)
                        .onChange(of: showTouchBar) { _ in
                            NotificationCenter.default.post(name: .init("petPreferenceChanged"), object: nil)
                        }
                }
                if showPet {
                    Button("Reset pet position") {
                        NotificationCenter.default.post(name: .init("petPreferenceChanged"),
                                                        object: nil, userInfo: ["reset": true])
                    }
                }
            }

            Section("Alerts & display") {
                Toggle("Play sound when a session needs input", isOn: $muted.inverted)
                Toggle("Show activity label in the bar center (non-notch area)", isOn: $centerLabel)
            }

            Section("Phone / watch alerts (ntfy)") {
                Text("Get a push on your phone (and paired watch) when a session needs input. Install the ntfy app, subscribe to a private topic name, and enter it here. Blank = off.")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                TextField("Topic (e.g. ai-island-3f9k2)", text: $ntfyTopic)
                TextField("Server", text: $ntfyServer)
                HStack {
                    Button("Send test push") { pushStatus = Notifier.testPush() }
                    if !pushStatus.isEmpty {
                        Text(pushStatus).font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }

                Divider()
                Toggle("Allow approving from the phone (Allow/Deny buttons)", isOn: $ntfyReplies)
                    .onChange(of: ntfyReplies) { on in
                        if on, ntfyReplyTopic.isEmpty {
                            ntfyReplyTopic = NtfyReplyWatcher.generateReplyTopic()
                        }
                    }
                if ntfyReplies {
                    Text("⚠︎ Anyone who learns the reply topic below can approve commands on this Mac. It is random and separate from your alert topic — do not share it. Subscribing to it on the phone is NOT required; the buttons work regardless.")
                        .font(.system(size: 10)).foregroundStyle(.orange)
                    HStack {
                        TextField("Reply topic", text: $ntfyReplyTopic)
                            .font(.system(size: 10, design: .monospaced))
                        Button("Regenerate") {
                            ntfyReplyTopic = NtfyReplyWatcher.generateReplyTopic()
                        }
                    }
                }
            }

            if !ignored.isEmpty {
                Section("Ignored sessions") {
                    ForEach(ignored, id: \.self) { id in
                        HStack {
                            Text(id).font(.system(size: 10, design: .monospaced)).lineLimit(1)
                            Spacer()
                            Button("Unignore") {
                                SettingsView.sharedStore?.unignore(sessionID: id)
                                ignored.removeAll { $0 == id }
                            }
                        }
                    }
                }
            }

            Section("Hook health") {
                ForEach(health) { item in
                    HStack(alignment: .top) {
                        Image(systemName: item.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(item.ok ? .green : .orange)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.id).font(.system(size: 12, weight: .semibold))
                            Text(item.detail).font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                }
                HStack {
                    Button(installerRunning ? "Running…" : "Run hook installer") {
                        runInstaller()
                    }
                    .disabled(installerRunning)
                    Button("Re-check") { health = HookHealth.check() }
                }
                if !installerOutput.isEmpty {
                    ScrollView {
                        Text(installerOutput)
                            .font(.system(size: 9, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(height: 100)
                }
            }

            Section {
                HStack {
                    Text("AI Island · local server on 127.0.0.1:\(String(HTTPServer.port))")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Quit AI Island") { NSApp.terminate(nil) }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 520)
        .onAppear {
            health = HookHealth.check()
            ignored = Array(SettingsView.sharedStore?.ignoredSessionIDs ?? []).sorted()
            updates.check()
        }
        .onChange(of: hideIsland) { _ in
            NotificationCenter.default.post(name: .init("islandHiddenChanged"), object: nil)
        }
    }

    private func runInstaller() {
        installerRunning = true
        installerOutput = ""
        let script = HookHealth.repoRoot + "/scripts/install-hooks.sh"
        DispatchQueue.global().async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/bash")
            proc.arguments = [script]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe
            do {
                try proc.run()
                proc.waitUntilExit()
                let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                DispatchQueue.main.async {
                    installerOutput = out
                    installerRunning = false
                    health = HookHealth.check()
                }
            } catch {
                DispatchQueue.main.async {
                    installerOutput = "failed to run \(script): \(error.localizedDescription)"
                    installerRunning = false
                }
            }
        }
    }
}

extension Binding where Value == Bool {
    var inverted: Binding<Bool> {
        Binding(get: { !wrappedValue }, set: { wrappedValue = !$0 })
    }
}

final class SettingsWindowController {
    private var window: NSWindow?

    func show() {
        if window == nil {
            let w = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 460, height: 480),
                styleMask: [.titled, .closable],
                backing: .buffered, defer: false)
            w.title = "AI Island Settings"
            w.contentView = NSHostingView(rootView: SettingsView())
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
