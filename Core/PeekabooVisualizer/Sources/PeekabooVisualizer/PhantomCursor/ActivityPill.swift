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
/// A watchdog hides it if an action never reports its end (for example, the server was killed mid-action).
@MainActor
final class ActivityPillController {
    static let linger: TimeInterval = 1.5
    static let watchdog: TimeInterval = 120
    static let title = "Peekaboo is active"

    final class Cancellation {
        private(set) var isCancelled = false
        func cancel() {
            self.isCancelled = true
        }
    }

    typealias Schedule = @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Cancellation

    private let surface: any ActivityPillSurface
    private let schedule: Schedule
    private var running = 0
    private var hideWork: Cancellation?
    private var watchdogWork: Cancellation?

    var isRunning: Bool {
        self.running > 0
    }

    init(surface: any ActivityPillSurface, schedule: @escaping Schedule) {
        self.surface = surface
        self.schedule = schedule
    }

    func begin(label: String?) {
        self.running += 1
        self.hideWork?.cancel()
        self.hideWork = nil
        self.watchdogWork?.cancel()
        self.watchdogWork = self.schedule(Self.watchdog) { [weak self] in
            self?.running = 0
            self?.surface.hide()
        }
        let label = label?.trimmingCharacters(in: .whitespacesAndNewlines).prefix(48)
        self.surface.show(text: label.map { $0.isEmpty ? Self.title : "\(Self.title) · \($0)" } ?? Self.title)
    }

    func end() {
        self.running = max(0, self.running - 1)
        guard self.running == 0 else { return }
        self.watchdogWork?.cancel()
        self.watchdogWork = nil
        self.hideWork?.cancel()
        self.hideWork = self.schedule(Self.linger) { [weak self] in
            self?.surface.hide()
        }
    }

    /// Hides at once, for example before a capture engine that cannot exclude windows.
    func hideNow() {
        self.hideWork?.cancel()
        self.surface.hide()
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

    private let panel = ActivityPillPanelSurface.makePanel()
    private let text = NSTextField(labelWithString: "")

    init() {
        let pill = CALayer()
        pill.backgroundColor = NSColor(srgbRed: 0.067, green: 0.075, blue: 0.094, alpha: 0.88).cgColor
        pill.borderColor = PhantomCursorRenderer.Palette.accent.cgColor
        pill.borderWidth = 1
        pill.cornerRadius = Metrics.height / 2
        pill.frame = CGRect(x: 0, y: 0, width: 10, height: Metrics.height)
        self.panel.rootLayer?.addSublayer(pill)
        self.text.font = .systemFont(ofSize: 12, weight: .medium)
        self.text.textColor = .white
        self.text.alignment = .center
        self.panel.contentView?.addSubview(self.text)
    }

    static func makePanel() -> PhantomCursorPanel {
        let panel = PhantomCursorPanel(
            frame: NSRect(x: 0, y: 0, width: 10, height: Metrics.height),
            level: NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1))
        panel.sharingType = .none
        return panel
    }

    func show(text: String) {
        self.text.stringValue = text
        self.text.sizeToFit()
        let width = ceil(self.text.frame.width) + Metrics.padding * 2
        guard let screen = NSScreen.screens.first else { return }
        let frame = NSRect(
            x: screen.frame.midX - width / 2,
            y: screen.visibleFrame.maxY - Metrics.height - Metrics.topGap,
            width: width,
            height: Metrics.height)
        self.panel.setFrame(frame, display: false)
        self.panel.rootLayer?.sublayers?.first?.frame = CGRect(origin: .zero, size: frame.size)
        self.text.frame = NSRect(
            x: 0,
            y: (Metrics.height - self.text.frame.height) / 2,
            width: width,
            height: self.text.frame.height)
        self.panel.orderFrontRegardless()
    }

    func hide() {
        self.panel.orderOut(nil)
    }
}
