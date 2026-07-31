import AppKit
import Combine
import Foundation
import Observation

/// Main-thread session state. The HTTP server hops onto the main queue to
/// mutate it; SwiftUI observes it directly.
///
/// `@Observable` rather than `ObservableObject`: the old form fired
/// objectWillChange on every write, so a single agent event rebuilt the entire
/// panel body no matter how little of it actually changed. Observation tracks
/// which properties a view really reads, so a card whose data did not change is
/// left alone.
@Observable
final class EventStore {
    private(set) var sessions: [Session] = [] {
        didSet { scheduleNotify() }
    }

    /// Long enough to swallow a burst, short enough to feel instant.
    private static let notifyWindow: TimeInterval = 0.1
    private var notifyScheduled = false

    private func scheduleNotify() {
        guard !notifyScheduled else { return }
        notifyScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.notifyWindow) { [weak self] in
            self?.fireNotifications()
        }
    }

    /// Publish right now, for changes the user is waiting on (an approval
    /// appearing or being resolved) where 100ms of lag would be felt.
    private func notifyNow() { fireNotifications() }

    /// SwiftUI now observes property reads directly, so this only drives the
    /// non-SwiftUI surfaces — menu-bar icon, Touch Bar, panel geometry. Those
    /// stay coalesced: relaying out the panel on every single event was pure
    /// waste when a burst changes the same rows repeatedly.
    private func fireNotifications() {
        notifyScheduled = false
        onChange?()
        changeObservers.forEach { $0() }
    }

    /// Non-SwiftUI surfaces that need waking when the board changes. Observation
    /// replaced the objectWillChange publisher these used to subscribe to, and
    /// there is more than one of them, so they register here instead.
    @ObservationIgnored private var changeObservers: [() -> Void] = []

    func addChangeObserver(_ observe: @escaping () -> Void) {
        changeObservers.append(observe)
    }

    /// Fired when a session enters `waiting` (sound + panel auto-open).
    @ObservationIgnored var onWaiting: ((Session) -> Void)?
    /// Fired when a turn finishes — the agent produced a reply, or the session
    /// went `done`. Drives the optional voice callout.
    @ObservationIgnored var onTurnFinished: ((Session) -> Void)?
    /// Fired on any state change (menu-bar icon refresh).
    @ObservationIgnored var onChange: (() -> Void)?

    var waitingCount: Int { sessions.filter { $0.status == .waiting }.count }
    var activeCount: Int { sessions.count }

    // MARK: - Event ingestion (called on main queue by HTTPServer)

    /// Handles one normalized event. `respond` completes the held HTTP
    /// response; for non-blocking events it is called before returning.
    func handle(event: AgentEvent, respond: @escaping (Decision, String?) -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))

        let key = "\(event.agent.rawValue):\(event.sessionId)"
        if ignoredSessionIDs.contains(key) {
            respond(.none, nil)
            return
        }
        var session = sessions.first(where: { $0.id == key }) ?? Session(
            id: key,
            agent: event.agent,
            sessionId: event.sessionId,
            cwd: event.cwd ?? "",
            customLabel: nil,
            status: .idle,
            lastToolName: nil,
            lastActivity: Date(),
            terminalPid: nil,
            pending: nil
        )
        // If the user answered in the agent's own prompt instead of here, our
        // hook is still blocked and the card would sit forever. Any sign the
        // session moved on means that request is settled elsewhere: release
        // the held connection with no decision (never allow) and drop the card.
        if let stale = session.pending, Self.indicatesProgress(event) {
            Log.info("pending \(stale.id) settled in the agent — clearing stale card")
            stale.respond(.none, nil)
            session.pending = nil
            session.status = .working
            session.currentActivity = nil
        }

        if let cwd = event.cwd, !cwd.isEmpty { session.cwd = cwd }
        if let pid = event.terminalPid { session.terminalPid = pid }
        if let pid = event.agentPid { session.agentPid = pid }
        if let model = event.model, !model.isEmpty { session.model = prettyModelName(model) }
        // A hook has claimed this session, so drop any observed twin now rather
        // than showing the same agent twice until the next discovery poll.
        sessions.removeAll { other in
            guard other.observed, other.agent == session.agent else { return false }
            if let a = other.agentPid, let b = session.agentPid, a == b { return true }
            return !session.cwd.isEmpty && other.cwd == session.cwd
        }
        if let title = event.sessionTitle, !title.isEmpty { session.title = title }
        if let originStr = event.origin, let origin = SessionOrigin(rawValue: originStr) {
            session.origin = origin
        } else if session.origin == nil {
            // Hook-based CLI agents run in Warp per the project brief.
            session.origin = .warp
        }
        if let prompt = event.userPrompt, !prompt.isEmpty {
            session.lastUserPrompt = prompt
            session.lastAssistantReply = nil   // new turn begins
            session.status = .working
            session.currentActivity = "Thinking…"
            appendHistory(&session, kind: "prompt", text: prompt)
        }
        var turnFinished = false
        if let reply = event.assistantReply, !reply.isEmpty {
            session.lastAssistantReply = reply
            session.currentActivity = nil
            appendHistory(&session, kind: reply.hasPrefix("⚠︎") ? "error" : "reply", text: reply)
            turnFinished = true
        }
        if let tasks = event.tasks { session.tasks = tasks }
        if event.eventType == .toolStart || event.eventType == .permissionRequest,
           let tool = event.toolName {
            let summary = event.toolInputSummary ?? ""
            appendHistory(&session, kind: "tool", text: summary.isEmpty ? tool : "\(tool): \(summary)")
        }
        session.lastActivity = Date()

        var effectiveType = event.eventType
        // Server-side gating for Gemini: BeforeTool arrives as tool_start;
        // mutating tools are promoted to a blocking permission request.
        if event.agent == .gemini, event.eventType == .toolStart,
           let tool = event.toolName, geminiGatedTools.contains(tool) {
            effectiveType = .permissionRequest
        }

        switch effectiveType {
        case .sessionStart:
            session.status = .idle
            respond(.none, nil)

        case .sessionEnd:
            session.pending?.respond(.none, nil)
            sessions.removeAll { $0.id == key }
            respond(.none, nil)
            scheduleNotify()   // coalesced; see fireNotifications
            return

        case .toolStart:
            session.status = .working
            session.lastToolName = event.toolName
            session.currentActivity = Self.activityLine(
                tool: event.toolName ?? "", summary: event.toolInputSummary ?? "")
            respond(.none, nil)

        case .toolEnd:
            if session.status != .waiting { session.status = .working }
            respond(.none, nil)

        case .notification:
            switch event.status {
            case "done":
                // Never mask a live pending approval with "done".
                if session.pending == nil {
                    session.status = .done
                    session.currentActivity = nil
                    turnFinished = true
                }
            case "working":
                if session.pending == nil { session.status = .working }
            case "waiting":
                session.status = .waiting
                session.currentActivity = event.toolInputSummary?.isEmpty == false
                    ? event.toolInputSummary : "Waiting for your input"
            default: break
            }
            respond(.none, nil)

        case .permissionRequest:
            // A newer request supersedes any stale one.
            session.pending?.respond(.none, nil)
            let request = PendingRequest(
                id: UUID(),
                toolName: event.toolName ?? "unknown tool",
                summary: event.toolInputSummary ?? "",
                receivedAt: Date(),
                options: event.questionOptions ?? [],
                alwaysRule: event.alwaysRule,
                respond: respond
            )
            session.pending = request
            session.status = .waiting
            session.lastToolName = event.toolName
            session.currentActivity = "Waiting for your approval"
        }

        upsert(session)
        if session.status == .waiting, effectiveType == .permissionRequest || event.status == "waiting" {
            // An approval card must appear the instant it is asked for.
            notifyNow()
            onWaiting?(session)
        }
        // Not while waiting — a pending approval already gets its own alert.
        if turnFinished, session.pending == nil {
            onTurnFinished?(session)
        }
        scheduleNotify()   // coalesced; see fireNotifications
    }

    /// Adapter's HTTP connection dropped (hook timeout, agent quit) while a
    /// request was held — clear the stale pending state.
    func connectionDropped(requestID: UUID) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let idx = sessions.firstIndex(where: { $0.pending?.id == requestID }) else { return }
        sessions[idx].pending = nil
        sessions[idx].status = .working
        notifyNow()
        scheduleNotify()   // coalesced; see fireNotifications
    }

    // MARK: - UI actions

    func resolve(requestID: UUID, decision: Decision, reason: String? = nil,
                 source: String = #function) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let idx = sessions.firstIndex(where: { $0.pending?.id == requestID }),
              let pending = sessions[idx].pending else { return }
        // Audit line — useful when reconstructing who approved what.
        Log.info("resolve \(decision.rawValue) for \(requestID) via \(source)")
        pending.respond(decision, reason)
        sessions[idx].pending = nil
        sessions[idx].status = .working
        notifyNow()   // the click must feel immediate
        scheduleNotify()   // coalesced; see fireNotifications
    }

    func rename(sessionID: String, to label: String) {
        guard let idx = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        sessions[idx].customLabel = label.isEmpty ? nil : label
    }

    func remove(sessionID: String) {
        guard let idx = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        sessions[idx].pending?.respond(.none, nil)
        sessions.remove(at: idx)
        scheduleSave()
        scheduleNotify()   // coalesced; see fireNotifications
    }

    // MARK: - Persistent ignore list

    private(set) var ignoredSessionIDs: Set<String> =
        Set(UserDefaults.standard.stringArray(forKey: "ignoredSessions") ?? [])

    func ignore(sessionID: String) {
        ignoredSessionIDs.insert(sessionID)
        UserDefaults.standard.set(Array(ignoredSessionIDs), forKey: "ignoredSessions")
        remove(sessionID: sessionID)
    }

    func unignore(sessionID: String) {
        ignoredSessionIDs.remove(sessionID)
        UserDefaults.standard.set(Array(ignoredSessionIDs), forKey: "ignoredSessions")
    }

    /// First session currently waiting — target of global allow/deny shortcuts.
    var firstWaiting: Session? { sessions.first { $0.pending != nil } }

    // MARK: - Process discovery (read-only fallback layer)

    /// Agents seen running with no hook session behind them. Proof that hooks
    /// are not firing for that agent, which a config-file check cannot tell.
    private(set) var hooklessAgents: Set<AgentKind> = []

    /// Reconciles the observed-session rows with what `ps` currently sees.
    /// Hook-owned sessions are never created, mutated or removed here.
    func applyDiscovery(_ found: [DiscoveredAgent]) {
        dispatchPrecondition(condition: .onQueue(.main))
        let before = sessions.count

        // A hook session and a discovered process are the same session when
        // the transcript is named after the session id (exact), when the pid
        // matches, or — last resort, since the adapter's grandparent pid guess
        // can drift — when the cwd matches.
        func hookOwned(_ d: DiscoveredAgent) -> Bool {
            sessions.contains { s in
                guard !s.observed, s.agent == d.kind else { return false }
                if let hint = d.sessionHint, hint == s.sessionId { return true }
                if let pid = s.agentPid, pid == d.pid { return true }
                if let cwd = d.cwd, !cwd.isEmpty, s.cwd == cwd { return true }
                return false
            }
        }

        let unhooked = found.filter { !hookOwned($0) }
        let liveIDs = Set(unhooked.map { Self.observedID($0) })
        // Observation still notifies on a write that changes nothing, and this
        // runs every 3s, so it must not touch `sessions` unless something
        // genuinely moved. (Unconditional writes here cost ~10% of a core.)
        if sessions.contains(where: { $0.observed && !liveIDs.contains($0.id) }) {
            sessions.removeAll { $0.observed && !liveIDs.contains($0.id) }
        }

        for d in unhooked {
            let key = Self.observedID(d)
            guard !ignoredSessionIDs.contains(key) else { continue }
            let activity = d.lastWrite ?? Date()
            let status: SessionStatus = d.looksBusy ? .working : .idle
            if let idx = sessions.firstIndex(where: { $0.id == key }) {
                if sessions[idx].status != status { sessions[idx].status = status }
                // Sub-second drift isn't worth a relayout; the label shows minutes.
                if abs(sessions[idx].lastActivity.timeIntervalSince(activity)) > 1 {
                    sessions[idx].lastActivity = activity
                }
                if let cwd = d.cwd, !cwd.isEmpty, sessions[idx].cwd != cwd {
                    sessions[idx].cwd = cwd
                }
            } else {
                sessions.append(Session(
                    id: key, agent: d.kind, sessionId: "proc-\(d.pid)",
                    cwd: d.cwd ?? "", customLabel: nil, status: status,
                    lastToolName: nil, lastActivity: activity,
                    terminalPid: nil, pending: nil,
                    currentActivity: nil, agentPid: d.pid, observed: true))
            }
        }

        let missing = Set(unhooked.map(\.kind))
        if missing != hooklessAgents { hooklessAgents = missing }
        if sessions.count != before { scheduleNotify() }
    }

    private static func observedID(_ d: DiscoveredAgent) -> String {
        "\(d.kind.rawValue):proc-\(d.pid)"
    }

    // MARK: - Persistence (board survives app restarts)

    private struct PersistedHistoryItem: Codable {
        let kind: String
        let text: String
        let time: Date
    }

    private struct PersistedSession: Codable {
        let id: String
        let agent: String
        let sessionId: String
        let cwd: String
        let customLabel: String?
        let status: String
        let lastToolName: String?
        let lastActivity: Date
        let title: String?
        let lastUserPrompt: String?
        let lastAssistantReply: String?
        let tasks: [TaskItem]
        let origin: String?
        let agentPid: Int?
        var model: String?
        let history: [PersistedHistoryItem]
    }

    private static let persistPath: String = {
        if let dir = ProcessInfo.processInfo.environment["ISLAND_STATE_DIR"] {
            return dir + "/sessions.json"
        }
        return ("~/Library/Application Support/AIIsland/sessions.json" as NSString).expandingTildeInPath
    }()

    private var saveWork: DispatchWorkItem?

    /// Debounced snapshot; pending requests are intentionally not persisted
    /// (their HTTP connections die with the process).
    func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveNow() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    private func saveNow() {
        // Observed rows are derived from live processes — re-derived in
        // seconds on next launch, and misleading if restored stale.
        let items = sessions.filter { !$0.observed }.map { s in
            PersistedSession(
                id: s.id, agent: s.agent.rawValue, sessionId: s.sessionId,
                cwd: s.cwd, customLabel: s.customLabel,
                status: s.status.rawValue, lastToolName: s.lastToolName,
                lastActivity: s.lastActivity, title: s.title,
                lastUserPrompt: s.lastUserPrompt,
                lastAssistantReply: s.lastAssistantReply,
                tasks: s.tasks, origin: s.origin?.rawValue, agentPid: s.agentPid,
                model: s.model,
                history: s.history.map { PersistedHistoryItem(kind: $0.kind, text: $0.text, time: $0.time) }
            )
        }
        do {
            let dir = (Self.persistPath as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(items)
            try data.write(to: URL(fileURLWithPath: Self.persistPath), options: .atomic)
        } catch {
            Log.error("persist failed: \(error)")
        }
    }

    /// Restores sessions newer than 48h. Waiting becomes working (the held
    /// request is gone); liveness prunes dead ones shortly after.
    func restore() {
        guard let data = FileManager.default.contents(atPath: Self.persistPath),
              let items = try? JSONDecoder().decode([PersistedSession].self, from: data) else { return }
        let cutoff = Date().addingTimeInterval(-48 * 3600)
        for p in items where p.lastActivity > cutoff {
            guard let agent = AgentKind(rawValue: p.agent),
                  !ignoredSessionIDs.contains(p.id),
                  !sessions.contains(where: { $0.id == p.id }) else { continue }
            var status = SessionStatus(rawValue: p.status) ?? .idle
            if status == .waiting { status = .working }
            sessions.append(Session(
                id: p.id, agent: agent, sessionId: p.sessionId, cwd: p.cwd,
                customLabel: p.customLabel, status: status,
                lastToolName: p.lastToolName, lastActivity: p.lastActivity,
                terminalPid: nil, pending: nil, title: p.title,
                lastUserPrompt: p.lastUserPrompt,
                lastAssistantReply: p.lastAssistantReply, tasks: p.tasks,
                origin: p.origin.flatMap(SessionOrigin.init(rawValue:)),
                history: p.history.map { HistoryItem(kind: $0.kind, text: $0.text, time: $0.time) },
                currentActivity: nil, agentPid: p.agentPid, model: p.model
            ))
        }
        sessions.sort { $0.lastActivity > $1.lastActivity }
        scheduleNotify()   // coalesced; see fireNotifications
    }

    // MARK: - Liveness

    /// Evicts sessions whose backing process/app is gone. Hook sessions carry
    /// the agent's PID (kill-0 probe); watcher sessions follow their host
    /// app's NSRunningApplication presence.
    func startLivenessTimer() {
        // ISLAND_LIVENESS_FAST shortens the cycle for the smoke-test suite.
        let fast = ProcessInfo.processInfo.environment["ISLAND_LIVENESS_FAST"] != nil
        Timer.scheduledTimer(withTimeInterval: fast ? 2 : 10, repeats: true) { [weak self] _ in
            self?.evictDeadSessions(grace: fast ? 3 : 20)
        }
    }

    /// Finished sessions older than this are dropped even if their app is
    /// still open. Desktop-app sessions can't be proven dead while the app
    /// lives, so without this a done card lingers up to the 48h restore window.
    /// Never applies to working/waiting sessions.
    static let finishedTTL: TimeInterval = {
        let fast = ProcessInfo.processInfo.environment["ISLAND_LIVENESS_FAST"] != nil
        if let override = ProcessInfo.processInfo.environment["ISLAND_FINISHED_TTL"].flatMap(Double.init) {
            return override
        }
        return fast ? 12 : 2 * 3600
    }()

    private func evictDeadSessions(grace: TimeInterval) {
        dispatchPrecondition(condition: .onQueue(.main))
        var removed = false
        for session in sessions {
            // Grace period so brand-new sessions aren't judged mid-handshake.
            let idle = Date().timeIntervalSince(session.lastActivity)
            guard idle > grace else { continue }
            var dead = false
            if let pid = session.agentPid {
                dead = kill(pid_t(pid), 0) != 0 && errno == ESRCH
                if dead { Log.info("liveness: evicting \(session.id) (process gone)") }
            } else if idle > 300,   // host-app absence is a slow signal, not proof of death
                      let origin = session.origin,
                      [.codexDesktop, .antigravity, .antigravityIDE, .claudeDesktop].contains(origin),
                      let bundleID = origin.bundleID {
                dead = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
                if dead { Log.info("liveness: evicting \(session.id) (host app closed)") }
            }
            // Age out finished sessions the liveness probe can't retire. Only
            // done/idle — a live turn is never dropped no matter how long.
            if !dead, session.pending == nil,
               session.status == .done || session.status == .idle,
               idle > Self.finishedTTL {
                dead = true
                Log.info("liveness: aging out finished session \(session.id) (idle \(Int(idle))s)")
            }
            if dead {
                session.pending?.respond(.none, nil)
                sessions.removeAll { $0.id == session.id }
                removed = true
            }
        }
        if removed {
            scheduleSave()
            scheduleNotify()   // coalesced; see fireNotifications
        }
    }

    // MARK: - Debug/JSON dump for GET /sessions

    func snapshotJSON() -> Data {
        let items = sessions.map { s -> [String: Any] in
            var d: [String: Any] = [
                "id": s.id,
                "agent": s.agent.rawValue,
                "session_id": s.sessionId,
                "cwd": s.cwd,
                "label": s.label,
                "status": s.status.rawValue,
                "last_tool": s.lastToolName ?? NSNull(),
                "title": s.title ?? NSNull(),
                "activity": s.currentActivity ?? NSNull(),
                "origin": s.origin?.rawValue ?? NSNull(),
                "user_prompt": s.lastUserPrompt ?? NSNull(),
                "assistant_reply": (s.lastAssistantReply?.prefix(120)).map(String.init) ?? NSNull(),
                "model": s.model ?? NSNull(),
                "tasks": s.tasks.map { ["subject": $0.subject, "status": $0.status] },
            ]
            if let p = s.pending {
                d["pending"] = [
                    "request_id": p.id.uuidString,
                    "tool_name": p.toolName,
                    "summary": p.summary,
                ]
            }
            return d
        }
        return (try? JSONSerialization.data(withJSONObject: items, options: [.prettyPrinted])) ?? Data("[]".utf8)
    }

    /// "What the AI is doing" from a tool call, normalized across all four
    /// agents' tool vocabularies.
    static func activityLine(tool: String, summary: String) -> String {
        let t = tool.lowercased()
        let firstLine = summary.split(separator: "\n").first.map(String.init) ?? summary
        let short = String(firstLine.prefix(70))
        let file = (firstLine as NSString).lastPathComponent

        switch t {
        case "bash", "run_shell_command", "shell", "exec_command", "local_shell_call", "run_command":
            return short.isEmpty ? "Running a command" : "Running: \(short)"
        case "edit", "write", "write_file", "replace", "apply_patch", "code_action", "notebookedit":
            return file.isEmpty ? "Editing files" : "Editing \(file)"
        case "read", "read_file", "view_file", "read_many_files":
            return file.isEmpty ? "Reading files" : "Reading \(file)"
        case "grep", "grep_search", "search_file_content", "glob":
            return short.isEmpty ? "Searching code" : "Searching: \(short)"
        case "list_directory", "ls":
            return "Browsing files"
        case "webfetch", "web_fetch", "websearch", "web_search", "google_web_search":
            return "Fetching from the web"
        case "todowrite", "update_plan":
            return "Updating plan"
        case "task", "agent":
            return "Delegating to a subagent"
        case "generic":
            return short.isEmpty ? "Working…" : short
        default:
            return "Using \(tool)"
        }
    }

    /// Does this event mean the session carried on past a pending approval?
    /// A fresh permission request is excluded — that supersedes rather than
    /// settles, and is handled in its own branch.
    static func indicatesProgress(_ event: AgentEvent) -> Bool {
        switch event.eventType {
        case .toolStart, .toolEnd, .sessionEnd:
            return true
        case .notification:
            return event.status == "done" || event.userPrompt != nil
                || event.assistantReply != nil
        case .permissionRequest, .sessionStart:
            return false
        }
    }

    /// Consecutive same-kind non-tool entries collapse (streaming replies
    /// arrive in fragments); ring-buffered at 30.
    private func appendHistory(_ session: inout Session, kind: String, text: String) {
        let item = HistoryItem(kind: kind, text: String(text.prefix(400)), time: Date())
        if kind != "tool", let last = session.history.last, last.kind == kind {
            session.history[session.history.count - 1] = item
        } else {
            session.history.append(item)
        }
        if session.history.count > 30 {
            session.history.removeFirst(session.history.count - 30)
        }
    }

    private func upsert(_ session: Session) {
        if let idx = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[idx] = session
        } else {
            sessions.append(session)
        }
        scheduleSave()
    }
}
