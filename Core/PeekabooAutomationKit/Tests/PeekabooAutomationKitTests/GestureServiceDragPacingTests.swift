import CoreGraphics
import Foundation
import PeekabooFoundation
import Testing
@testable import PeekabooAutomationKit

/// Receivers that sample the pointer (remote-desktop clients, some text views) miss the last moves of a fast
/// drag. A drag holds after mouse-down, ends its moves exactly at the end point, and settles before mouse-up.
@MainActor
struct GestureServiceDragPacingTests {
    enum Step: Equatable {
        case event(CGEventType, CGPoint)
        case sleep(milliseconds: Int)
    }

    @Test
    func `a drag holds after down, ends its moves at the target, and settles before up`() async throws {
        let recorder = DragTimelineRecorder()
        let service = recorder.makeService(isRemoteCanvas: false)

        try await service.drag(DragOperationRequest(
            from: CGPoint(x: 0, y: 0),
            to: CGPoint(x: 100, y: 0),
            duration: 0,
            steps: 4,
            modifiers: nil,
            profile: .linear))

        #expect(recorder.steps == [
            .event(.leftMouseDown, CGPoint(x: 0, y: 0)),
            .sleep(milliseconds: 50),
            .event(.leftMouseDragged, CGPoint(x: 25, y: 0)),
            .event(.leftMouseDragged, CGPoint(x: 50, y: 0)),
            .event(.leftMouseDragged, CGPoint(x: 75, y: 0)),
            .event(.leftMouseDragged, CGPoint(x: 100, y: 0)),
            .sleep(milliseconds: 150),
            .event(.leftMouseUp, CGPoint(x: 100, y: 0)),
        ])
    }

    /// Step pauses go through the same injected sleeper as the hold and settle pauses.
    @Test
    func `step pauses use the drag sleeper`() async throws {
        let recorder = DragTimelineRecorder()

        try await recorder.makeService(isRemoteCanvas: false).drag(DragOperationRequest(
            from: CGPoint(x: 0, y: 0),
            to: CGPoint(x: 100, y: 0),
            duration: 300,
            steps: 4,
            modifiers: nil,
            profile: .linear,
            holdMilliseconds: 0,
            settleMilliseconds: 0))

        let sleeps = recorder.steps.compactMap { step -> Int? in
            if case let .sleep(milliseconds) = step { return milliseconds }
            return nil
        }
        #expect(sleeps.count == 3)
        #expect(sleeps.allSatisfy { $0 > 0 })
    }

    struct PacingCase: Sendable {
        let isRemoteCanvas: Bool
        let hold: Int?
        let settle: Int?
        let expectedSleeps: [Int]
    }

    @Test(arguments: [
        PacingCase(isRemoteCanvas: true, hold: nil, settle: nil, expectedSleeps: [100, 300]),
        PacingCase(isRemoteCanvas: false, hold: nil, settle: nil, expectedSleeps: [50, 150]),
        PacingCase(isRemoteCanvas: true, hold: 20, settle: 0, expectedSleeps: [20]),
    ])
    func `remote canvases hold and settle longer unless the request says otherwise`(_ pacingCase: PacingCase)
        async throws
    {
        let isRemoteCanvas = pacingCase.isRemoteCanvas
        let hold = pacingCase.hold
        let settle = pacingCase.settle
        let recorder = DragTimelineRecorder()

        try await recorder.makeService(isRemoteCanvas: isRemoteCanvas).drag(DragOperationRequest(
            from: CGPoint(x: 0, y: 0),
            to: CGPoint(x: 10, y: 0),
            duration: 0,
            steps: 1,
            modifiers: nil,
            profile: .linear,
            holdMilliseconds: hold,
            settleMilliseconds: settle))

        let sleeps = recorder.steps.compactMap { step -> Int? in
            if case let .sleep(milliseconds) = step { return milliseconds }
            return nil
        }
        #expect(sleeps == pacingCase.expectedSleeps)
    }
}

@MainActor
final class DragTimelineRecorder {
    private(set) var steps: [GestureServiceDragPacingTests.Step] = []

    func makeService(isRemoteCanvas: Bool) -> GestureService {
        GestureService(
            postEvent: { event in self.steps.append(.event(event.type, event.location)) },
            sleep: { duration in
                let milliseconds = Int(duration.components.seconds * 1000) +
                    Int(duration.components.attoseconds / 1_000_000_000_000_000)
                self.steps.append(.sleep(milliseconds: milliseconds))
            },
            isRemoteCanvasTarget: { isRemoteCanvas })
    }
}
