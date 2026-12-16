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
}

@MainActor
final class CursorTrackingScrollDriver: SyntheticInputDriving {
    enum Event: Equatable {
        case move(CGPoint)
        case scroll(at: CGPoint?)
    }

    private(set) var events: [Event] = []
    private var cursor: CGPoint

    init(cursor: CGPoint) {
        self.cursor = cursor
    }

    func move(to point: CGPoint) throws {
        self.cursor = point
        self.events.append(.move(point))
    }

    func currentLocation() -> CGPoint? {
        self.cursor
    }

    func scroll(deltaX _: Double, deltaY _: Double, at point: CGPoint?) throws {
        self.events.append(.scroll(at: point))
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
