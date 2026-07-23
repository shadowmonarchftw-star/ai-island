import AppKit
import SwiftUI

// MARK: - Look

/// Settings chrome colours. Kept local so the island's own Palette stays
/// focused on the panel; the two share a family but not a stylesheet.
private enum S {
    static let windowBG = Color(red: 0.055, green: 0.058, blue: 0.065)
    static let sidebarBG = Color(red: 0.085, green: 0.088, blue: 0.098)
    static let card = Color(red: 0.115, green: 0.120, blue: 0.132)
    static let cardStroke = Color(white: 1, opacity: 0.06)
    static let selection = Color(white: 1, opacity: 0.10)
    static let title = Color.white
    static let secondary = Color(white: 0.62)
    static let accent = Color(red: 0.13, green: 0.50, blue: 0.98)
}

/// One left-hand entry: an icon tile, a label, and the pane it reveals.
private enum Pane: String, CaseIterable, Identifiable {
    case general, surfaces, notifications, phone, integrations, sessions, about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "General"
        case .surfaces: return "Surfaces"
        case .notifications: return "Notifications"
        case .phone: return "Phone & Watch"
        case .integrations: return "Integrations"
        case .sessions: return "Sessions"
        case .about: return "About"
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape.fill"
        case .surfaces: return "macwindow.on.rectangle"
        case .notifications: return "bell.badge.fill"
        case .phone: return "iphone.gen3"
        case .integrations: return "puzzlepiece.extension.fill"
        case .sessions: return "list.bullet.rectangle.fill"
        case .about: return "info.circle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .general: return Color(white: 0.45)
        case .surfaces: return Color(red: 0.55, green: 0.35, blue: 0.90)
        case .notifications: return Color(red: 0.92, green: 0.28, blue: 0.30)
        case .phone: return Color(red: 0.20, green: 0.72, blue: 0.42)
        case .integrations: return Color(red: 0.20, green: 0.55, blue: 0.95)
        case .sessions: return Color(red: 0.95, green: 0.62, blue: 0.20)
        case .about: return Color(red: 0.25, green: 0.60, blue: 0.98)
        }
    }

    /// Sidebar group heading shown above this row, if it starts a group.
    var groupHeader: String? {
        switch self {
        case .general: return nil
        case .integrations: return "Advanced"
        case .about: return "AI Island"
        default: return nil
        }
    }
}

// MARK: - Reusable building blocks

private struct IconTile: View {
    let symbol: String
    let tint: Color
    var size: CGFloat = 26

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
            .fill(tint)
            .frame(width: size, height: size)
            .overlay(
                Image(systemName: symbol)
                    .font(.system(size: size * 0.5, weight: .semibold))
                    .foregroundStyle(.white)
            )
    }
}

/// A titled block of grouped rows, matching the detail pane's card look.
private struct SettingsGroup<Content: View>: View {
    let title: String?
    @ViewBuilder var content: Content

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(S.title)
                    .padding(.leading, 2)
            }
            VStack(spacing: 0) { content }
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous).fill(S.card)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(S.cardStroke, lineWidth: 1)
                )
        }
    }
}

/// One row inside a Group. Trailing content is the control.
private struct Row<Trailing: View>: View {
    let label: String
    var detail: String? = nil
    var divider = true
    @ViewBuilder var trailing: Trailing

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(label)
                        .font(.system(size: 13))
                        .foregroundStyle(S.title)
                    if let detail {
                        Text(detail)
                            .font(.system(size: 11))
                            .foregroundStyle(S.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                trailing
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            if divider {
                Divider().overlay(S.cardStroke).padding(.leading, 14)
            }
        }
    }
}

/// Free-form row for content that isn't label-plus-control.
private struct BlockRow<Content: View>: View {
    var divider = true
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
            if divider {
                Divider().overlay(S.cardStroke).padding(.leading, 14)
            }
        }
    }
}

