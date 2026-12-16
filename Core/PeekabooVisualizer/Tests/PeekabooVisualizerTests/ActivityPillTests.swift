import AppKit
import PeekabooFoundation
import Testing
@testable import PeekabooVisualizer

/// The activity pill: shown while any action runs, hidden shortly after the last one ends. No test shows a
/// real window: the controller drives a fake surface, and the panel is only created, never ordered in.
@MainActor
struct ActivityPillTests {
    @Test
    func `the pill shows while actions run and hides after the last one ends`() {
        let surface = FakePillSurface()
        let clock = ManualPillClock()
        let pill = ActivityPillController(surface: surface, schedule: clock.schedule)

        pill.begin(id: "a", label: "Windows App")
        pill.begin(id: "b", label: nil)
        pill.end(id: "a")
        #expect(surface.events == [
            "show Peekaboo is active · Windows App",
            "show Peekaboo is active · Windows App",
            "show Peekaboo is active",
        ])
        #expect(!clock.pending.contains { $0.delay == ActivityPillController.linger })

        pill.end(id: "b")
        #expect(clock.pending.map(\.delay) == [ActivityPillController.linger])
        pill.begin(id: "c", label: "Notes")
        #expect(!clock.pending.contains { $0.delay == ActivityPillController.linger })
        #expect(surface.events.last == "show Peekaboo is active · Notes")

        pill.end(id: "c")
        clock.fireAll()
        #expect(surface.events.last == "hide")
    }

    @Test
    func `a stuck action cannot keep the pill up forever`() {
        let surface = FakePillSurface()
        let clock = ManualPillClock()
        let pill = ActivityPillController(surface: surface, schedule: clock.schedule)

        pill.begin(id: "a", label: nil)
        #expect(clock.pending.map(\.delay) == [ActivityPillController.watchdog])
        clock.fireAll()
        #expect(!pill.isRunning)
        clock.fireAll()
        #expect(surface.events.last == "hide")
    }

    /// An end only closes its own action: a late end after its action expired, or an end whose begin never
    /// arrived, cannot hide the pill while another action runs.
    @Test
    func `a late or unknown end does not end another action`() {
        let surface = FakePillSurface()
        let clock = ManualPillClock()
        let pill = ActivityPillController(surface: surface, schedule: clock.schedule)

        pill.begin(id: "a", label: nil)
        clock.fireAll()
        pill.begin(id: "b", label: nil)
        pill.end(id: "a")
        pill.end(id: "never-began")

        #expect(pill.isRunning)
        #expect(!clock.pending.contains { $0.delay == ActivityPillController.linger })
        #expect(surface.events.last == "show Peekaboo is active")
    }

    /// Each action has its own watchdog; a new action does not refresh an older one that lost its end.
    @Test
    func `each action expires on its own`() {
        let surface = FakePillSurface()
        let clock = ManualPillClock()
        let pill = ActivityPillController(surface: surface, schedule: clock.schedule)

        pill.begin(id: "a", label: nil)
        let first = clock.pending
        pill.begin(id: "b", label: nil)
        pill.end(id: "b")
        for item in first { item.work() }

        #expect(!pill.isRunning)
    }

    /// A begin again for a running action (a long tool refreshing itself) keeps one watchdog, restarted.
    @Test
    func `a repeated begin refreshes the action's watchdog`() {
        let surface = FakePillSurface()
        let clock = ManualPillClock()
        let pill = ActivityPillController(surface: surface, schedule: clock.schedule)

        pill.begin(id: "a", label: "Notes")
        pill.begin(id: "a", label: "Notes")

        #expect(clock.pending.map(\.delay) == [ActivityPillController.watchdog])
        pill.end(id: "a")
        #expect(clock.pending.map(\.delay) == [ActivityPillController.linger])
    }

    @Test
    func `the pill panel takes no focus, passes clicks through and carries the overlay title`() {
        let panel = ActivityPillPanelSurface.makePanel()

        #expect(panel.title == PhantomCursorEndpoint.windowTitle)
        #expect(panel.ignoresMouseEvents)
        #expect(!panel.canBecomeKey)
        #expect(!panel.canBecomeMain)
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(panel.collectionBehavior.contains(.fullScreenAuxiliary))
        #expect(panel.sharingType == .none)
        #expect(!panel.isVisible)
    }
}

