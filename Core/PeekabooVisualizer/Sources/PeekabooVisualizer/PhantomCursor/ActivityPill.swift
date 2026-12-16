import AppKit
import PeekabooFoundation
import QuartzCore

/// Where the pill is drawn. The real surface is a click-through overlay panel; tests use a fake.
@MainActor
protocol ActivityPillSurface: AnyObject {
    func show(text: String)
    func hide()
}

/// Shows "Peekaboo is active" while any action runs and hides it `linger` seconds after the last one ends.
/// Each action has an ID: an end closes only its own action, and each action has its own watchdog, so an action
/// that never reports its end (the server was killed mid-action) expires alone. The text names the app of the
/// most recent running action that has one.
@MainActor
final class ActivityPillController {
    static let linger: TimeInterval = 1.5
    static let watchdog: TimeInterval = 120
    static let title = "Peekaboo is active"
    /// How soon a hidden pill tries again to appear while a capture holds the lock.
    static let showRetry: TimeInterval = 0.02

    /// Runs `show` only while holding the overlay capture lock exclusively; false while a capture runs.
    typealias ShowGate = @MainActor (() -> Void) -> Bool

    static let captureLockGate: ShowGate = { show in
        guard let lock = OverlayCaptureLock.tryBeginShowing() else { return false }
        defer { OverlayCaptureLock.end(lock) }
        show()
        return true
    }

    final class Cancellation {
        private(set) var isCancelled = false
        func cancel() {
            self.isCancelled = true
        }
    }

    typealias Schedule = @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Cancellation

    private struct Action {
        let order: Int
        let label: String?
        let watchdog: Cancellation
    }

    private let surface: any ActivityPillSurface
    private let schedule: Schedule
    private let gate: ShowGate
    private var isShown = false
    private var showRetryWork: Cancellation?
    private var suppression: Cancellation?
    /// True from the last action's end until the linger hides the pill: the pill still shows then.
    private var lingering = false
    private var lastText = ActivityPillController.title

    private var shouldShow: Bool {
        self.isRunning || self.lingering
    }

    private var actions: [String: Action] = [:]
    private var nextOrder = 0
    private var hideWork: Cancellation?

    var isRunning: Bool {
        !self.actions.isEmpty
    }

    init(
        surface: any ActivityPillSurface,
        schedule: @escaping Schedule,
        gate: @escaping ShowGate = ActivityPillController.captureLockGate)
    {
        self.surface = surface
        self.schedule = schedule
        self.gate = gate
    }

    /// Starts action `id`, or refreshes its watchdog when it is already running.
    func begin(id: String, label: String?) {
        self.hideWork?.cancel()
        self.hideWork = nil
        self.lingering = false
        let previous = self.actions[id]
        previous?.watchdog.cancel()
        let watchdog = self.schedule(Self.watchdog) { [weak self] in
            self?.finish(id)
        }
        let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.nextOrder += 1
        self.actions[id] = Action(
            order: previous?.order ?? self.nextOrder,
            label: trimmed.flatMap { $0.isEmpty ? nil : String($0.prefix(48)) },
            watchdog: watchdog)
        self.present()
    }

    /// Shows the current text. A pill on screen updates at once; a hidden one appears only under the capture lock
    /// (never during a capture) and tries again shortly while a capture runs.
    private func present() {
        guard self.suppression == nil else { return }
        if self.isRunning { self.lastText = self.text }
        guard !self.isShown else {
            self.surface.show(text: self.lastText)
            return
        }
        self.showRetryWork?.cancel()
        self.showRetryWork = nil
        let shown = self.gate { [self] in
            self.surface.show(text: self.lastText)
        }
        if shown {
            self.isShown = true
        } else {
            self.showRetryWork = self.schedule(Self.showRetry) { [weak self] in
                guard let self, self.shouldShow else { return }
                self.present()
            }
        }
    }

