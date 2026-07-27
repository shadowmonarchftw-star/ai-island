import Foundation

enum AgentKind: String, Codable, CaseIterable {
    case claudeCode = "claude-code"
    case codex = "codex"
    case gemini = "gemini"
    case antigravity = "antigravity"
    case cursor = "cursor"
    case openCode = "opencode"
    case grok = "grok"

    var displayName: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        case .gemini: return "Gemini"
        case .antigravity: return "Antigravity"
        case .cursor: return "Cursor"
        case .openCode: return "OpenCode"
        case .grok: return "Grok"
        }
    }

    var glyph: String {
        switch self {
        case .claudeCode: return "✳"
        case .codex: return "⌘"
        case .gemini: return "✦"
        case .antigravity: return "◒"
        case .cursor: return "▮"
        case .openCode: return "○"
        case .grok: return "𝕏"
        }
    }
}

enum EventType: String, Codable {
    case permissionRequest = "permission_request"
    case toolStart = "tool_start"
    case toolEnd = "tool_end"
    case notification = "notification"
    case sessionStart = "session_start"
    case sessionEnd = "session_end"
}

struct TaskItem: Codable, Equatable {
    let subject: String
    /// "done" | "in_progress" | "open"
    let status: String
}

/// Which app hosts the session — target of click-to-open. Adapters detect
/// terminals from their own environment (TERM_PROGRAM et al.), so any
/// terminal/IDE the agent runs in becomes the jump target, not just Warp.
enum SessionOrigin: String, Codable {
    case warp
    case codexDesktop = "codex-desktop"
    case antigravity
    case antigravityIDE = "antigravity-ide"
    case iterm
    case appleTerminal = "terminal"
    case ghostty
    case vscode
    case cursor
    case wezterm
    case jetbrains
    case claudeDesktop = "claude-desktop"
    case ssh

    var bundleID: String? {
        switch self {
        case .warp: return "dev.warp.Warp-Stable"
        case .codexDesktop: return "com.openai.codex"
        case .antigravity: return "com.google.antigravity"
        case .antigravityIDE: return "com.google.antigravity-ide"
        case .iterm: return "com.googlecode.iterm2"
        case .appleTerminal: return "com.apple.Terminal"
        case .ghostty: return "com.mitchellh.ghostty"
        case .vscode: return "com.microsoft.VSCode"
        case .claudeDesktop: return "com.anthropic.claudefordesktop"
        case .cursor, .wezterm, .jetbrains: return nil   // activate by name
        case .ssh: return nil   // remote session — no local app to open
        }
    }

    var appName: String {
        switch self {
        case .warp: return "Warp"
        case .codexDesktop: return "ChatGPT"
        case .antigravity: return "Antigravity"
        case .antigravityIDE: return "Antigravity IDE"
        case .iterm: return "iTerm"
        case .appleTerminal: return "Terminal"
        case .ghostty: return "Ghostty"
        case .vscode: return "Visual Studio Code"
        case .cursor: return "Cursor"
        case .wezterm: return "WezTerm"
        case .jetbrains: return "IntelliJ IDEA"
        case .claudeDesktop: return "Claude"
        case .ssh: return "Remote (SSH)"
        }
    }
}

/// One entry in a session's rolling activity timeline.
struct HistoryItem: Identifiable {
    let id = UUID()
    /// "prompt" | "reply" | "tool" | "error"
    let kind: String
    let text: String
    let time: Date
}

/// Normalized event POSTed by adapter scripts to /event.
struct AgentEvent: Codable {
    let agent: AgentKind
    let sessionId: String
    let eventType: EventType
    var toolName: String?
    var toolInputSummary: String?
    var cwd: String?
    var terminalPid: Int?
    var timestamp: String?
    /// Adapter hint: "waiting" | "done" — used by notification events.
    var status: String?
    var sessionTitle: String?
    var userPrompt: String?
    var assistantReply: String?
    var tasks: [TaskItem]?
    var origin: String?
    /// PID of the agent process (hook adapters send their grandparent).
    var agentPid: Int?
    /// For question-type requests: selectable option labels.
    var questionOptions: [String]?
    /// Raw model id the agent is running (e.g. "claude-opus-4-8", "gpt-5.5").
    var model: String?
    /// Human-readable rule an "Always allow" would persist, e.g.
    /// "Bash(git clone:*)". Absent when the agent has no always-allow path.
    var alwaysRule: String?

    enum CodingKeys: String, CodingKey {
        case agent
        case sessionId = "session_id"
        case eventType = "event_type"
        case toolName = "tool_name"
        case toolInputSummary = "tool_input_summary"
        case cwd
        case terminalPid = "terminal_pid"
        case timestamp
        case status
        case sessionTitle = "session_title"
        case userPrompt = "user_prompt"
        case assistantReply = "assistant_reply"
        case tasks
        case origin
        case agentPid = "agent_pid"
        case questionOptions = "question_options"
        case model
        case alwaysRule = "always_rule"
    }
}