extension ActivityPillTests {
    /// A capture that cannot exclude windows asks the pill to step aside for a short lease: it hides at once,
    /// stays hidden while suppressed, and comes back on release (or when the lease runs out) if actions still run.
    @Test
    func `a suppressed pill hides and comes back on release`() {
        let surface = FakePillSurface()
        let clock = ManualPillClock()
        let pill = ActivityPillController(surface: surface, schedule: clock.schedule) { show in
            show()
            return true
        }

        pill.begin(id: "a", label: nil)
        pill.suppress(for: 5)
        #expect(surface.events.last == "hide now")
        pill.begin(id: "b", label: "Notes")
        #expect(surface.events.last == "hide now")

        pill.release()
        #expect(surface.events.last == "show Peekaboo is active · Notes")
    }

    /// The pill animates out after its linger; that exit keeps the window on screen for a moment, so a capture
    /// that cannot exclude windows removes it at once, also while it is still leaving.
    @Test
    func `a suppression removes a leaving pill at once`() {
        let surface = FakePillSurface()
        let clock = ManualPillClock()
        let pill = ActivityPillController(surface: surface, schedule: clock.schedule) { show in
            show()
            return true
        }

        pill.begin(id: "a", label: nil)
        pill.end(id: "a")
        clock.fire(delay: ActivityPillController.linger)
        #expect(surface.events.last == "hide")

        pill.suppress(for: 5)
        #expect(surface.events.last == "hide now")
    }

    /// The pill shows for its linger after the last action. If it was waiting for a capture, or suppressed by
    /// one, when that action ended, it still comes back for the rest of the linger.
    @Test(arguments: [false, true])
    func `a pill held back by a capture still shows its linger`(suppressed: Bool) {
        let surface = FakePillSurface()
        let clock = ManualPillClock()
        var captureRunning = !suppressed
        let pill = ActivityPillController(surface: surface, schedule: clock.schedule) { show in
            guard !captureRunning else { return false }
            show()
            return true
        }

        pill.begin(id: "a", label: nil)
        if suppressed { pill.suppress(for: 5) }
        pill.end(id: "a")
        captureRunning = false
        if suppressed {
            pill.release()
        } else {
            clock.fire(delay: ActivityPillController.showRetry)
        }

        #expect(surface.events.suffix(2) == ["show Peekaboo is active", "done"])
        clock.fire(delay: ActivityPillController.linger)
        #expect(surface.events.last == "hide")
    }

    @Test
    func `a suppression lease runs out on its own`() {
        let surface = FakePillSurface()
        let clock = ManualPillClock()
        let pill = ActivityPillController(surface: surface, schedule: clock.schedule) { show in
            show()
            return true
        }

        pill.begin(id: "a", label: nil)
        pill.suppress(for: 5)
        clock.fire(delay: 5)

        #expect(surface.events.last == "show Peekaboo is active")
    }

    /// A hidden pill appears only once it holds the capture lock, so it never appears during a capture; it tries
    /// again shortly while a capture runs. A pill already on screen updates its text without waiting.
    @Test
    func `a hidden pill waits for a running capture before it appears`() {
        let surface = FakePillSurface()
        let clock = ManualPillClock()
        var captureRunning = true
        var gateCalls = 0
        let pill = ActivityPillController(surface: surface, schedule: clock.schedule) { show in
            gateCalls += 1
            guard !captureRunning else { return false }
            show()
            return true
        }

        pill.begin(id: "a", label: nil)
        #expect(surface.events.isEmpty)

        captureRunning = false
        clock.fire(delay: ActivityPillController.showRetry)
        #expect(surface.events == ["show Peekaboo is active"])

        pill.begin(id: "b", label: "Notes")
        #expect(surface.events.last == "show Peekaboo is active · Notes")
        #expect(gateCalls == 2)
    }

