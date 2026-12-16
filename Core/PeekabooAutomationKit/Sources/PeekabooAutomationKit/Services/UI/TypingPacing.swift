import Foundation

/// Extra pacing for typing into receivers that batch input, such as remote-desktop clients.
public struct TypingPacing: Sendable, Equatable {
    /// What a caller asked for; nil fields keep the default for the target.
    public struct Request: Sendable, Equatable {
        public var chunkSize: Int?
        public var chunkPauseMilliseconds: Int?
        public var minimumKeyDelayMilliseconds: Int?

        public init(chunkSize: Int?, chunkPauseMilliseconds: Int?, minimumKeyDelayMilliseconds: Int?) {
            self.chunkSize = chunkSize
            self.chunkPauseMilliseconds = chunkPauseMilliseconds
            self.minimumKeyDelayMilliseconds = minimumKeyDelayMilliseconds
        }
    }

    /// Set by a caller (the MCP `type` tool) around one typing request.
    @TaskLocal public static var requested: Request?

    /// Characters per chunk; nil types without chunk pauses.
    public var chunkSize: Int?
    public var chunkPauseMilliseconds: Int
    public var minimumKeyDelayMilliseconds: Int

    public static let unpaced = TypingPacing(chunkSize: nil, chunkPauseMilliseconds: 0, minimumKeyDelayMilliseconds: 0)
    /// Lines under about 130 characters at 40-50 ms per key arrived intact over RDP; 526 at 15 ms did not.
    public static let remoteCanvasDefault = TypingPacing(
        chunkSize: 64,
        chunkPauseMilliseconds: 300,
        minimumKeyDelayMilliseconds: 40)

    /// The pacing for one typing request: the target's default with the request's fields on top.
    static func resolve(requested: Request?, isRemoteCanvas: Bool) -> TypingPacing {
        var pacing = isRemoteCanvas ? TypingPacing.remoteCanvasDefault : TypingPacing.unpaced
        if let chunkSize = requested?.chunkSize {
            pacing.chunkSize = chunkSize > 0 ? chunkSize : nil
            // A chunk size alone still pauses between chunks.
            if chunkSize > 0, pacing.chunkPauseMilliseconds == 0 {
                pacing.chunkPauseMilliseconds = TypingPacing.remoteCanvasDefault.chunkPauseMilliseconds
            }
        }
        if let pause = requested?.chunkPauseMilliseconds { pacing.chunkPauseMilliseconds = max(0, pause) }
        if let floor = requested?.minimumKeyDelayMilliseconds { pacing.minimumKeyDelayMilliseconds = max(0, floor) }
        return pacing
    }

    /// The pause owed before typing the next character, given how many were typed so far.
    func pauseBeforeCharacter(afterTyped count: Int) -> UInt64 {
        guard let chunkSize, count > 0, count.isMultiple(of: chunkSize) else { return 0 }
        return UInt64(self.chunkPauseMilliseconds) * 1_000_000
    }
}