// MARK: - Settings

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
    @AppStorage("processDiscovery") private var processDiscovery = true
    @AppStorage("voiceCallouts") private var voiceCallouts = false
    @State private var pane: Pane = .general
    @State private var pushStatus = ""
    @State private var health: [HealthItem] = []
    @State private var installerOutput = ""
    @State private var installerRunning = false
    @State private var ignored: [String] = []
    @ObservedObject private var updates = SettingsView.sharedUpdateChecker ?? UpdateChecker()
    @ObservedObject private var store = SettingsView.sharedStore ?? EventStore()

    /// Agents whose process is running while no hook events reach us.
    private var hooklessNow: Set<AgentKind> { store.hooklessAgents }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            detail
        }
        .background(S.windowBG)
        .frame(width: 800, height: 600)
        .preferredColorScheme(.dark)
        .tint(S.accent)
        .onAppear {
            health = HookHealth.check()
            ignored = Array(SettingsView.sharedStore?.ignoredSessionIDs ?? []).sorted()
            updates.check()
        }
        .onChange(of: hideIsland) { _ in
            NotificationCenter.default.post(name: .init("islandHiddenChanged"), object: nil)
        }
    }

    // MARK: Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            // Leaves room for the traffic lights over the transparent titlebar.
            Color.clear.frame(height: 34)
            ForEach(Pane.allCases) { item in
                if let header = item.groupHeader {
                    Text(header)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(S.secondary)
                        .padding(.horizontal, 12)
                        .padding(.top, 14)
                        .padding(.bottom, 4)
                }
                sidebarRow(item)
            }
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
        .frame(width: 216)
        .background(S.sidebarBG)
    }

    private func sidebarRow(_ item: Pane) -> some View {
        Button {
            pane = item
        } label: {
            HStack(spacing: 10) {
                IconTile(symbol: item.symbol, tint: item.tint)
                Text(item.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(S.title)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(pane == item ? S.selection : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Detail

    private var detail: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                IconTile(symbol: pane.symbol, tint: pane.tint, size: 30)
                Text(pane.title)
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(S.title)
                Spacer()
            }
            .padding(.horizontal, 24)
            .padding(.top, 22)
            .padding(.bottom, 18)

            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if updates.available != nil { updateBanner }
                    switch pane {
                    case .general: generalPane
                    case .surfaces: surfacesPane
                    case .notifications: notificationsPane
                    case .phone: phonePane
                    case .integrations: integrationsPane
                    case .sessions: sessionsPane
                    case .about: aboutPane
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 28)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var updateBanner: some View {
        SettingsGroup {
            BlockRow(divider: false) {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.down.circle.fill").foregroundStyle(S.accent)
                    Text("Update available: v\(updates.available?.version ?? "") (running v\(updates.currentVersion))")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(S.title)
                    Spacer()
                    Button("Download") {
                        if let url = updates.available?.url { NSWorkspace.shared.open(url) }
                    }
                }
            }
        }
    }

    // MARK: Panes

    private var generalPane: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsGroup("Display") {
                Row(label: "Show activity label in the bar center",
                    detail: "Only applies to the area outside the notch.",
                    divider: false) {
                    Toggle("", isOn: $centerLabel).labelsHidden().toggleStyle(.switch)
                }
            }
            SettingsGroup("Server") {
                Row(label: "Local server",
                    detail: "AI Island listens on 127.0.0.1:\(String(HTTPServer.port)). Nothing is exposed to the network.",
                    divider: false) {
                    EmptyView()
                }
            }
        }
    }

    private var surfacesPane: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text("The island, the pet and the Touch Bar are independent — run any combination, or none. The menu-bar icon is always there as a fallback.")
                .font(.system(size: 11))
                .foregroundStyle(S.secondary)
                .fixedSize(horizontal: false, vertical: true)

            SettingsGroup("Where AI Island appears") {
                Row(label: "Island", detail: "Notch / top bar panel.") {
                    Toggle("", isOn: $hideIsland.inverted).labelsHidden().toggleStyle(.switch)
                }
                Row(label: "Floating pet",
                    detail: "Drag anywhere on screen, click for details.",
                    divider: TouchBarController.isSupported || showPet) {
                    Toggle("", isOn: $showPet).labelsHidden().toggleStyle(.switch)
                        .onChange(of: showPet) { _ in
                            NotificationCenter.default.post(name: .init("petPreferenceChanged"), object: nil)
                        }
                }
                if TouchBarController.isSupported {
                    Row(label: "Touch Bar",
                        detail: "Control Strip button with Allow / Deny.",
                        divider: showPet) {
                        Toggle("", isOn: $showTouchBar).labelsHidden().toggleStyle(.switch)
                            .onChange(of: showTouchBar) { _ in
                                NotificationCenter.default.post(name: .init("petPreferenceChanged"), object: nil)
                            }
                    }
                }
                if showPet {
                    Row(label: "Pet position",
                        detail: "Bring the pet back on screen if it was dragged out of reach.",
                        divider: false) {
                        Button("Reset") {
                            NotificationCenter.default.post(name: .init("petPreferenceChanged"),
                                                            object: nil, userInfo: ["reset": true])
                        }
                    }
                }
            }
        }
    }

    private var notificationsPane: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsGroup("On this Mac") {
                Row(label: "Play sound when a session needs input", divider: true) {
                    Toggle("", isOn: $muted.inverted).labelsHidden().toggleStyle(.switch)
                }
                Row(label: "Speak when an agent finishes",
                    detail: "A spoken callout per finished turn, a distinct voice per agent. Uses the built-in macOS voices — nothing leaves your Mac.",
                    divider: false) {
                    Toggle("", isOn: $voiceCallouts).labelsHidden().toggleStyle(.switch)
                }
            }
            Text("Phone and watch alerts live under Phone & Watch.")
                .font(.system(size: 11))
                .foregroundStyle(S.secondary)
        }
    }

    private var phonePane: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text("Get a push on your phone (and paired watch) when a session needs input. Install the ntfy app, subscribe to a private topic name, and enter it here. Blank = off.")
                .font(.system(size: 11))
                .foregroundStyle(S.secondary)
                .fixedSize(horizontal: false, vertical: true)

            SettingsGroup("ntfy") {
                Row(label: "Topic") {
                    TextField("ai-island-3f9k2", text: $ntfyTopic)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 220)
                }
                Row(label: "Server") {
                    TextField("https://ntfy.sh", text: $ntfyServer)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 220)
                }
                Row(label: "Test", detail: pushStatus.isEmpty ? nil : pushStatus, divider: false) {
                    Button("Send test push") { pushStatus = Notifier.testPush() }
                }
            }

            SettingsGroup("Approve from your phone") {
                Row(label: "Allow / Deny buttons in the push",
                    detail: "Tapping a button on the phone resolves the request on this Mac.",
                    divider: ntfyReplies) {
                    Toggle("", isOn: $ntfyReplies).labelsHidden().toggleStyle(.switch)
                        .onChange(of: ntfyReplies) { on in
                            if on, ntfyReplyTopic.isEmpty {
                                ntfyReplyTopic = NtfyReplyWatcher.generateReplyTopic()
                            }
                        }
                }
                if ntfyReplies {
                    BlockRow {
                        Text("⚠︎ Anyone who learns the reply topic below can approve commands on this Mac. It is random and separate from your alert topic — do not share it. Subscribing to it on the phone is NOT required; the buttons work regardless.")
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Row(label: "Reply topic", divider: false) {
                        HStack(spacing: 8) {
                            TextField("", text: $ntfyReplyTopic)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11, design: .monospaced))
                                .frame(width: 180)
                            Button("Regenerate") {
                                ntfyReplyTopic = NtfyReplyWatcher.generateReplyTopic()
                            }
                        }
                    }
                }
            }
        }
    }

    private var integrationsPane: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsGroup("Discovery") {
                Row(label: "Detect agents without hooks",
                    detail: "Finds terminal-attached agent processes so the island works before the installer has run. Those rows are read-only — approving still needs hooks.",
                    divider: !hooklessNow.isEmpty) {
                    Toggle("", isOn: $processDiscovery).labelsHidden().toggleStyle(.switch)
                }
                if !hooklessNow.isEmpty {
                    BlockRow(divider: false) {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text("Running right now with no hook events reaching us: "
                                 + hooklessNow.map(\.displayName).sorted().joined(separator: ", ")
                                 + ". The config check below can pass while hooks still fail to fire — this is the live signal.")
                                .font(.system(size: 11))
                                .foregroundStyle(S.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }

            SettingsGroup("Hook health") {
                ForEach(Array(health.enumerated()), id: \.element.id) { index, item in
                    BlockRow(divider: index < health.count - 1) {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: item.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(item.ok ? .green : .orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.id).font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(S.title)
                                Text(item.detail).font(.system(size: 11))
                                    .foregroundStyle(S.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                        }
                    }
                }
            }

            SettingsGroup("Installer") {
                Row(label: "Hook installer",
                    detail: "Writes the adapter into each agent's config. Safe to re-run.",
                    divider: !installerOutput.isEmpty) {
                    HStack(spacing: 8) {
                        Button(installerRunning ? "Running…" : "Run") { runInstaller() }
                            .disabled(installerRunning)
                        Button("Re-check") { health = HookHealth.check() }
                    }
                }
                if !installerOutput.isEmpty {
                    BlockRow(divider: false) {
                        ScrollView {
                            Text(installerOutput)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(S.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        .frame(height: 140)
                    }
                }
            }
        }
    }

    private var sessionsPane: some View {
        VStack(alignment: .leading, spacing: 22) {
            if ignored.isEmpty {
                SettingsGroup("Ignored sessions") {
                    Row(label: "Nothing ignored",
                        detail: "Sessions you dismiss with “Ignore” appear here so you can bring them back.",
                        divider: false) {
                        EmptyView()
                    }
                }
            } else {
                SettingsGroup("Ignored sessions") {
                    ForEach(Array(ignored.enumerated()), id: \.element) { index, id in
                        Row(label: id, divider: index < ignored.count - 1) {
                            Button("Unignore") {
                                SettingsView.sharedStore?.unignore(sessionID: id)
                                ignored.removeAll { $0 == id }
                            }
                        }
                    }
                }
            }
        }
    }

    private var aboutPane: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsGroup {
                Row(label: "Version", detail: "AI Island v\(updates.currentVersion)") {
                    Button("Check for updates") { updates.check() }
                }
                Row(label: "Quit", detail: "Stops monitoring until you launch it again.",
                    divider: false) {
                    Button("Quit AI Island") { NSApp.terminate(nil) }
                }
            }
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
                contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                styleMask: [.titled, .closable, .fullSizeContentView],
                backing: .buffered, defer: false)
            w.title = "AI Island Settings"
            w.titleVisibility = .hidden
            w.titlebarAppearsTransparent = true
            w.isMovableByWindowBackground = true
            w.appearance = NSAppearance(named: .darkAqua)
            w.contentView = NSHostingView(rootView: SettingsView())
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
