import Foundation

struct UsageWindow: Equatable {
    let label: String          // "5h", "7d"
    let percent: Double        // 0–100 utilization
    let resetsAt: Date?
}

/// Per-agent usage/limit meters.
///  - Claude: the same OAuth usage endpoint `/usage` in Claude Code reads
///    (token from the login keychain item; macOS may show one consent prompt).
///  - Codex: `rate_limits` embedded in the newest rollout file's token_count
///    events — exact used_percent per window, no network call.
///  - Antigravity: no local or API source exists; deliberately absent.
final class UsageMonitor: ObservableObject {
    @Published private(set) var usage: [AgentKind: [UsageWindow]] = [:]
    /// Second Claude account signed into the Claude Desktop app, if present.
    /// The CLI account (above) authenticates by OAuth token; the desktop app
    /// uses a claude.ai web session we cannot query directly (Cloudflare bot
    /// wall), but the app writes its own usage samples to a plaintext file, so
    /// we read the latest one rather than calling any endpoint ourselves.
    @Published private(set) var appUsage: [UsageWindow]?

    private var timer: Timer?
    private let codexRoot = ("~/.codex/sessions" as NSString).expandingTildeInPath
    private let claudeAppUsageFile = ProcessInfo.processInfo.environment["ISLAND_CLAUDE_APP_USAGE"]
        ?? ("~/Library/Application Support/Claude/plan-usage-history.json" as NSString).expandingTildeInPath

    /// Docs renderer only — lets ISLAND_SHOT populate the meters without a
    /// keychain prompt or a network call. See main.swift.
    func setUsageForRender(_ value: [AgentKind: [UsageWindow]]) { usage = value }
    func setAppUsageForRender(_ value: [UsageWindow]?) { appUsage = value }

