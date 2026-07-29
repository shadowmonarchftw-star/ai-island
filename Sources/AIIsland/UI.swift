import SwiftUI

/// True only while ISLAND_SHOT renders the README image. ImageRenderer draws
/// nothing for a ScrollView's contents and paints an AppKit TextField as a raw
/// placeholder, so the two controls that use them fall back to static
/// equivalents. Nothing else in the app reads this.
private struct DocsRenderKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    var docsRender: Bool {
        get { self[DocsRenderKey.self] }
        set { self[DocsRenderKey.self] = newValue }
    }
}

// MARK: - Palette (dark card look, per reference screenshot)

private enum Palette {
    static let card = Color(red: 0.075, green: 0.078, blue: 0.085)
    static let rowCard = Color(red: 0.11, green: 0.115, blue: 0.125)
    static let titleText = Color.white
    static let secondaryText = Color(white: 0.72)
    static let tertiaryText = Color(white: 0.48)
    static let green = Color(red: 0.45, green: 0.90, blue: 0.45)
    static let orange = Color(red: 1.0, green: 0.62, blue: 0.25)

    static func badge(for agent: AgentKind) -> Color {
        switch agent {
        case .claudeCode: return Color(red: 0.85, green: 0.50, blue: 0.25)
        case .codex: return Color(red: 0.30, green: 0.45, blue: 0.85)
        case .gemini: return Color(red: 0.45, green: 0.35, blue: 0.85)
        case .antigravity: return Color(red: 0.15, green: 0.60, blue: 0.55)
        case .cursor: return Color(red: 0.35, green: 0.38, blue: 0.42)
        case .openCode: return Color(red: 0.55, green: 0.45, blue: 0.20)
        case .grok: return Color(red: 0.20, green: 0.20, blue: 0.24)
        }
    }
}

struct IslandPanelView: View {
    @ObservedObject var store: EventStore
    @ObservedObject var usageMonitor: UsageMonitor
    /// When embedded in the unified funnel, the funnel draws the background and
    /// owns the width — the panel contributes only its content.
    var embedded = false
    @State private var expandedSessionID: String?
    @State private var renamingSessionID: String?
    @State private var renameText = ""
    @AppStorage("muted") private var muted = false

