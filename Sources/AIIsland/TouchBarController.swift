import AppKit

/// Touch Bar surface: a persistent Control Strip button showing session state,
/// which expands into Allow/Deny for whatever needs you — approving without
/// your hands leaving the keyboard.
///
/// A plain NSTouchBar only appears while its app is frontmost, and AI Island
/// is an accessory app that never activates, so the Control Strip is the only
/// route. That requires private DFRFoundation entry points (the same ones Pock
/// and BetterTouchTool use). Everything here is resolved at runtime and fails
/// soft: on a Mac without a Touch Bar, or if Apple changes these symbols, the
/// app simply carries on without this surface.
final class TouchBarController: NSObject {
    static var enabled: Bool { UserDefaults.standard.bool(forKey: "showTouchBar") }

    /// Touch Bar hardware is gone from current Macs — only offer the toggle
    /// where the private framework actually loads.
    static var isSupported: Bool { PrivateDFR.shared.isAvailable }

    private let store: EventStore
    private let stripIdentifier = NSTouchBarItem.Identifier("local.ai-island.strip")
    private var stripItem: NSCustomTouchBarItem?
    private let stripButton = NSButton(title: "", target: nil, action: nil)
    private var modalShown = false
    /// The system drops third-party Control Strip items whenever it re-lays
    /// out the Touch Bar. Re-asserting is a cross-process call into
    /// TouchBarServer, so it is driven by the events that actually cause the
    /// loss — app activation and wake — rather than by a fast poll. A 4s timer
    /// here cost ~30% of a core in TouchBarServer around the clock.
    private var keepAlive: Timer?
    private var observers: [NSObjectProtocol] = []
    private var lastAssert = Date.distantPast
    /// Floor between re-asserts. App activations can arrive in bursts (an app
    /// launching activates several times); without this they would reproduce
    /// the very churn this change removes.
    private static let assertInterval: TimeInterval = 3

    init(store: EventStore) {
        self.store = store
        super.init()
    }

    // MARK: - Lifecycle

    func applyPreference() {
        guard Self.isSupported else { return }
        if Self.enabled { install() } else { remove() }
    }

    private func install() {
        guard stripItem == nil else {
            refresh()
            return
        }
        let item = NSCustomTouchBarItem(identifier: stripIdentifier)
        stripButton.bezelStyle = .rounded
        stripButton.target = self
        stripButton.action = #selector(stripTapped)
        item.view = stripButton
        stripItem = item
        Log.info("touch bar: installing control strip item")
        PrivateDFR.shared.addSystemTrayItem(item)
        PrivateDFR.shared.setControlStripPresence(stripIdentifier.rawValue, visible: true)
        startKeepAlive()
        refresh()
    }

    /// Re-adding is how the item reappears after the system has discarded it;
    /// presence alone is not always enough. Rate-limited.
    private func reassert(force: Bool = false) {
        guard Self.enabled, let item = stripItem, !modalShown else { return }
        guard force || Date().timeIntervalSince(lastAssert) >= Self.assertInterval else { return }
        lastAssert = Date()
        PrivateDFR.shared.addSystemTrayItem(item)
        PrivateDFR.shared.setControlStripPresence(stripIdentifier.rawValue, visible: true)
    }

