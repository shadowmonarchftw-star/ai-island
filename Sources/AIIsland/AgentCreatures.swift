import SwiftUI

/// Original pixel creatures, one per agent — hand-drawn, not random, and not
/// anyone's trademarked mascot. Each has a distinct silhouette so you can read
/// the agent from the shape, and is tinted with the agent's brand-ish colour.
/// Eyes are empty cells: they read as eyes against the dark card behind.
enum AgentCreatures {
    /// 9 wide × 8 tall. "#" = lit, "." = empty. A second frame gives a small
    /// idle/walk wobble; nil means reuse frame 0.
    private static let art: [AgentKind: [String]] = [
        // Claude — chunky coral critter: flat rounded top, two bar eyes, four
        // stubby legs. Matches Claude Code's own terminal mascot.
        .claudeCode: [
            ".#######.",
            "#########",
            "##..#..##",
            "##..#..##",
            "#########",
            "#########",
            "#########",
            ".#.#.#.#.",
        ],
        // Codex — boxy robot, single antenna, blocky shoulders (blue).
        .codex: [
            "....#....",
            "..#####..",
            ".#######.",
            ".##.#.##.",
            ".#######.",
            ".#######.",
            ".#.#.#.#.",
            ".#.....#.",
        ],
        // Gemini — twin humps (the "twins"), sparkle eyes (violet).
        .gemini: [
            ".##...##.",
            ".###.###.",
            ".#######.",
            ".#######.",
            ".##.#.##.",
            ".#######.",
            ".#.....#.",
            ".#.....#.",
        ],
        // Antigravity — floating orb, no feet, levitation dots below (teal).
        .antigravity: [
            "..#####..",
            ".#######.",
            "##.###.##",
            ".#######.",
            ".#######.",
            "..#####..",
            ".........",
            ".#.#.#.#.",
        ],
        // Cursor — the pointer arrow, minimal (grey).
        .cursor: [
            "#........",
            "##.......",
            "###......",
            "####.....",
            "#####....",
            "######...",
            "##.###...",
            "....##...",
        ],
        // OpenCode — a face framed by brackets, "[ ]" (amber).
        .openCode: [
            "##.....##",
            "#.......#",
            "#.#####.#",
            "#.##.##.#",
            "#.#####.#",
            "#.#####.#",
            "#.......#",
            "##.....##",
        ],
        // Grok — an X-cross critter with eyes (nods to xAI, pale slate).
        .grok: [
            "##.....##",
            ".##...##.",
            "..##.##..",
            "...###...",
            "..##.##..",
            ".##.#.##.",
            "##..#..##",
            "#.......#",
        ],
    ]

    /// Second frame: a subtle bob (shift the feet / bottom row) so working
    /// creatures feel alive without redrawing the whole body.
    static func grid(for agent: AgentKind, frame: Int) -> [[Bool]] {
        let rows = art[agent] ?? art[.claudeCode]!
        var g = rows.map { row in row.map { $0 == "#" } }
        if frame == 1, g.count >= 2 {
            // Nudge the bottom row's lit cells sideways for a little wobble.
            let last = g.count - 1
            g[last] = Array(g[last].dropFirst()) + [g[last].first ?? false]
        }
        return g
    }

    static func cols(for agent: AgentKind) -> Int { (art[agent] ?? art[.claudeCode]!)[0].count }
    static func rows(for agent: AgentKind) -> Int { (art[agent] ?? art[.claudeCode]!).count }

    /// Brand-ish tint per agent, brightened for the lit pixels.
    static func tint(for agent: AgentKind) -> Color {
        switch agent {
        case .claudeCode: return Color(red: 0.95, green: 0.55, blue: 0.30)
        case .codex:      return Color(red: 0.45, green: 0.62, blue: 1.00)
        case .gemini:     return Color(red: 0.62, green: 0.50, blue: 0.98)
        case .antigravity:return Color(red: 0.25, green: 0.80, blue: 0.72)
        case .cursor:     return Color(red: 0.70, green: 0.72, blue: 0.78)
        case .openCode:   return Color(red: 0.95, green: 0.72, blue: 0.30)
        case .grok:       return Color(red: 0.82, green: 0.84, blue: 0.90)
        }
    }
}
