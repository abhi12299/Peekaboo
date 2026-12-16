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

    @Test(arguments: [
        (true, nil, nil, 100, 300),
        (false, nil, nil, 50, 150),
        (true, 20, 0, 20, 0),
    ] as [(Bool, Int?, Int?, Int, Int)])
    func `remote canvases hold and settle longer unless the request says otherwise`(
        isRemoteCanvas: Bool,
        hold: Int?,
        settle: Int?,
        expectedHold: Int,
        expectedSettle: Int) async throws
    {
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
        #expect(sleeps == [expectedHold, expectedSettle].filter { $0 > 0 })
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