    /// Hiding the phantom cursor (before a foreground click) must leave the pill alone: the user needs it most
    /// while the real pointer moves.
    @Test
    func `a cursor hide leaves the pill up`() {
        let surface = FakePillSurface()
        let renderer = PhantomCursorRenderer(makePill: {
            ActivityPillController(surface: surface, schedule: ManualPillClock().schedule)
        })

        renderer.handle(PhantomCursorRequest(kind: .activityBegin, activityID: "a")) { _ in }
        renderer.handle(PhantomCursorRequest(kind: .hide)) { _ in }

        #expect(!surface.events.contains { $0.hasPrefix("hide") })
        #expect(renderer.isPillActive)
    }

    /// The pill's text and eyes are drawn in layers and its views are not accessibility elements, so the helper
    /// exposes no accessibility element under the menu bar that an accessibility hit test could return in place of
    /// the app below.
    @Test
    func `the pill exposes no accessibility element`() {
        let surface = ActivityPillPanelSurface()
        var views = surface.panel.contentView.map { [$0] } ?? []
        var seen = 0

        while let view = views.popLast() {
            seen += 1
            #expect(!view.isAccessibilityElement())
            views.append(contentsOf: view.subviews)
        }
        #expect(seen > 1)
        #expect((surface.panel.contentView?.accessibilityChildren() ?? []).isEmpty)
        #expect(!surface.panel.isVisible)
    }

    /// The pill gets out of the user's way: while their real pointer is on it or within 40 pt of it, it fades to
    /// almost clear; farther away it is fully shown.
    @Test(arguments: [
        PointerCase(x: 200, y: 115, alpha: ActivityPillPanelSurface.dodgedAlpha),
        PointerCase(x: 320, y: 115, alpha: ActivityPillPanelSurface.dodgedAlpha),
        PointerCase(x: 200, y: 60, alpha: ActivityPillPanelSurface.dodgedAlpha),
        PointerCase(x: 350, y: 115, alpha: 1),
        PointerCase(x: 200, y: 40, alpha: 1),
    ])
    func `the pill fades while the pointer is near it`(_ item: PointerCase) {
        let pill = CGRect(x: 120, y: 100, width: 160, height: 30)

        #expect(ActivityPillPanelSurface.alpha(pointer: CGPoint(x: item.x, y: item.y), pill: pill) == item.alpha)
    }

    /// The entrance spring stretches the pill past its final width for a moment; the panel keeps enough clear room
    /// on each side that the window never cuts its ends flat. The spring is simulated here, step by step.
    @Test(arguments: [120.0, 160.0, 300.0, 450.0])
    func `the panel leaves room for the entrance spring's widest moment`(width: Double) {
        let spring = ActivityPillPanelSurface.entranceSpringX
        var scale = spring.from
        var velocity = 0.0
        var peak = scale
        let step = 1.0 / 2000
        for _ in 0..<4000 {
            let force = -spring.stiffness * (scale - 1) - spring.damping * velocity
            velocity += force / spring.mass * step
            scale += velocity * step
            peak = max(peak, scale)
        }
        let reach = (peak - 1) * width / 2

        #expect(peak > 1)
        #expect(Double(ActivityPillPanelSurface.Metrics.horizontalMargin(forWidth: CGFloat(width))) >= reach + 1)
    }

    /// When the last action ends the pill looks pleased for its linger (also after a capture held it back then);
    /// a new action brings the working face back.
    @Test
    func `the pill looks pleased once the last action ends`() {
        let surface = FakePillSurface()
        let clock = ManualPillClock()
        let pill = ActivityPillController(surface: surface, schedule: clock.schedule) { show in
            show()
            return true
        }

        pill.begin(id: "a", label: nil)
        pill.begin(id: "b", label: nil)
        pill.end(id: "a")
        #expect(!surface.events.contains("done"))

        pill.end(id: "b")
        #expect(surface.events.last == "done")

        pill.suppress(for: 5)
        pill.release()
        #expect(surface.events.suffix(2) == ["show Peekaboo is active", "done"])

        pill.begin(id: "c", label: nil)
        #expect(surface.events.last == "show Peekaboo is active")
    }