    private func startKeepAlive() {
        stopKeepAlive()
        // Registration races the Control Strip's own layout at login/launch:
        // a single add is silently dropped. The old 4s poll only worked
        // because an early tick happened to land after layout settled. Re-add
        // on a short decaying burst instead — same effect, five calls instead
        // of one every four seconds forever.
        for delay in [0.5, 1.5, 3.0, 6.0, 12.0, 25.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.reassert(force: true)
            }
        }
        // Switching apps is what drops the item — the case you originally hit.
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification,
                     NSWorkspace.didWakeNotification] {
            observers.append(ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.reassert()
            })
        }
        // Safety net for anything the notifications miss (another app taking
        // the bar, a Control Strip re-layout with no activation change).
        keepAlive = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.reassert(force: true)
        }
    }

    private func stopKeepAlive() {
        keepAlive?.invalidate()
        keepAlive = nil
        let ws = NSWorkspace.shared.notificationCenter
        observers.forEach { ws.removeObserver($0) }
        observers.removeAll()
    }

    private func remove() {
        dismissModal()
        stopKeepAlive()
        guard let item = stripItem else { return }
        PrivateDFR.shared.setControlStripPresence(stripIdentifier.rawValue, visible: false)
        PrivateDFR.shared.removeSystemTrayItem(item)
        stripItem = nil
    }

    /// Repaint the Control Strip button from current board state.
    func refresh() {
        guard stripItem != nil else { return }
        let waiting = store.waitingCount
        let active = store.activeCount
        let title: String
        let colour: NSColor
        if waiting > 0 {
            title = "⚠ \(waiting)"
            colour = .systemOrange
        } else if active > 0 {
            title = "✳ \(active)"
            colour = .systemGreen
        } else {
            title = "✳"
            colour = .secondaryLabelColor
        }
        stripButton.attributedTitle = NSAttributedString(
            string: title,
            attributes: [.foregroundColor: colour,
                         .font: NSFont.systemFont(ofSize: 15, weight: .semibold)])
        if modalShown { presentModal() }   // keep the expanded bar in step
    }

    /// A session needs input — pop the expanded bar so Allow/Deny is one tap.
    func alert() {
        guard Self.enabled, Self.isSupported else { return }
        install()
        presentModal()
    }

    // MARK: - Expanded bar

    @objc private func stripTapped() {
        modalShown ? dismissModal() : presentModal()
    }

    private var urgent: Session? {
        store.sessions.first { $0.pending != nil }
            ?? store.sessions.first { $0.status == .waiting }
            ?? store.sessions.first { $0.status == .working }
            ?? store.sessions.first
    }

    private func presentModal() {
        let bar = NSTouchBar()
        bar.delegate = self
        if let session = urgent, let pending = session.pending {
            bar.defaultItemIdentifiers = pending.options.isEmpty
                ? [.label, .flexibleSpace, .allow, .deny, .dismiss]
                : [.label, .flexibleSpace, .answer, .dismiss]
            _ = pending
        } else {
            bar.defaultItemIdentifiers = [.label, .flexibleSpace, .dismiss]
        }
        PrivateDFR.shared.presentSystemModal(bar, identifier: stripIdentifier.rawValue)
        modalShown = true
    }

    private func dismissModal() {
        guard modalShown else { return }
        PrivateDFR.shared.dismissSystemModal()
        modalShown = false
    }

    // MARK: - Actions

    @objc private func allowTapped() {
        guard let pending = urgent?.pending else { return }
        store.resolve(requestID: pending.id, decision: .allow)
        dismissModal()
    }

    @objc private func denyTapped() {
        guard let pending = urgent?.pending else { return }
        store.resolve(requestID: pending.id, decision: .deny, reason: "Denied from Touch Bar")
        dismissModal()
    }

    /// Questions can't take free text here — answer with the first option or
    /// send the user to the agent.
    @objc private func answerTapped(_ sender: NSSegmentedControl) {
        guard let pending = urgent?.pending,
              sender.selectedSegment < pending.options.count else { return }
        let option = pending.options[sender.selectedSegment]
        store.resolve(requestID: pending.id, decision: .deny,
                      reason: "The user answered: \(option)")
        dismissModal()
    }

    @objc private func dismissTapped() { dismissModal() }
}

// MARK: - Item construction

private extension NSTouchBarItem.Identifier {
    static let label = NSTouchBarItem.Identifier("local.ai-island.label")
    static let allow = NSTouchBarItem.Identifier("local.ai-island.allow")
    static let deny = NSTouchBarItem.Identifier("local.ai-island.deny")
    static let answer = NSTouchBarItem.Identifier("local.ai-island.answer")
    static let dismiss = NSTouchBarItem.Identifier("local.ai-island.dismiss")
}

