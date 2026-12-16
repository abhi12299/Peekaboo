import Foundation
import PeekabooFoundation
import Testing
@testable import PeekabooBridge

/// The host may pace typing for a remote-desktop window (a 40 ms key floor and a 300 ms pause every 64
/// characters). The client's request budget must cover that, or a long line times out after a prefix.
struct PeekabooBridgeTypingTimeoutTests {
    @Test
    func `a long typed line gets a budget that covers remote-desktop pacing`() {
        let text = String(repeating: "a", count: 500)

        let timeout = PeekabooBridgeClient.typeActionsRequestTimeout(
            defaultTimeoutSec: 10,
            actions: [.text(text)],
            cadence: .fixed(milliseconds: 15))

        // 500 keys at the 40 ms floor plus key hold, and 7 chunk pauses.
        #expect(timeout >= 30)
    }

    /// Mixed case needs a Shift transition before and after many keys (15 ms each) plus the 15 ms key hold.
    @Test
    func `mixed case text budgets two modifier transitions per key`() {
        let text = String(repeating: "aA", count: 250)

        let timeout = PeekabooBridgeClient.typeActionsRequestTimeout(
            defaultTimeoutSec: 10,
            actions: [.text(text)],
            cadence: .fixed(milliseconds: 0))

        // 500 keys * (40 ms floor + 45 ms of transitions and hold) + 7 chunk pauses.
        #expect(timeout >= 44.6)
    }

    @Test(arguments: [TypingCadence.fixed(milliseconds: .max), .human(wordsPerMinute: .max)])
    func `extreme cadences never trap and stay bounded`(cadence: TypingCadence) {
        let timeout = PeekabooBridgeClient.typeActionsRequestTimeout(
            defaultTimeoutSec: 10,
            actions: [.text(String(repeating: "a", count: 10000))],
            cadence: cadence)

        #expect(timeout.isFinite)
        #expect(timeout >= 10)
        #expect(timeout <= PeekabooBridgeClient.maximumTypingRequestTimeoutSec)
    }

    @Test
    func `a short typed line keeps the default budget`() {
        let timeout = PeekabooBridgeClient.typeActionsRequestTimeout(
            defaultTimeoutSec: 10,
            actions: [.text("hello"), .key(.return)],
            cadence: .fixed(milliseconds: 15))

        #expect(timeout == 10)
    }
}