    /// A surface that could not draw (no screen attached) does not count as shown: the next show goes through the
    /// capture lock again, so a pill can never appear during a capture without it.
    @Test
    func `a pill that could not be drawn is not treated as shown`() {
        let surface = FakePillSurface()
        surface.canDraw = false
        let clock = ManualPillClock()
        var gated = 0
        let pill = ActivityPillController(surface: surface, schedule: clock.schedule) { show in
            gated += 1
            show()
            return true
        }

        pill.begin(id: "a", label: nil)
        surface.canDraw = true
        pill.begin(id: "b", label: "Notes")

        #expect(gated == 2)
        #expect(surface.events.last == "show Peekaboo is active · Notes")
    }

    /// A suppress request hides the pill (also one made during the suppression) until the release request.
    @Test
    func `suppress and release requests hide and restore the pill`() {
        let surface = FakePillSurface()
        let renderer = PhantomCursorRenderer(makePill: {
            ActivityPillController(surface: surface, schedule: ManualPillClock().schedule) { show in
                show()
                return true
            }
        })

        renderer.handle(PhantomCursorRequest(kind: .suppressOverlays, leaseMilliseconds: 5000)) { _ in }
        renderer.handle(PhantomCursorRequest(kind: .activityBegin, activityID: "a")) { _ in }
        #expect(!surface.events.contains { $0.hasPrefix("show") })

        renderer.handle(PhantomCursorRequest(kind: .releaseOverlays)) { _ in }
        #expect(surface.events.last == "show Peekaboo is active")
    }

    /// The phantom cursor, like the pill, first appears only under the capture lock: while a capture holds it, a
    /// move or click draws nothing (and is still answered).
    @Test
    func `a hidden cursor does not appear while a capture runs`() {
        let replies = ReplyCounter()
        let renderer = PhantomCursorRenderer(overlayGate: { _ in false })

        renderer.handle(PhantomCursorRequest(kind: .move, point: CGPoint(x: 10, y: 10))) { _ in replies.add() }
        renderer.handle(PhantomCursorRequest(kind: .click, point: CGPoint(x: 10, y: 10))) { _ in replies.add() }

        #expect(!renderer.isCursorShowing)
        #expect(replies.count == 2)
    }

    /// With only the phantom cursor in use, the pill's panel is never made.
    @Test
    func `the pill is made only when an action begins`() {
        var made = 0
        let renderer = PhantomCursorRenderer(makePill: {
            made += 1
            return ActivityPillController(surface: FakePillSurface(), schedule: ManualPillClock().schedule)
        })

        renderer.handle(PhantomCursorRequest(kind: .hide)) { _ in }
        _ = renderer.isPillActive

        #expect(made == 0)
    }
}

struct PointerCase: Sendable, CustomTestStringConvertible {
    let x: CGFloat
    let y: CGFloat
    let alpha: CGFloat
    var testDescription: String { "pointer at \(self.x), \(self.y)" }
}

@MainActor
final class FakePillSurface: ActivityPillSurface {
    var events: [String] = []
    var canDraw = true
    func show(text: String) -> Bool {
        self.events.append("show \(text)")
        return self.canDraw
    }

    func hide(animated: Bool) { self.events.append(animated ? "hide" : "hide now") }
    func showDone() { self.events.append("done") }
}

@MainActor
final class ManualPillClock {
    struct Item {
        let delay: TimeInterval
        let work: () -> Void
        let token: ActivityPillController.Cancellation
    }

    var items: [Item] = []
    var pending: [Item] { self.items.filter { !$0.token.isCancelled } }

    func schedule(_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) -> ActivityPillController
    .Cancellation {
        let token = ActivityPillController.Cancellation()
        self.items.append(Item(delay: delay, work: work, token: token))
        return token
    }

    func fire(delay: TimeInterval) {
        let due = self.pending.filter { $0.delay == delay }
        for item in due {
            item.token.cancel()
            item.work()
        }
    }

    func fireAll() {
        let due = self.pending
        self.items.removeAll()
        for item in due { item.work() }
    }
}

final class ReplyCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int { self.lock.withLock { self.value } }

    func add() {
        self.lock.withLock { self.value += 1 }
    }
}