    func start() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    private func refresh() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let claude = self.fetchClaude()
            let codex = self.fetchCodex()
            let app = self.fetchClaudeApp()
            DispatchQueue.main.async {
                if let claude { self.usage[.claudeCode] = claude }
                if let codex { self.usage[.codex] = codex }
                self.appUsage = app   // may clear when the app goes stale/absent
            }
        }
    }

    // MARK: - Claude Desktop app (second account)

    /// Latest usage sample the Claude Desktop app cached to disk.
    ///
    /// The app records `{t, org, u:{fh, sd}}` every few minutes, where `fh` and
    /// `sd` are the five-hour and seven-day utilisation percentages — the same
    /// meters we show for the CLI account. Reading the newest sample needs no
    /// network, no cookie, and no keychain, so a second signed-in account shows
    /// up for free. A stale sample (app closed for hours) is dropped rather than
    /// shown, since an expired 5h window would mislead.
    private func fetchClaudeApp() -> [UsageWindow]? {
        guard let data = FileManager.default.contents(atPath: claudeAppUsageFile),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let samples = obj["samples"] as? [[String: Any]],
              let last = samples.last,
              let u = last["u"] as? [String: Any] else { return nil }
        // Drop anything older than the five-hour window it reports on.
        if let t = last["t"] as? Double {
            let age = Date().timeIntervalSince1970 - t / 1000
            if age > 5 * 3600 { return nil }
        }
        func pct(_ key: String) -> Double? { (u[key] as? NSNumber)?.doubleValue }
        var out: [UsageWindow] = []
        if let fh = pct("fh") { out.append(UsageWindow(label: "5h", percent: fh, resetsAt: nil)) }
        if let sd = pct("sd") { out.append(UsageWindow(label: "7d", percent: sd, resetsAt: nil)) }
        return out.isEmpty ? nil : out
    }

    // MARK: - Claude (OAuth usage endpoint)

    private func fetchClaude() -> [UsageWindow]? {
        guard let token = Self.keychainOAuthToken() else {
            // Silent failure here used to be indistinguishable from "no Claude
            // installed", which made a missing meter impossible to diagnose.
            Log.info("usage: no Claude Code OAuth token from keychain")
            return nil
        }
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.timeoutInterval = 15

        let sem = DispatchSemaphore(value: 0)
        var result: [UsageWindow]?
        URLSession.shared.dataTask(with: req) { data, resp, err in
            defer { sem.signal() }
            if let err { Log.info("usage: claude request failed — \(err.localizedDescription)") }
            if let code = (resp as? HTTPURLResponse)?.statusCode, code != 200 {
                Log.info("usage: claude endpoint HTTP \(code)")
            }
            guard let data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            func window(_ key: String, _ label: String) -> UsageWindow? {
                guard let w = obj[key] as? [String: Any],
                      let pct = w["utilization"] as? Double else { return nil }
                let reset = (w["resets_at"] as? String).flatMap { iso.date(from: $0) }
                return UsageWindow(label: label, percent: pct, resetsAt: reset)
            }
            result = [window("five_hour", "5h"), window("seven_day", "7d")].compactMap { $0 }
            if result?.isEmpty == true { result = nil }
        }.resume()
        sem.wait()
        return result
    }

    /// Claude Code's login token from the keychain. Read-only; never logged.
    private static func keychainOAuthToken() -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        proc.arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        do { try proc.run() } catch { return nil }
        proc.waitUntilExit()
        // 44 = item not found, 45/51 = denied. Worth distinguishing: a denial
        // means the keychain ACL no longer trusts us (re-signing the app can
        // do that), which looks identical to "Claude not installed" otherwise.
        guard proc.terminationStatus == 0 else {
            Log.info("usage: security exit \(proc.terminationStatus) reading Claude Code-credentials")
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = obj["claudeAiOauth"] as? [String: Any] else { return nil }
        return oauth["accessToken"] as? String
    }

    // MARK: - Codex (rollout rate_limits)

    private func fetchCodex() -> [UsageWindow]? {
        guard let newest = newestRollout() else { return nil }
        guard let handle = FileHandle(forReadingAtPath: newest) else { return nil }
        defer { try? handle.close() }
        let size = (try? FileManager.default.attributesOfItem(atPath: newest)[.size] as? NSNumber)?.uint64Value ?? 0
        let tail: UInt64 = 512 * 1024
        handle.seek(toFileOffset: size > tail ? size - tail : 0)
        guard let data = try? handle.readToEnd(),
              let text = String(data: data, encoding: .utf8) else { return nil }

        for line in text.split(separator: "\n").reversed() {
            guard line.contains("\"rate_limits\"") else { continue }
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let payload = obj["payload"] as? [String: Any],
                  let limits = payload["rate_limits"] as? [String: Any] else { continue }
            var out: [UsageWindow] = []
            for key in ["primary", "secondary"] {
                guard let w = limits[key] as? [String: Any],
                      let pct = w["used_percent"] as? Double,
                      let minutes = w["window_minutes"] as? Int else { continue }
                let label = minutes < 1440 ? "\(minutes / 60)h" : "\(minutes / 1440)d"
                let reset = (w["resets_at"] as? Int).map { Date(timeIntervalSince1970: TimeInterval($0)) }
                out.append(UsageWindow(label: label, percent: pct, resetsAt: reset))
            }
            return out.isEmpty ? nil : out
        }
        return nil
    }

    private func newestRollout() -> String? {
        let fm = FileManager.default
        guard let en = fm.enumerator(atPath: codexRoot) else { return nil }
        var newest: (String, Date)?
        for case let rel as String in en {
            guard rel.hasSuffix(".jsonl"), rel.contains("rollout-") else { continue }
            let full = (codexRoot as NSString).appendingPathComponent(rel)
            if let m = (try? fm.attributesOfItem(atPath: full)[.modificationDate]) as? Date,
               newest == nil || m > newest!.1 {
                newest = (full, m)
            }
        }
        return newest?.0
    }
}