    var body: some View {
        VStack(spacing: 10) {
            header
            if !usageMonitor.usage.isEmpty { usageStrip }
            if store.sessions.isEmpty {
                Text("No active agent sessions")
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.tertiaryText)
                    .padding(.vertical, 18)
            } else {
                ForEach(store.sessions) { session in
                    sessionCard(session)
                }
            }
        }
        .padding(14)
        .frame(width: 480)
        // Both shapes are always present and simply drawn clear when embedded.
        // Wrapping them in AnyView erased their identity, so SwiftUI rebuilt
        // them on every store update instead of reusing them.
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(embedded ? Color.clear : Palette.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(embedded ? Color.clear : .white.opacity(0.07))
        )
        .environment(\.colorScheme, .dark)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            Text("✳")
                .font(.system(size: 13, weight: .black))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(Palette.orange, in: RoundedRectangle(cornerRadius: 6))
            Text("AI Island")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(Palette.titleText)
            if store.activeCount > 0 {
                Text("\(store.activeCount) active")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Palette.secondaryText)
            }
            if store.waitingCount > 0 {
                Text("\(store.waitingCount) waiting")
                    .font(.system(size: 10, weight: .bold))
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Capsule().fill(Palette.orange.opacity(0.22)))
                    .foregroundStyle(Palette.orange)
            }
            Spacer()
            Button { muted.toggle() } label: {
                Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Palette.secondaryText)
            .help(muted ? "Unmute alerts" : "Mute alerts")
            Button {
                NotificationCenter.default.post(name: .init("openSettings"), object: nil)
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Palette.secondaryText)
            .help("Settings")
            Button { WarpActivator.bringToFront() } label: {
                Image(systemName: "arrow.up.forward.app")
                    .font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Palette.secondaryText)
            .help("Bring Warp to front (cannot jump to a specific pane — Warp has no scripting surface)")
        }
    }

    // MARK: Usage strip

    private var usageStrip: some View {
        // A second Claude account adds two more meters that would overflow the
        // panel width, so it drops to its own line rather than clipping. With
        // one account only the first row shows.
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                ForEach(AgentKind.allCases, id: \.self) { agent in
                    if let windows = usageMonitor.usage[agent] {
                        usageSource(agent.displayName, Palette.badge(for: agent), windows)
                    }
                }
                Spacer()
            }
            // Second Claude account (Desktop app), shown only while its cached
            // usage is fresh. Distinct label so the two accounts don't read as
            // one; the CLI meter above stays "Claude Code".
            if let app = usageMonitor.appUsage {
                HStack(spacing: 10) {
                    usageSource("Claude App", Palette.badge(for: .claudeCode).opacity(0.7), app)
                    Spacer()
                }
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 8).fill(.white.opacity(0.04)))
    }

    private func usageSource(_ label: String, _ badge: Color, _ windows: [UsageWindow]) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(Capsule().fill(badge))
            meters(windows)
        }
    }

    /// Waiting, but no request is held here — the approval has to be answered
    /// in the agent's own window. Without this the card is a dead end: orange
    /// and "needs your permission" with nothing to click.
    private func orphanedWaitingView(session: Session) -> some View {
        let origin = session.origin ?? .warp
        return HStack(spacing: 6) {
            Image(systemName: "exclamationmark.bubble")
                .font(.system(size: 10))
                .foregroundStyle(Palette.orange)
            Text("Waiting in \(origin.appName) — answer it there")
                .font(.system(size: 10))
                .foregroundStyle(Palette.secondaryText)
            Spacer(minLength: 0)
            Button {
                if origin == .warp { WarpJump.jump(cwd: session.cwd) } else { AppActivator.activate(origin) }
            } label: {
                Label("Open", systemImage: "arrow.up.forward.app")
                    .font(.system(size: 10))
            }
            .buttonStyle(.bordered)
        }
        .padding(.top, 2)
    }

    /// The label + bar + percent row, shared by every usage source.
    @ViewBuilder private func meters(_ windows: [UsageWindow]) -> some View {
        ForEach(windows, id: \.label) { w in
            HStack(spacing: 3) {
                Text(w.label)
                    .font(.system(size: 9))
                    .foregroundStyle(Palette.tertiaryText)
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.10))
                    Capsule().fill(usageColor(w.percent))
                        .frame(width: max(2, 36 * min(w.percent, 100) / 100))
                }
                .frame(width: 36, height: 5)
                Text("\(Int(w.percent.rounded()))%")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(usageColor(w.percent))
            }
            .help(w.resetsAt.map { "Resets \(Self.resetFormatter.string(from: $0))" } ?? "")
        }
    }

    private func usageColor(_ pct: Double) -> Color {
        if pct >= 85 { return .red }
        if pct >= 60 { return Palette.orange }
        return Palette.green
    }

    private static let resetFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEE HH:mm"
        return f
    }()

    // MARK: Session card

    @ViewBuilder
    private func sessionCard(_ session: Session) -> some View {
        let isExpanded = expandedSessionID == session.id || session.pending != nil
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                PixelSpriteView(agent: session.agent, status: session.status, seed: session.id)
                    .frame(width: 34, height: 30)
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 3) {
                    if renamingSessionID == session.id {
                        TextField("Label", text: $renameText, onCommit: {
                            store.rename(sessionID: session.id, to: renameText)
                            renamingSessionID = nil
                        })
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                        .frame(maxWidth: 220)
                    } else {
                        HStack(spacing: 5) {
                            Text(titleLine(session))
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(Palette.titleText)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            // Found by process discovery, not by a hook: we can
                            // see it running but cannot approve for it.
                            if session.observed {
                                Text("no hooks")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(Palette.orange)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(
                                        Capsule().fill(Palette.orange.opacity(0.15))
                                    )
                                    .help("Detected as a running process. Install hooks to approve from here.")
                            }
                        }
                    }
                    if let prompt = session.lastUserPrompt {
                        (Text("You: ").bold() + Text(prompt))
                            .font(.system(size: 11))
                            .foregroundStyle(Palette.secondaryText)
                            .lineLimit(1)
                    }
                    if let reply = session.lastAssistantReply {
                        Text(reply)
                            .font(.system(size: 11))
                            .foregroundStyle(Palette.tertiaryText)
                            .lineLimit(isExpanded ? 3 : 1)
                    }
                    // Multi-step plan progress wins over the raw tool line.
                    if session.status == .working, let step = session.currentStep {
                        HStack(spacing: 5) {
                            WorkingPulse()
                            Text("Step \(step.index)/\(step.total) · \(step.subject)")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Palette.green.opacity(0.9))
                                .lineLimit(1)
                        }
                        if let activity = session.currentActivity, activity != "Thinking…" {
                            Text(activity)
                                .font(.system(size: 10))
                                .foregroundStyle(Palette.tertiaryText)
                                .lineLimit(1)
                                .padding(.leading, 10)
                        }
                    } else if session.status == .working || session.status == .waiting,
                              let activity = session.currentActivity {
                        HStack(spacing: 5) {
                            if session.status == .working {
                                WorkingPulse()
                            }
                            Text(activity)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(session.status == .waiting ? Palette.orange : Palette.green.opacity(0.9))
                                .lineLimit(1)
                        }
                    }
                }
                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 5) {
                    HStack(spacing: 6) {
                        agentBadge(session.agent)
                        statusDot(session.status)
                        Button {
                            expandedSessionID = isExpanded ? nil : session.id
                        } label: {
                            Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 9, weight: .bold))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Palette.tertiaryText)
                        .help("Show activity timeline")
                    }
                    if let model = session.model, !model.isEmpty {
                        Text(model)
                            .font(.system(size: 9, weight: .semibold, design: .rounded))
                            .foregroundStyle(Palette.secondaryText)
                            .lineLimit(1)
                            .help("Model in use")
                    }
                    if session.status == .idle || session.status == .done {
                        Text(session.relativeTime)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Palette.tertiaryText)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(.white.opacity(0.06)))
                    }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                let origin = session.origin ?? .warp
                if origin == .warp {
                    WarpJump.jump(cwd: session.cwd)   // precision pane jump, degrades to activation
                } else {
                    AppActivator.activate(origin)
                }
            }
            .help("Open in \((session.origin ?? .warp).appName)")

            if !session.tasks.isEmpty && (isExpanded || session.tasks.contains { $0.status == "in_progress" }) {
                tasksCard(session.tasks, expanded: isExpanded)
            }

            if let pending = session.pending {
                pendingView(session: session, pending: pending)
            } else if session.status == .waiting {
                // Waiting with nothing held: the agent asked, but its blocking
                // hook never reached us (island restarted mid-request, or the
                // agent only sent a notification). Say so and offer the jump,
                // rather than leaving an orange card with no way to act.
                orphanedWaitingView(session: session)
            } else if isExpanded {
                if !session.history.isEmpty {
                    timelineView(session.history)
                }
                HStack {
                    Text(session.cwd)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Palette.tertiaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button {
                        renameText = session.customLabel ?? session.label
                        renamingSessionID = session.id
                    } label: {
                        Image(systemName: "pencil").font(.system(size: 10))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Palette.tertiaryText)
                    .help("Rename session")
                    Button { store.ignore(sessionID: session.id) } label: {
                        Image(systemName: "bell.slash").font(.system(size: 10))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Palette.tertiaryText)
                    .help("Ignore this session permanently (undo in Settings)")
                    Button { store.remove(sessionID: session.id) } label: {
                        Image(systemName: "xmark").font(.system(size: 9))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Palette.tertiaryText)
                    .help("Remove from list")
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(session.status == .waiting ? Palette.orange.opacity(0.10) : Palette.rowCard)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(session.status == .waiting ? Palette.orange.opacity(0.5) : .clear, lineWidth: 1)
        )
    }

    private func titleLine(_ session: Session) -> String {
        if let title = session.title, !title.isEmpty, title.lowercased() != session.label.lowercased() {
            return "\(session.label) · \(title)"
        }
        return session.label
    }

    // MARK: Activity timeline

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private func timelineView(_ history: [HistoryItem]) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(history) { item in
                        HStack(alignment: .top, spacing: 6) {
                            Text(Self.timeFormatter.string(from: item.time))
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(Palette.tertiaryText)
                            Image(systemName: icon(for: item.kind))
                                .font(.system(size: 9))
                                .foregroundStyle(color(for: item.kind))
                                .frame(width: 12)
                                .padding(.top, 1)
                            Text(item.text)
                                .font(.system(size: 10.5))
                                .foregroundStyle(item.kind == "prompt" ? Palette.secondaryText : Palette.tertiaryText)
                                .lineLimit(item.kind == "tool" ? 1 : 4)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        .id(item.id)
                    }
                }
                .padding(8)
            }
            .frame(maxHeight: 150)
            .background(RoundedRectangle(cornerRadius: 8).fill(.black.opacity(0.35)))
            .onAppear {
                if let last = history.last { proxy.scrollTo(last.id, anchor: .bottom) }
            }
        }
    }

    private func icon(for kind: String) -> String {
        switch kind {
        case "prompt": return "person.fill"
        case "reply": return "sparkle"
        case "tool": return "wrench.fill"
        case "error": return "exclamationmark.triangle.fill"
        default: return "circle"
        }
    }

    private func color(for kind: String) -> Color {
        switch kind {
        case "prompt": return .white
        case "reply": return Palette.green
        case "tool": return Palette.secondaryText
        case "error": return .red
        default: return Palette.tertiaryText
        }
    }

    // MARK: Tasks card

    private func tasksCard(_ tasks: [TaskItem], expanded: Bool) -> some View {
        let done = tasks.filter { $0.status == "done" }.count
        let inProgress = tasks.filter { $0.status == "in_progress" }.count
        let open = tasks.count - done - inProgress
        let visible: [TaskItem] = expanded
            ? tasks
            : Array(tasks.filter { $0.status != "done" }.prefix(3))
        let hiddenDone = expanded ? 0 : done

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text("Tasks").font(.system(size: 11, weight: .bold)).foregroundStyle(Palette.secondaryText)
                Text("(\(done) done, \(inProgress) in progress, \(open) open)")
                    .font(.system(size: 10))
                    .foregroundStyle(Palette.tertiaryText)
            }
            ForEach(Array(visible.enumerated()), id: \.offset) { _, task in
                HStack(spacing: 6) {
                    Image(systemName: task.status == "done" ? "checkmark.square.fill"
                          : task.status == "in_progress" ? "square.lefthalf.filled" : "square")
                        .font(.system(size: 10))
                        .foregroundStyle(task.status == "done" ? Palette.tertiaryText
                                         : task.status == "in_progress" ? Palette.green : Palette.secondaryText)
                    Text(task.subject)
                        .font(.system(size: 10.5))
                        .strikethrough(task.status == "done")
                        .foregroundStyle(task.status == "done" ? Palette.tertiaryText : Palette.secondaryText)
                        .lineLimit(1)
                }
            }
            if hiddenDone > 0 {
                Text("… +\(hiddenDone) completed")
                    .font(.system(size: 10))
                    .foregroundStyle(Palette.tertiaryText)
                    .padding(.leading, 16)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(.white.opacity(0.04)))
    }

    // MARK: Pending permission

    @State private var denyReason = ""
    @Environment(\.docsRender) private var docsRender

    @ViewBuilder
    private func pendingView(session: Session, pending: PendingRequest) -> some View {
        if pending.options.isEmpty {
            approvalView(session: session, pending: pending)
        } else {
            questionView(session: session, pending: pending)
        }
    }

    /// Agent asked the user a question — render the options as buttons. The
    /// chosen answer travels back as the hook's decision reason.
    private func questionView(session: Session, pending: PendingRequest) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "questionmark.bubble.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(Palette.orange)
                Text(pending.summary.isEmpty ? "The agent has a question" : pending.summary)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Palette.titleText)
                    .lineLimit(3)
            }
            ForEach(pending.options, id: \.self) { option in
                Button {
                    store.resolve(requestID: pending.id, decision: .deny,
                                  reason: "The user answered: \(option)")
                } label: {
                    Text(option)
                        .font(.system(size: 11, weight: .medium))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 4).padding(.horizontal, 8)
                }
                .buttonStyle(.bordered)
                .tint(.orange)
            }
            Button {
                store.resolve(requestID: pending.id, decision: .none)
                let origin = session.origin ?? .warp
                if origin == .warp { WarpJump.jump(cwd: session.cwd) } else { AppActivator.activate(origin) }
            } label: {
                Label("Answer in \((session.origin ?? .warp).appName)", systemImage: "arrow.up.forward.app")
                    .font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Palette.tertiaryText)
        }
    }

    private func approvalView(session: Session, pending: PendingRequest) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(Palette.orange)
                Text(pending.toolName)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Palette.titleText)
            }
            if !pending.summary.isEmpty {
                Group {
                    if docsRender {
                        Text(pending.summary)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Palette.secondaryText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ScrollView(.vertical) {
                            Text(pending.summary)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(Palette.secondaryText)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        .frame(maxHeight: 80)
                    }
                }
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 6).fill(.black.opacity(0.35)))
            }
            if docsRender {
                Text("Deny reason (optional) — sent to the agent")
                    .font(.system(size: 10))
                    .foregroundStyle(Palette.tertiaryText)
                    .padding(.horizontal, 6).padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 5).fill(.white.opacity(0.06)))
            } else {
                TextField("Deny reason (optional) — sent to the agent", text: $denyReason)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 10))
            }
            HStack(spacing: 8) {
                Button {
                    store.resolve(requestID: pending.id, decision: .allow)
                } label: {
                    Label("Allow", systemImage: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .keyboardShortcut(.return, modifiers: [])

                Button {
                    let reason = denyReason.trimmingCharacters(in: .whitespaces)
                    store.resolve(requestID: pending.id, decision: .deny,
                                  reason: reason.isEmpty ? "Denied from AI Island" : reason)
                    denyReason = ""
                } label: {
                    Label("Deny", systemImage: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .keyboardShortcut(.escape, modifiers: [])

                Button { WarpActivator.bringToFront() } label: {
                    Image(systemName: "arrow.up.forward.app")
                }
                .buttonStyle(.bordered)
                .help("Bring Warp to front")
            }
            // Only offered when the adapter could name a narrow rule. The rule
            // is printed verbatim so a persisted grant is never a surprise.
            if let rule = pending.alwaysRule {
                Button {
                    store.resolve(requestID: pending.id, decision: .allowAlways)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.circle.badge.questionmark")
                        Text("Always allow")
                            .font(.system(size: 11, weight: .semibold))
                        Text(rule)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Palette.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(.green)
                .help("Allow now and save \(rule) to this project's .claude/settings.local.json")
            }
            Text("⏎ allow · ⎋ deny")
                .font(.system(size: 9))
                .foregroundStyle(Palette.tertiaryText)
        }
    }

    // MARK: Small pieces

    private func agentBadge(_ agent: AgentKind) -> some View {
        Text(agent.displayName)
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(Palette.badge(for: agent)))
    }

    @ViewBuilder
    private func statusDot(_ status: SessionStatus) -> some View {
        if status == .waiting || status == .working {
            // Live sine pulse — scale swell, plus opacity breathing when waiting.
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                let pulse = (sin(context.date.timeIntervalSinceReferenceDate * 3.2) + 1) / 2
                Circle()
                    .fill(dotColor(status))
                    .frame(width: 9, height: 9)
                    .scaleEffect(1 + pulse * 0.18)
                    .opacity(status == .waiting ? 0.55 + pulse * 0.45 : 1)
            }
            .frame(width: 11, height: 11)
        } else {
            Circle()
                .fill(dotColor(status))
                .frame(width: 9, height: 9)
        }
    }

    private func dotColor(_ status: SessionStatus) -> Color {
        switch status {
        case .idle: return Color(white: 0.4)
        case .working: return Palette.green
        case .waiting: return Palette.orange
        case .done: return Palette.green
        case .error: return .red
        }
    }
}

