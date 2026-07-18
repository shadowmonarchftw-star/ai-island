import AppKit

/// Sound alert only. System notification banners were deliberately dropped:
/// the island auto-expands on waiting, so a banner is redundant noise.
final class Notifier {
    func sessionNeedsInput(_ session: Session) {
        if !UserDefaults.standard.bool(forKey: "muted") {
            NSSound(named: "Glass")?.play()
        }
    }
}
