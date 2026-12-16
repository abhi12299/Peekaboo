import CoreGraphics
import Foundation
import PeekabooFoundation
import Testing
@testable import PeekabooAutomationKit

/// Remote-desktop clients batch input and scramble long fast bursts. Typing can be split into chunks with a
/// pause between them, and given a floor on the per-key delay.
@MainActor
struct TypeServiceTypingPacingTests {
    @Test
    func `a requested chunk size pauses between chunks`() async throws {
        let fixture = TypingPacingFixture(isRemoteCanvas: false)
        defer { fixture.cleanup() }
        let text = String(repeating: "a", count: 200)

        try await TypingPacing.$requested.withValue(
            TypingPacing.Request(chunkSize: 64, chunkPauseMilliseconds: 300, minimumKeyDelayMilliseconds: nil))
        {
            _ = try await fixture.service.typeActions(
                [.text(text)], cadence: .fixed(milliseconds: 0), snapshotId: nil)
        }

        #expect(fixture.sleeps.filter { $0 == 300_000_000 }.count == 3)
        #expect(fixture.typedCharacterCountAtChunkPauses == [64, 128, 192])
    }

    /// A chunk size alone must still pause: the pause defaults to the remote-canvas value on any target.
    @Test
    func `a chunk size without a pause uses the default pause`() async throws {
        let fixture = TypingPacingFixture(isRemoteCanvas: false)
        defer { fixture.cleanup() }

        try await TypingPacing.$requested.withValue(
            TypingPacing.Request(chunkSize: 64, chunkPauseMilliseconds: nil, minimumKeyDelayMilliseconds: nil))
        {
            _ = try await fixture.service.typeActions(
                [.text(String(repeating: "a", count: 130))], cadence: .fixed(milliseconds: 0), snapshotId: nil)
        }

        #expect(fixture.typedCharacterCountAtChunkPauses == [64, 128])
        #expect(fixture.sleeps.filter { $0 == 300_000_000 }.count == 2)
    }

    @Test(arguments: [(0, UInt64(40_000_000)), (50, UInt64(50_000_000))])
    func `a per-key delay floor raises faster cadences only`(cadenceMilliseconds: Int, expected: UInt64) async throws {
        let fixture = TypingPacingFixture(isRemoteCanvas: false)
        defer { fixture.cleanup() }

        try await TypingPacing.$requested.withValue(
            TypingPacing.Request(chunkSize: nil, chunkPauseMilliseconds: nil, minimumKeyDelayMilliseconds: 40))
        {
            _ = try await fixture.service.typeActions(
                [.text("abcde")], cadence: .fixed(milliseconds: cadenceMilliseconds), snapshotId: nil)
        }

        #expect(fixture.sleeps == Array(repeating: expected, count: 5))
    }

    @Test(arguments: [true, false])
    func `remote canvases get default pacing and local apps stay unpaced`(isRemoteCanvas: Bool) async throws {
        let fixture = TypingPacingFixture(isRemoteCanvas: isRemoteCanvas)
        defer { fixture.cleanup() }

        _ = try await fixture.service.typeActions(
            [.text(String(repeating: "a", count: 130))], cadence: .fixed(milliseconds: 0), snapshotId: nil)

        if isRemoteCanvas {
            #expect(fixture.typedCharacterCountAtChunkPauses == [64, 128])
            #expect(fixture.sleeps.filter { $0 == 40_000_000 }.count == 130)
        } else {
            #expect(fixture.sleeps.isEmpty)
        }
    }
}

@MainActor
final class TypingPacingFixture {
    private let typing: ModifierKeyTypingFixture
    private(set) var sleeps: [UInt64] = []
    private(set) var typedCharacterCountAtChunkPauses: [Int] = []
    let service: TypeService
    private let coordinationRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("typing-pacing-\(UUID().uuidString)", isDirectory: true)

    init(isRemoteCanvas: Bool) {
        let typing = ModifierKeyTypingFixture()
        self.typing = typing
        var sleepsRef: (UInt64) -> Void = { _ in }
        self.service = TypeService(
            inputPolicy: UIInputPolicy(defaultStrategy: .synthOnly),
            syntheticInputDriver: typing.synthetic,
            randomSource: SystemTypingCadenceRandomSource(),
            focusedElementSecurityProbe: { _ in false },
            desktopOperationExecutor: DesktopOperationExecutor(laneCoordinator: DesktopOperationLaneCoordinator(
                coordinationRootURL: self.coordinationRoot)),
            modifierKeyTypingSession: { nil },
            typingTargetIsRemoteCanvas: { _ in isRemoteCanvas },
            keystrokeSleeper: { sleepsRef($0) })
        sleepsRef = { [unowned self] nanoseconds in
            self.sleeps.append(nanoseconds)
            if nanoseconds == 300_000_000 {
                self.typedCharacterCountAtChunkPauses.append(self.typing.synthetic.typedText.count)
            }
        }
    }

    var typedText: [String] { self.typing.synthetic.typedText }

    func cleanup() {
        try? FileManager.default.removeItem(at: self.coordinationRoot)
        self.typing.cleanup()
    }
}
