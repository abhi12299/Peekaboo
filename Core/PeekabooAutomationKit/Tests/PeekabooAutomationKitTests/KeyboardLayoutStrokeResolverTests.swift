import CoreGraphics
import Testing
@testable import PeekabooAutomationKit

/// The main key block is what a remote side maps to text. Keypad keys are numpad scancodes there, which a
/// terminal in application-keypad mode or a numpad shortcut reads differently.
@MainActor
struct KeyboardLayoutStrokeResolverTests {
    /// US-like fake layout: keypad 67 gives "*" and 69 gives "+" unshifted; the main block gives them with Shift.
    static func translate(_ keyCode: CGKeyCode, _ flags: CGEventFlags) -> (text: String, deadKeyState: UInt32)? {
        switch (keyCode, flags) {
        case (0x1C, .maskShift): ("*", 0)
        case (0x18, .maskShift): ("+", 0)
        case (0x18, []): ("=", 0)
        case (67, []): ("*", 0)
        case (69, []): ("+", 0)
        default: nil
        }
    }

    @Test(arguments: [(Character("*"), CGKeyCode(0x1C)), (Character("+"), CGKeyCode(0x18))])
    func `main block keys win over keypad keys`(character: Character, keyCode: CGKeyCode) throws {
        let stroke = try #require(KeyboardLayoutStrokeResolver.stroke(for: character, translatingWith: Self.translate))
        #expect(stroke.keyCode == keyCode)
        #expect(stroke.flags == .maskShift)
    }

    @Test
    func `a keypad only character still resolves`() throws {
        let stroke = try #require(KeyboardLayoutStrokeResolver.stroke(for: "*") { keyCode, flags in
            keyCode == 67 && flags.isEmpty ? ("*", 0) : nil
        })
        #expect(stroke.keyCode == 67)
    }

    @Test
    func `a CRLF line break is one return key`() throws {
        let stroke = try #require(KeyboardLayoutStrokeResolver.currentLayoutStroke(for: "\r\n"))
        #expect(stroke.keyCode == 0x24)
        #expect(stroke.flags.isEmpty)
    }
}