/// Tiny pulsing dot next to the live-activity line.
struct WorkingPulse: View {
    @State private var on = false
    var body: some View {
        Circle()
            .fill(Palette.green)
            .frame(width: 5, height: 5)
            .opacity(on ? 1.0 : 0.25)
            .animation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true), value: on)
            .onAppear { on = true }
    }
}

// MARK: - Pixel sprite

/// Per-agent pixel creature (see AgentCreatures). Bobs gently while working or
/// waiting, sits still when idle/done. Coloured by the agent so the board has
/// identity; waiting overrides to orange so it still grabs the eye.
struct PixelSpriteView: View {
    let agent: AgentKind
    let status: SessionStatus
    /// `seed` is retained so call sites don't churn; the design no longer
    /// varies per session, only per agent.
    var seed: String = ""

    private static let tick: TimeInterval = 0.5
    /// A shared phase for every sprite on screen, so they redraw together
    /// (one Core Animation commit per cycle, not one per sprite).
    private static let epoch = Date(timeIntervalSinceReferenceDate: 0)

    private var animates: Bool { status == .working || status == .waiting }

    var body: some View {
        if animates {
            TimelineView(.periodic(from: Self.epoch, by: Self.tick)) { context in
                canvas(bob: Int(context.date.timeIntervalSinceReferenceDate / Self.tick) % 2 == 1)
            }
        } else {
            canvas(bob: false)
        }
    }

