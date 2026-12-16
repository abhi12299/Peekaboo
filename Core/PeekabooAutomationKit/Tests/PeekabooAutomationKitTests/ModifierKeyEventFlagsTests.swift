import CoreGraphics
import Testing
@testable import PeekabooAutomationKit

/// A hardware left Shift key-down carries 0x20020102 on this Mac: Shift, the left-Shift device bit (0x2) and
/// the non-coalesced bit (0x100). Clients that read the device bit to tell a press from a release must see the
/// same bits on synthetic events. Events are only created here, never posted.
@MainActor
struct ModifierKeyEventFlagsTests {
    @Test(arguments: [
        (CGKeyCode(0x38), CGEventFlags.maskShift, UInt64(0x2)),
        (CGKeyCode(0x3B), CGEventFlags.maskControl, UInt64(0x1)),
        (CGKeyCode(0x3A), CGEventFlags.maskAlternate, UInt64(0x20)),
        (CGKeyCode(0x37), CGEventFlags.maskCommand, UInt64(0x8)),
    ])
    func `a modifier key down carries its left device bit`(
        keyCode: CGKeyCode,
        flag: CGEventFlags,
        device: UInt64) throws
    {
        let event = try #require(ModifierKeyStrokePoster.makeEvent(
            ModifierKeyStroke(keyCode: keyCode, keyDown: true, flags: flag)))

        #expect(event.flags.rawValue & device == device)
        #expect(event.flags.rawValue & 0x100 == 0x100)
        #expect(event.flags.contains(flag))
    }

    @Test
    func `a character typed under shift keeps the device bit and the release clears it`() throws {
        let held = try #require(ModifierKeyStrokePoster.makeEvent(
            ModifierKeyStroke(keyCode: 0x00, keyDown: true, flags: .maskShift)))
        let release = try #require(ModifierKeyStrokePoster.makeEvent(
            ModifierKeyStroke(keyCode: 0x38, keyDown: false, flags: [])))

        #expect(held.flags.rawValue & 0x2 == 0x2)
        #expect(release.flags.rawValue & 0x2 == 0)
        #expect(!release.flags.contains(.maskShift))
    }
}

extension CGEventFlags {
    /// The modifier flags without device bits, for tests that compare which modifiers are held.
    var deviceIndependent: CGEventFlags {
        CGEventFlags(rawValue: self.rawValue & 0xFFFF_0000)
    }
}