    /// Hides the pill at once for a capture that cannot exclude windows, for at most `lease` seconds; it stays
    /// hidden until ``release()`` or the lease ends, then comes back if actions still run.
    func suppress(for lease: TimeInterval) {
        self.suppression?.cancel()
        self.suppression = self.schedule(lease) { [weak self] in
            self?.release()
        }
        self.showRetryWork?.cancel()
        self.showRetryWork = nil
        if self.isShown {
            self.isShown = false
            self.surface.hide()
        }
    }

    func release() {
        guard let suppression else { return }
        suppression.cancel()
        self.suppression = nil
        if self.shouldShow { self.present() }
    }

    /// Ends action `id`; an unknown or already expired ID changes nothing.
    func end(id: String) {
        self.finish(id)
    }

    private func finish(_ id: String) {
        guard let action = self.actions.removeValue(forKey: id) else { return }
        action.watchdog.cancel()
        if self.actions.isEmpty {
            self.hideWork?.cancel()
            self.lingering = true
            self.hideWork = self.schedule(Self.linger) { [weak self] in
                guard let self, self.actions.isEmpty else { return }
                self.lingering = false
                self.showRetryWork?.cancel()
                self.isShown = false
                self.surface.hide()
            }
        } else {
            self.present()
        }
    }

    private var text: String {
        let label = self.actions.values.filter { $0.label != nil }.max { $0.order < $1.order }?.label
        return label.map { "\(Self.title) · \($0)" } ?? Self.title
    }

    static func dispatchSchedule(_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) -> Cancellation {
        let token = Cancellation()
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            MainActor.assumeIsolated {
                guard !token.isCancelled else { return }
                work()
            }
        }
        return token
    }
}

/// The pill on screen: a click-through, never-activating panel at the top centre of the menu-bar screen. It
/// shares the overlay window title, so Peekaboo's captures exclude it, and it is shown on every Space and over
/// full-screen apps.
@MainActor
final class ActivityPillPanelSurface: ActivityPillSurface {
    enum Metrics {
        static let height: CGFloat = 26
        static let padding: CGFloat = 14
        static let topGap: CGFloat = 6
    }

    let panel = ActivityPillPanelSurface.makePanel()
    private let pill = CALayer()
    /// A layer, not a text field: it adds no accessibility element (the cursor's label is drawn the same way).
    private let text = CATextLayer()
    private let font = NSFont.systemFont(ofSize: 12, weight: .medium)

    init() {
        self.pill.backgroundColor = NSColor(srgbRed: 0.067, green: 0.075, blue: 0.094, alpha: 0.88).cgColor
        self.pill.borderColor = PhantomCursorRenderer.Palette.accent.cgColor
        self.pill.borderWidth = 1
        self.pill.cornerRadius = Metrics.height / 2
        self.pill.frame = CGRect(x: 0, y: 0, width: 10, height: Metrics.height)
        self.text.font = self.font
        self.text.fontSize = self.font.pointSize
        self.text.foregroundColor = NSColor.white.cgColor
        self.text.alignmentMode = .center
        self.pill.addSublayer(self.text)
        self.panel.rootLayer?.addSublayer(self.pill)
    }

    static func makePanel() -> PhantomCursorPanel {
        let panel = PhantomCursorPanel(
            frame: NSRect(x: 0, y: 0, width: 10, height: Metrics.height),
            level: NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1))
        panel.sharingType = .none
        return panel
    }

    func show(text: String) {
        let textSize = (text as NSString).size(withAttributes: [.font: self.font])
        let width = ceil(textSize.width) + Metrics.padding * 2
        guard let screen = NSScreen.screens.first else { return }
        self.text.contentsScale = screen.backingScaleFactor
        let frame = NSRect(
            x: screen.frame.midX - width / 2,
            y: screen.visibleFrame.maxY - Metrics.height - Metrics.topGap,
            width: width,
            height: Metrics.height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.text.string = text
        self.pill.frame = CGRect(origin: .zero, size: frame.size)
        self.text.frame = CGRect(
            x: 0,
            y: (Metrics.height - ceil(textSize.height)) / 2,
            width: width,
            height: ceil(textSize.height))
        CATransaction.commit()
        self.panel.setFrame(frame, display: false)
        self.panel.orderFrontRegardless()
    }

    func hide() {
        self.panel.orderOut(nil)
    }
}
