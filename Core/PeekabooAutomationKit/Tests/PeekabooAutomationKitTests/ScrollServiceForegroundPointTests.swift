import AppKit
import enum AXorcist.MouseButton
import enum AXorcist.SpecialKey
import CoreGraphics
import Foundation
import PeekabooFoundation
import Testing
@testable import PeekabooAutomationKit

/// The wheel goes to the window under the real cursor. A foreground scroll at a point moves the cursor there,
/// scrolls, and puts the cursor back if nobody moved it meanwhile.
@MainActor
struct ScrollServiceForegroundPointTests {
    @Test
    func `foreground scroll at a point moves the cursor there, scrolls, and restores it`() async throws {
        let driver = CursorTrackingScrollDriver(cursor: CGPoint(x: 5, y: 5))
        let target = CGPoint(x: 400, y: 300)

        let result = try await ScrollService(syntheticInputDriver: driver).scroll(ScrollRequest(
            direction: .down,
            amount: 2,
            point: target,
            foreground: true))

        #expect(driver.events == [
            .move(target),
            .scroll(at: target),
            .scroll(at: target),
            .move(CGPoint(x: 5, y: 5)),
        ])
        #expect(result.outcome.delivery == .init(mechanism: .globalEvents, mode: .foreground))
    }

    /// The wheel goes where the real cursor is. If the user moves it, the remaining ticks would land elsewhere:
    /// stop, report the ticks already sent, and leave the user's cursor where they put it.
    @Test
    func `an aimed scroll stops when the user moves the cursor`() async throws {
        let driver = CursorTrackingScrollDriver(cursor: CGPoint(x: 5, y: 5))
        driver.userMovesCursorAfterScrolls = 1
        let target = CGPoint(x: 400, y: 300)

        do {
            _ = try await ScrollService(syntheticInputDriver: driver).scroll(ScrollRequest(
                direction: .down,
                amount: 3,
                point: target,
                foreground: true))
            Issue.record("Expected the scroll to stop")
        } catch let failure as DesktopActionFailure {
            #expect(failure.outcome.state == .partial)
            #expect(failure.outcome.dispatchState.unitCount?.rawValue == 1)
        }

        #expect(driver.events == [.move(target), .scroll(at: target)])
    }

    /// Cancelled while it waits at the point: the cursor still goes back.
    @Test
    func `a cancelled aimed scroll still restores the cursor`() async {
        let driver = CursorTrackingScrollDriver(cursor: CGPoint(x: 5, y: 5))
        driver.cancelsCurrentTaskOnMove = true
        let target = CGPoint(x: 400, y: 300)

        await #expect(throws: (any Error).self) {
            try await ScrollService(syntheticInputDriver: driver).scroll(ScrollRequest(
                direction: .down,
                amount: 2,
                point: target,
                foreground: true))
        }

        #expect(driver.events.first == .move(target))
        #expect(driver.events.last == .move(CGPoint(x: 5, y: 5)))
    }
}

@MainActor
final class CursorTrackingScrollDriver: SyntheticInputDriving {
    enum Event: Equatable {
        case move(CGPoint)
        case scroll(at: CGPoint?)
    }

    private(set) var events: [Event] = []
    private var cursor: CGPoint
    /// Counts this driver's own moves and wheel events, as the session counters do on a real Mac.
    private var activity = SharedInputActivityToken.trackedZero
    var cancelsCurrentTaskOnMove = false
    /// Simulates the user moving the mouse after this many wheel events.
    var userMovesCursorAfterScrolls: Int?
    private var scrollCount = 0

    init(cursor: CGPoint) {
        self.cursor = cursor
    }

    func move(to point: CGPoint) throws {
        self.cursor = point
        self.events.append(.move(point))
        self.activity = self.activity.afterMouseMove()
        if self.cancelsCurrentTaskOnMove {
            withUnsafeCurrentTask { $0?.cancel() }
        }
    }

    func sharedInputActivityToken() -> SharedInputActivityToken {
        self.activity
    }

    func currentLocation() -> CGPoint? {
        self.cursor
    }

    func scroll(deltaX _: Double, deltaY _: Double, at point: CGPoint?) throws {
        self.events.append(.scroll(at: point))
        self.activity = self.activity.afterScrollInput()
        self.scrollCount += 1
        if self.scrollCount == self.userMovesCursorAfterScrolls {
            self.cursor = CGPoint(x: 900, y: 900)
            self.activity = self.activity.afterMouseMove()
        }
    }

    func click(at _: CGPoint, button _: MouseButton, count _: Int) throws -> DesktopActionOutcome {
        Issue.record("Unexpected click")
        throw PeekabooError.operationError(message: "unexpected")
    }

    func click(at _: CGPoint, button _: MouseButton, count _: Int, targetProcessIdentifier _: pid_t) async throws
        -> DesktopActionOutcome
    {
        Issue.record("Unexpected targeted click")
        throw PeekabooError.operationError(message: "unexpected")
    }

    func pressHold(at _: CGPoint, button _: MouseButton, duration _: TimeInterval) async throws {
        Issue.record("Unexpected press hold")
    }

    func type(_: String, delayPerCharacter _: TimeInterval) throws {
        Issue.record("Unexpected typing")
    }

    func tapKey(_: SpecialKey, modifiers _: CGEventFlags) throws {
        Issue.record("Unexpected key")
    }

    func hotkey(keys _: [String], holdDuration _: TimeInterval) throws {
        Issue.record("Unexpected hotkey")
    }
}
