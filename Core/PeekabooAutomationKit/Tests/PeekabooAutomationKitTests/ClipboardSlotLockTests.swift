import Foundation
import Testing
@testable import PeekabooAutomationKit

/// The slot lock must hold for any slot name; it never runs a slot change unlocked.
struct ClipboardSlotLockTests {
    @Test
    func `a long non ASCII slot name still gets a lock file`() throws {
        let name = "boo.peekaboo.clipboard.slot." + String(repeating: "漢", count: 120)

        let path = ClipboardSlotLock.lockPath(for: name)

        #expect(URL(fileURLWithPath: path).lastPathComponent.utf8.count < 100)
        #expect(ClipboardSlotLock.lockPath(for: name) == path)
        #expect(ClipboardSlotLock.lockPath(for: name + "x") != path)
        let ran = try ClipboardSlotLock.withLock(name) { true }
        #expect(ran)
    }

    @Test
    func `a lock that cannot be taken refuses the change`() {
        var ran = false
        #expect(throws: ClipboardServiceError.self) {
            try ClipboardSlotLock.withLock("slot", path: "/nonexistent-dir/peekaboo.lock") { ran = true }
        }
        #expect(!ran)
    }
}