    private func canvas(bob: Bool) -> some View {
        let cols = AgentCreatures.cols(for: agent)
        let rows = AgentCreatures.rows(for: agent)
        let grid = AgentCreatures.grid(for: agent, frame: 0)
        let color = spriteColor
        return Canvas { ctx, size in
            let cell = min(size.width / CGFloat(cols), size.height / CGFloat(rows + 1))
            let xOff = (size.width - cell * CGFloat(cols)) / 2
            // A whole-body 1px lift on alternate frames — clean bob that works
            // for every silhouette, not a bottom-row shuffle.
            let yBase = (size.height - cell * CGFloat(rows)) / 2 + (bob ? -cell * 0.18 : 0)
            for r in 0..<rows {
                for c in 0..<cols where grid[r][c] {
                    let rect = CGRect(x: xOff + CGFloat(c) * cell,
                                      y: yBase + CGFloat(r) * cell,
                                      width: cell - 1, height: cell - 1)
                    ctx.fill(Path(rect), with: .color(color))
                }
            }
        }
    }

    private var spriteColor: Color {
        switch status {
        case .waiting: return Palette.orange           // alarm colour wins over identity
        case .idle, .done: return AgentCreatures.tint(for: agent).opacity(0.7)
        default: return AgentCreatures.tint(for: agent)
        }
    }
}
