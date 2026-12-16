import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Finds the physical key and the Shift/Option modifiers that produce a character on the current layout.
enum KeyboardLayoutStrokeResolver {
    typealias Translate = (CGKeyCode, CGEventFlags) -> (text: String, deadKeyState: UInt32)?

    @MainActor
    static func currentLayoutStroke(for character: Character) -> (keyCode: CGKeyCode, flags: CGEventFlags)? {
        switch character {
        case "\n", "\r", "\r\n": return (CGKeyCode(kVK_Return), [])
        case "\t": return (CGKeyCode(kVK_Tab), [])
        default: break
        }
        guard
            let inputSource = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
            let rawLayoutData = TISGetInputSourceProperty(inputSource, kTISPropertyUnicodeKeyLayoutData)
        else {
            return nil
        }
        let layoutData = Unmanaged<CFData>.fromOpaque(rawLayoutData).takeUnretainedValue()
        guard let layoutBytes = CFDataGetBytePtr(layoutData) else { return nil }
        let layout = UnsafeRawPointer(layoutBytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        return self.stroke(for: character) { keyCode, flags in
            self.translate(keyCode: keyCode, flags: flags, layout: layout)
        }
    }

    /// Searches printable ASCII only; other characters return nil and are typed as Unicode events.
    static func stroke(
        for character: Character,
        translatingWith translate: Translate) -> (keyCode: CGKeyCode, flags: CGEventFlags)?
    {
        let expected = String(character)
        guard expected.unicodeScalars.count == 1,
              let scalar = expected.unicodeScalars.first,
              (0x20...0x7E).contains(scalar.value)
        else {
            return nil
        }
        let modifierOptions: [CGEventFlags] = [[], .maskShift, .maskAlternate, [.maskShift, .maskAlternate]]
        // Main key block first, with any modifier, then the rest (keypad, function keys). A remote side reads
        // keypad keys as numpad scancodes, which some apps treat differently from the typed character.
        for keyCodes in [Self.mainBlockKeyCodes, Self.otherKeyCodes] {
            for flags in modifierOptions {
                for keyCode in keyCodes {
                    guard let translation = translate(keyCode, flags),
                          translation.deadKeyState == 0,
                          translation.text == expected
                    else { continue }
                    return (keyCode, flags)
                }
            }
        }
        return nil
    }

    /// kVK_ANSI_A (0x00) through kVK_ANSI_Grave (0x32), which includes the ISO section key (0x0A).
    static let mainBlockKeyCodes = Array(CGKeyCode(0)...CGKeyCode(0x32))
    static let otherKeyCodes = Array(CGKeyCode(0x33)...CGKeyCode(127))

    private static func translate(
        keyCode: CGKeyCode,
        flags: CGEventFlags,
        layout: UnsafePointer<UCKeyboardLayout>) -> (text: String, deadKeyState: UInt32)?
    {
        var carbonModifiers: UInt32 = 0
        if flags.contains(.maskShift) { carbonModifiers |= UInt32(shiftKey) }
        if flags.contains(.maskAlternate) { carbonModifiers |= UInt32(optionKey) }
        var deadKeyState: UInt32 = 0
        var actualLength = 0
        var codeUnits = [UniChar](repeating: 0, count: 8)
        let status = UCKeyTranslate(
            layout,
            keyCode,
            UInt16(kUCKeyActionDown),
            (carbonModifiers >> 8) & 0xFF,
            UInt32(LMGetKbdType()),
            OptionBits(0),
            &deadKeyState,
            codeUnits.count,
            &actualLength,
            &codeUnits)
        guard status == noErr else { return nil }
        return (String(utf16CodeUnits: codeUnits, count: actualLength), deadKeyState)
    }
}