/// Turns a raw model id into a short label: "claude-opus-4-8" → "Opus 4.8",
/// "claude-sonnet-5" → "Sonnet 5", "gpt-5.5" → "GPT-5.5", "gemini-2.5-pro" →
/// "Gemini 2.5 Pro". Unknown shapes are lightly cleaned rather than dropped.
func prettyModelName(_ raw: String) -> String {
    let id = raw.lowercased()
    func ver(_ s: Substring) -> String { s.replacingOccurrences(of: "-", with: ".") }

    if id.hasPrefix("claude") {
        for family in ["opus", "sonnet", "haiku"] where id.contains(family) {
            // grab the digits after the family name, e.g. opus-4-8 → 4.8
            if let r = id.range(of: family) {
                let tail = id[r.upperBound...].drop { !$0.isNumber }
                let digits = tail.prefix { $0.isNumber || $0 == "-" || $0 == "." }
                let num = digits.isEmpty ? "" : " " + ver(digits)
                return family.capitalized + num
            }
        }
        return raw
    }
    if id.hasPrefix("gpt") || id.hasPrefix("o1") || id.hasPrefix("o3") || id.hasPrefix("codex") {
        return raw.uppercased().replacingOccurrences(of: "CODEX-", with: "")
    }
    if id.hasPrefix("gemini") || id.hasPrefix("grok") {
        return raw.split(separator: "-").map { $0.count <= 2 ? $0.uppercased() : $0.capitalized }
            .joined(separator: " ")
    }
    return raw
}

enum Decision: String {
    case allow
    /// Allow, and persist a narrow rule so the same request stops asking.
    /// The rule text is computed by the adapter (it alone sees the raw tool
    /// input) and shown on the button, so nothing is granted unseen.
    case allowAlways = "allow_always"
    case deny
    /// No opinion — adapter emits nothing, agent's normal flow continues.
    case none
}

struct DecisionResponse: Codable {
    let decision: String
    var reason: String?
}

enum SessionStatus: String {
    case idle
    case working
    case waiting
    case done
    case error
}

struct PendingRequest: Identifiable {
    let id: UUID
    let toolName: String
    let summary: String
    let receivedAt: Date
    /// Question-type requests carry selectable option labels.
    var options: [String] = []
    /// Rule an "Always allow" would persist, e.g. "Bash(git clone:*)". Nil
    /// hides the button — never offer a grant we cannot name.
    var alwaysRule: String?
    /// Completes the held HTTP response. Thread-safe to call once.
    let respond: (Decision, String?) -> Void
}

struct Session: Identifiable {
    let id: String              // "\(agent.rawValue):\(sessionId)"
    let agent: AgentKind
    let sessionId: String
    var cwd: String
    var customLabel: String?
    var status: SessionStatus
    var lastToolName: String?
    var lastActivity: Date
    var terminalPid: Int?
    var pending: PendingRequest?
    var title: String?
    var lastUserPrompt: String?
    var lastAssistantReply: String?
    var tasks: [TaskItem] = []
    var origin: SessionOrigin?
    var history: [HistoryItem] = []
    /// Human-readable "what the AI is doing right now" line.
    var currentActivity: String?
    var agentPid: Int?
    /// Short model label, e.g. "Opus 4.8" — nil until an agent reports it.
    var model: String? = nil
    /// Found by process discovery rather than reported by a hook. Read-only:
    /// never carries a pending request, never persisted. See ProcessDiscovery.
    var observed: Bool = false

    /// Multi-step progress: (stepNumber, totalSteps, subject) of the task
    /// currently in progress, if the agent published a plan.
    var currentStep: (index: Int, total: Int, subject: String)? {
        guard let cur = tasks.first(where: { $0.status == "in_progress" }) else { return nil }
        let done = tasks.filter { $0.status == "done" }.count
        return (done + 1, tasks.count, cur.subject)
    }

    var label: String {
        if let customLabel, !customLabel.isEmpty { return customLabel }
        let base = (cwd as NSString).lastPathComponent
        return base.isEmpty ? sessionId.prefix(8).description : base
    }

    var relativeTime: String {
        let s = Int(-lastActivity.timeIntervalSinceNow)
        if s < 60 { return "now" }
        if s < 3600 { return "\(s / 60)m" }
        if s < 86400 { return "\(s / 3600)h\((s % 3600) / 60)m" }
        return "\(s / 86400)d"
    }
}

/// Gemini has no PermissionRequest hook; the server gates these mutating
/// tools at BeforeTool and passes everything else through untouched.
let geminiGatedTools: Set<String> = ["run_shell_command", "write_file", "replace"]
