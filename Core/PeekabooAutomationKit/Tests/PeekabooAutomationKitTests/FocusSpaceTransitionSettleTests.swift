import CoreGraphics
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

@MainActor
struct FocusSpaceStepSettleTests {
    private static let identity = WindowMutationIdentity(
        windowID: 4040,
        ownerProcessIdentifier: 999,
        ownerProcessStartIdentity: 1234,
        capturedBounds: .init(x: 10, y: 20, width: 300, height: 200))
    private static let windowID: CGWindowID = 4040

    @Test(arguments: [false, true])
    func `pinned Space step on the window's own Space does not settle`(bringToCurrentSpace: Bool) async throws {
        let recorder = SpaceStepRecorder()
        let step = try Self.step(recorder: recorder, pinnedOutcome: .confirmedNoChange())

        try await step.run(
            windowID: Self.windowID,
            bringToCurrentSpace: bringToCurrentSpace,
            expectedIdentity: Self.identity,
            dispatchGuard: nil,
            onDispatch: nil)

        #expect(recorder.calls == [bringToCurrentSpace ? "move pinned" : "switch pinned"])
        #expect(recorder.settles.isEmpty)
    }

    @Test
    func `pinned Space switch that was sent settles once`() async throws {
        let recorder = SpaceStepRecorder()
        let step = try Self.step(recorder: recorder, pinnedOutcome: .dispatchedUnverified(
            delivery: .init(mechanism: .nativeFramework, mode: .foreground),
            evidence: .deliveryAccepted,
            unitCount: .one))

        try await step.run(
            windowID: Self.windowID,
            bringToCurrentSpace: false,
            expectedIdentity: Self.identity,
            dispatchGuard: nil,
            onDispatch: nil)

        #expect(recorder.calls == ["switch pinned"])
        #expect(recorder.settles == [FocusSpaceTransitionSettle.duration])
    }

    @Test
    func `pinned move to the current Space that was sent settles once`() async throws {
        let recorder = SpaceStepRecorder()
        let step = try Self.step(recorder: recorder, pinnedOutcome: .confirmedChange(
            delivery: .init(mechanism: .nativeFramework, mode: .background),
            unitCount: .one))

        try await step.run(
            windowID: Self.windowID,
            bringToCurrentSpace: true,
            expectedIdentity: Self.identity,
            dispatchGuard: nil,
            onDispatch: nil)

        #expect(recorder.calls == ["move pinned"])
        #expect(recorder.settles == [FocusSpaceTransitionSettle.duration])
    }

    @Test
    func `unpinned move to the current Space always settles`() async throws {
        let recorder = SpaceStepRecorder()
        let step = try Self.step(recorder: recorder, pinnedOutcome: .confirmedNoChange())

        try await step.run(
            windowID: Self.windowID,
            bringToCurrentSpace: true,
            expectedIdentity: nil,
            dispatchGuard: nil,
            onDispatch: nil)

        #expect(recorder.calls == ["move unpinned"])
        #expect(recorder.settles == [FocusSpaceTransitionSettle.duration])
    }

    @Test(arguments: [(Bool?.some(true), false), (.some(false), true), (nil, true)])
    func `unpinned switch settles unless the window's Space was already active`(
        windowSpaceIsActive: Bool?,
        settles: Bool) async throws
    {
        let recorder = SpaceStepRecorder()
        let step = try Self.step(
            recorder: recorder,
            pinnedOutcome: .confirmedNoChange(),
            windowSpaceIsActive: windowSpaceIsActive)

        try await step.run(
            windowID: Self.windowID,
            bringToCurrentSpace: false,
            expectedIdentity: nil,
            dispatchGuard: nil,
            onDispatch: nil)

        #expect(recorder.calls == ["switch unpinned"])
        #expect(recorder.settles == (settles ? [FocusSpaceTransitionSettle.duration] : []))
    }

    private static func step(
        recorder: SpaceStepRecorder,
        pinnedOutcome: DesktopActionOutcome,
        windowSpaceIsActive: Bool? = true) throws -> FocusSpaceStep
    {
        let bounds = try #require(Self.identity.capturedBounds)
        let target = try DesktopTargetIdentity(exactWindow: UIAutomationTarget.ExactWindow(
            identity: Self.identity,
            bounds: bounds))
        let result = UIAutomationActionResult<Void>(payload: (), outcome: pinnedOutcome, targetIdentity: target)
        var step = FocusSpaceStep(operations: .init(
            moveToCurrentSpaceResult: { _, _ in
                recorder.calls.append("move pinned")
                return result
            },
            moveToCurrentSpace: { _ in recorder.calls.append("move unpinned") },
            switchToWindowSpaceResult: { _, _ in
                recorder.calls.append("switch pinned")
                return result
            },
            windowSpaceIsActive: { _ in windowSpaceIsActive },
            switchToWindowSpace: { _ in recorder.calls.append("switch unpinned") }))
        step.settle = { recorder.settles.append($0) }
        return step
    }
}

@MainActor
private final class SpaceStepRecorder {
    var calls: [String] = []
    var settles: [Duration] = []
}
