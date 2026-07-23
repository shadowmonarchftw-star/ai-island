import AVFoundation
import Foundation

/// Optional spoken callout when an agent finishes a turn, using the built-in
/// macOS speech synthesizer — entirely local, nothing leaves the Mac (unlike
/// the cloud-TTS products this borrows the idea from). Each agent gets a
/// distinct system voice so you can tell who finished without looking. Off by
/// default; toggled in Settings.
final class VoiceController {
    static var enabled: Bool { UserDefaults.standard.bool(forKey: "voiceCallouts") }

    private let synth = AVSpeechSynthesizer()
    /// English system voices, assigned per agent so each sounds different.
    private let voices: [AVSpeechSynthesisVoice]

    init() {
        let all = AVSpeechSynthesisVoice.speechVoices()
        let english = all.filter { $0.language.hasPrefix("en") }
        // Prefer the higher-quality voices when the user has them installed.
        let ranked = english.sorted { a, b in a.quality.rawValue > b.quality.rawValue }
        voices = ranked.isEmpty ? all : ranked
    }

    /// Speak a short callout for a finished turn. Safe to call on any thread.
    func announce(_ session: Session) {
        guard Self.enabled, !voices.isEmpty else { return }
        let utterance = AVSpeechUtterance(string: Self.phrase(for: session))
        utterance.voice = voice(for: session.agent)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // Don't stack callouts if several land at once.
            if self.synth.isSpeaking { self.synth.stopSpeaking(at: .word) }
            self.synth.speak(utterance)
        }
    }

    private func voice(for agent: AgentKind) -> AVSpeechSynthesisVoice? {
        guard !voices.isEmpty else { return nil }
        let idx = abs(agent.rawValue.hashValue) % voices.count
        return voices[idx]
    }

    /// "<folder> — <short reply>", or "<folder> finished" when there's no reply.
    /// The reply is trimmed hard so a callout is a sentence, not an essay.
    static func phrase(for session: Session) -> String {
        let who = session.label
        guard let reply = session.lastAssistantReply, !reply.isEmpty else {
            return "\(who) finished"
        }
        let clean = reply
            .replacingOccurrences(of: "⚠︎", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // First sentence, capped, so it reads as a heads-up rather than a recital.
        let firstSentence = clean.split(whereSeparator: { ".!?\n".contains($0) }).first.map(String.init) ?? clean
        let capped = firstSentence.count > 140 ? String(firstSentence.prefix(140)) + "…" : firstSentence
        return "\(who). \(capped)"
    }
}
