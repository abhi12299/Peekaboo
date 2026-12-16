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

        pill.begin(label: "Windows App")
        pill.begin(label: nil)
        pill.end()
        #expect(surface.events == ["show Peekaboo is active · Windows App", "show Peekaboo is active"])
        #expect(clock.pending.map(\.delay) == [ActivityPillController.watchdog])

        pill.end()
        #expect(clock.pending.map(\.delay) == [ActivityPillController.linger])
        pill.begin(label: "Notes")
        #expect(clock.pending.map(\.delay) == [ActivityPillController.watchdog])
        #expect(surface.events.last == "show Peekaboo is active · Notes")

        pill.end()
        clock.fireAll()
        #expect(surface.events.last == "hide")
    }

    @Test
    func `a stuck action cannot keep the pill up forever`() {
        let surface = FakePillSurface()
        let clock = ManualPillClock()
        let pill = ActivityPillController(surface: surface, schedule: clock.schedule)

        pill.begin(label: nil)
        #expect(clock.pending.map(\.delay) == [ActivityPillController.watchdog])
        clock.fireAll()
        #expect(surface.events.last == "hide")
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

@MainActor
final class FakePillSurface: ActivityPillSurface {
    var events: [String] = []
    func show(text: String) { self.events.append("show \(text)") }
    func hide() { self.events.append("hide") }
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

    func fireAll() {
        let due = self.pending
        self.items.removeAll()
        for item in due { item.work() }
    }
}
