import Foundation

struct HealthItem: Identifiable {
    let id: String        // agent name
    let ok: Bool
    let detail: String
}

/// Checks that each agent's config actually points at our adapters and the
/// adapters exist. Would have caught the Codex feature-flag gap automatically.
enum HookHealth {
    /// Repo root, resolved at compile time (this is a locally-built app).
    static let repoRoot: String = {
        var url = URL(fileURLWithPath: #filePath)   // …/Sources/AIIsland/HookHealth.swift
        for _ in 0..<3 { url.deleteLastPathComponent() }
        return url.path
    }()

    static func check() -> [HealthItem] {
        let home = NSHomeDirectory()
        var items: [HealthItem] = []

        items.append(jsonConfigCheck(
            agent: "Claude Code",
            configPath: home + "/.claude/settings.json",
            adapterName: "adapter-claude.sh"))

        var codex = jsonConfigCheck(
            agent: "Codex CLI",
            configPath: home + "/.codex/hooks.json",
            adapterName: "adapter-codex.sh")
        if codex.ok, !codexFeatureFlagEnabled(home: home) {
            codex = HealthItem(id: codex.id, ok: false,
                               detail: "hooks wired but [features] hooks = true missing in config.toml — Codex ignores them")
        }
        items.append(codex)

        items.append(jsonConfigCheck(
            agent: "Gemini CLI",
            configPath: home + "/.gemini/settings.json",
            adapterName: "adapter-gemini.sh"))

        items.append(jsonConfigCheck(
            agent: "Cursor",
            configPath: home + "/.cursor/hooks.json",
            adapterName: "adapter-cursor.sh"))

        let plugin = home + "/.config/opencode/plugins/ai-island.js"
        items.append(HealthItem(
            id: "OpenCode",
            ok: FileManager.default.fileExists(atPath: plugin),
            detail: FileManager.default.fileExists(atPath: plugin)
                ? "plugin installed" : "plugin not installed (run installer)"))

        // Grok only shows if it's installed; skip the check otherwise so it
        // isn't flagged red on machines without Grok.
        let grokHome = ProcessInfo.processInfo.environment["GROK_HOME"] ?? (home + "/.grok")
        if FileManager.default.fileExists(atPath: grokHome) {
            let grokHook = grokHome + "/hooks/ai-island.json"
            let ok = FileManager.default.fileExists(atPath: grokHook)
            items.append(HealthItem(
                id: "Grok",
                ok: ok,
                detail: ok ? "hook installed (monitor-only — Grok always-approves)"
                           : "hook not installed (run installer)"))
        }

        return items
    }

    private static func jsonConfigCheck(agent: String, configPath: String, adapterName: String) -> HealthItem {
        let fm = FileManager.default
        guard let data = fm.contents(atPath: configPath),
              let text = String(data: data, encoding: .utf8) else {
            return HealthItem(id: agent, ok: false, detail: "no config at \(configPath) (run installer)")
        }
        guard text.contains(adapterName) else {
            return HealthItem(id: agent, ok: false, detail: "our hook entries missing (run installer)")
        }
        // Extract the adapter path from the config and confirm it's runnable.
        let adapterPath = repoRoot + "/adapters/" + adapterName
        guard fm.isExecutableFile(atPath: adapterPath) || adapterInConfigExists(text: text, name: adapterName) else {
            return HealthItem(id: agent, ok: false, detail: "adapter script missing or not executable")
        }
        if (try? JSONSerialization.jsonObject(with: data)) == nil {
            return HealthItem(id: agent, ok: false, detail: "config is not valid JSON")
        }
        return HealthItem(id: agent, ok: true, detail: "hooks wired")
    }

    private static func adapterInConfigExists(text: String, name: String) -> Bool {
        // Config may point at a copied location (~/.aiisland/adapters from the
        // dmg installer); accept any referenced path that exists.
        for line in text.split(separator: "\"") where line.contains(name) {
            let candidate = line.replacingOccurrences(of: "'", with: "")
            if FileManager.default.isExecutableFile(atPath: candidate) { return true }
        }
        return false
    }

    private static func codexFeatureFlagEnabled(home: String) -> Bool {
        guard let text = try? String(contentsOfFile: home + "/.codex/config.toml", encoding: .utf8) else {
            return false
        }
        var inFeatures = false
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { inFeatures = line == "[features]" }
            else if inFeatures, line.contains("=") {
                let parts = line.split(separator: "=", maxSplits: 1)
                let key = parts[0].trimmingCharacters(in: .whitespaces)
                if (key == "hooks" || key == "codex_hooks"),
                   parts.count > 1, parts[1].trimmingCharacters(in: .whitespaces).lowercased() == "true" {
                    return true
                }
            }
        }
        return false
    }
}
