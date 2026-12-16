import PeekabooFoundation
import Testing
@testable import PeekabooAutomationKit

struct FocusSpaceTransitionSettleTests {
    @Test
    func `a window already on its Space needs no transition settle`() {
        #expect(!FocusSpaceTransitionSettle.isNeeded(after: .confirmedNoChange()))
    }

    @Test
    func `a dispatched Space change keeps the transition settle`() {
        let switched = DesktopActionOutcome.dispatchedUnverified(
            delivery: .init(mechanism: .nativeFramework, mode: .foreground),
            evidence: .deliveryAccepted,
            unitCount: .one)
        let moved = DesktopActionOutcome.confirmedChange(
            delivery: .init(mechanism: .nativeFramework, mode: .background),
            unitCount: .one)

        #expect(FocusSpaceTransitionSettle.isNeeded(after: switched))
        #expect(FocusSpaceTransitionSettle.isNeeded(after: moved))
    }

    @Test
    func `an unreported Space outcome keeps the transition settle`() {
        #expect(FocusSpaceTransitionSettle.isNeeded(after: nil))
    }

    @Test
    func `the unpinned switch settles unless the window's Space was already active`() {
        #expect(!FocusSpaceTransitionSettle.isNeeded(windowSpaceWasActive: true))
        #expect(FocusSpaceTransitionSettle.isNeeded(windowSpaceWasActive: false))
        #expect(FocusSpaceTransitionSettle.isNeeded(windowSpaceWasActive: nil))
    }
}