extension TouchBarController: NSTouchBarDelegate {
    func touchBar(_ touchBar: NSTouchBar,
                  makeItemForIdentifier identifier: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        let item = NSCustomTouchBarItem(identifier: identifier)
        switch identifier {
        case .label:
            let text: String
            if let s = urgent {
                if let p = s.pending {
                    let summary = p.summary.isEmpty ? p.toolName : "\(p.toolName): \(p.summary)"
                    text = "\(s.label) — \(summary)"
                } else {
                    text = "\(s.label) — \(s.currentActivity ?? s.status.rawValue)"
                }
            } else {
                text = "No active agent sessions"
            }
            let field = NSTextField(labelWithString: String(text.prefix(60)))
            field.font = .systemFont(ofSize: 14)
            field.lineBreakMode = .byTruncatingTail
            item.view = field

        case .allow:
            item.view = button("✓ Allow", colour: .systemGreen, action: #selector(allowTapped))

        case .deny:
            item.view = button("✕ Deny", colour: .systemRed, action: #selector(denyTapped))

        case .answer:
            let options = urgent?.pending?.options ?? []
            let seg = NSSegmentedControl(
                labels: options.map { String($0.prefix(18)) },
                trackingMode: .momentary, target: self,
                action: #selector(answerTapped(_:)))
            item.view = seg

        case .dismiss:
            item.view = button("Close", colour: .secondaryLabelColor,
                               action: #selector(dismissTapped))

        default:
            return nil
        }
        return item
    }

    private func button(_ title: String, colour: NSColor, action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        b.attributedTitle = NSAttributedString(
            string: title,
            attributes: [.foregroundColor: colour,
                         .font: NSFont.systemFont(ofSize: 15, weight: .semibold)])
        return b
    }
}

// MARK: - Private framework access

/// Runtime-resolved DFRFoundation + NSTouchBarItem entry points. Nothing here
/// is linked at build time, so a missing symbol degrades to "no Touch Bar"
/// instead of failing to launch.
private final class PrivateDFR {
    static let shared = PrivateDFR()

    private typealias SetPresenceFn = @convention(c) (CFString, Bool) -> Void
    private typealias ShowCloseBoxFn = @convention(c) (Bool) -> Void

    private var handle: UnsafeMutableRawPointer?
    private var setPresence: SetPresenceFn?
    private var showCloseBox: ShowCloseBoxFn?

    var isAvailable: Bool { setPresence != nil }

    private init() {
        handle = dlopen("/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation",
                        RTLD_NOW)
        guard let handle else { return }
        if let sym = dlsym(handle, "DFRElementSetControlStripPresenceForIdentifier") {
            setPresence = unsafeBitCast(sym, to: SetPresenceFn.self)
        }
        if let sym = dlsym(handle, "DFRSystemModalShowsCloseBoxWhenFrontMost") {
            showCloseBox = unsafeBitCast(sym, to: ShowCloseBoxFn.self)
            showCloseBox?(true)
        }
    }

    func setControlStripPresence(_ identifier: String, visible: Bool) {
        setPresence?(identifier as CFString, visible)
    }

    func addSystemTrayItem(_ item: NSTouchBarItem) {
        perform(on: NSTouchBarItem.self, selector: "addSystemTrayItem:", with: item)
    }

    func removeSystemTrayItem(_ item: NSTouchBarItem) {
        perform(on: NSTouchBarItem.self, selector: "removeSystemTrayItem:", with: item)
    }

    func presentSystemModal(_ bar: NSTouchBar, identifier: String) {
        let sel = NSSelectorFromString("presentSystemModalTouchBar:systemTrayItemIdentifier:")
        guard let cls = NSTouchBar.self as AnyObject as? NSObject.Type,
              cls.responds(to: sel) else {
            // Newer naming used on recent macOS releases.
            let alt = NSSelectorFromString("presentSystemModalFunctionBar:systemTrayItemIdentifier:")
            _ = (NSTouchBar.self as AnyObject).perform(alt, with: bar, with: identifier as NSString)
            return
        }
        _ = cls.perform(sel, with: bar, with: identifier as NSString)
    }

    func dismissSystemModal() {
        for name in ["dismissSystemModalTouchBar:", "dismissSystemModalFunctionBar:"] {
            let sel = NSSelectorFromString(name)
            if let cls = NSTouchBar.self as AnyObject as? NSObject.Type, cls.responds(to: sel) {
                _ = cls.perform(sel, with: nil)
                return
            }
        }
    }

    private func perform(on cls: AnyClass, selector name: String, with object: Any?) {
        let sel = NSSelectorFromString(name)
        guard let meta = cls as AnyObject as? NSObject.Type, meta.responds(to: sel) else {
            Log.info("touch bar: \(name) unavailable")
            return
        }
        _ = meta.perform(sel, with: object)
    }
}
