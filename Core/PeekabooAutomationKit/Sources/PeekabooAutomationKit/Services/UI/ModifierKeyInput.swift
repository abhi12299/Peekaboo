import AppKit
import CoreGraphics
import Foundation
import PeekabooFoundation

/// How a synthetic keyboard event tells the receiver which modifiers are down.
///
/// `flags` puts the modifiers on the character event only. `keys` also sends each modifier as its own
/// key-down and key-up. Remote-desktop clients read modifier state from those real modifier key events
/// and ignore flags on the character event.
enum ModifierKeyDeliveryMode: Equatable, Sendable {
    case flags
    case keys
}

/// One key-down or key-up in a modifier-key sequence.
struct ModifierKeyStroke: Equatable, Sendable {
    let keyCode: CGKeyCode
    let keyDown: Bool
    let flags: CGEventFlags
}

enum ModifierKeySequence {
    /// Modifier keys in press order. Fn has no key code that remote clients map, so it stays a flag.
    static let modifierKeys: [(flag: CGEventFlags, keyCode: CGKeyCode)] = [
        (.maskControl, 0x3B),
        (.maskAlternate, 0x3A),
        (.maskShift, 0x38),
        (.maskCommand, 0x37),
    ]

    /// Modifier key-downs, then the key down and up, then the modifier key-ups in reverse order.
    static func chord(keyCode: CGKeyCode, flags: CGEventFlags) -> [ModifierKeyStroke] {
        let pressed = self.modifierKeys.filter { flags.contains($0.flag) }
        let flagOnly = flags.subtracting(CGEventFlags(pressed.map(\.flag)))
        var strokes: [ModifierKeyStroke] = []
        var held = flagOnly
        for modifier in pressed {
            held.insert(modifier.flag)
            strokes.append(ModifierKeyStroke(keyCode: modifier.keyCode, keyDown: true, flags: held))
        }
        strokes.append(ModifierKeyStroke(keyCode: keyCode, keyDown: true, flags: held))
        // A flag-only modifier (Fn) has no key-up of its own, so the key-up drops its flag.
        held.remove(flagOnly)
        strokes.append(ModifierKeyStroke(keyCode: keyCode, keyDown: false, flags: held))
        for modifier in pressed.reversed() {
            held.remove(modifier.flag)
            strokes.append(ModifierKeyStroke(keyCode: modifier.keyCode, keyDown: false, flags: held))
        }
        return strokes
    }
}

/// Thrown when a modifier-key sequence stops after some events were posted.
/// Every key that was pressed has been released again before this is thrown.
struct ModifierKeySequenceInterrupted: Error {
    let emittedEventCount: Int
    let underlying: any Error
}

/// Thrown when a typing run stops after the character's own key-down was posted. Its key-up was posted during
/// cleanup, so the character was typed: callers report it as dispatched, not as a plain cancellation.
struct ModifierKeyCharacterInterrupted: Error {
    let underlying: any Error
}

/// Posts a modifier-key sequence with a pause between steps.
///
/// All events are created before the first one is posted. If a pause fails or the task is cancelled,
/// the remaining key-ups are posted at once, so no key or modifier is left held down.
@MainActor
struct ModifierKeyStrokePoster {
    typealias EventFactory = @MainActor (ModifierKeyStroke) -> CGEvent?

    let post: @MainActor (CGEvent) -> Void
    let sleep: @MainActor (UInt64) async throws -> Void
    let stepDelayNanoseconds: UInt64
    /// How long a plain key is held between its down and up. Defaults to the step delay.
    var keyHoldNanoseconds: UInt64?
    var makeEvent: EventFactory = Self.makeEvent

    init(
        post: @escaping @MainActor (CGEvent) -> Void,
        sleep: @escaping @MainActor (UInt64) async throws -> Void,
        stepDelayNanoseconds: UInt64,
        keyHoldNanoseconds: UInt64? = nil,
        makeEvent: @escaping EventFactory = Self.makeEvent)
    {
        self.post = post
        self.sleep = sleep
        self.stepDelayNanoseconds = stepDelayNanoseconds
        self.keyHoldNanoseconds = keyHoldNanoseconds
        self.makeEvent = makeEvent
    }

    /// - Parameter pauses: pause after the stroke at that index, in place of the step delay.
    /// - Returns: the number of events posted.
    @discardableResult
    func post(
        _ strokes: [ModifierKeyStroke],
        pauses: [Int: UInt64] = [:],
        didPost: (@MainActor (ModifierKeyStroke) -> Void)? = nil) async throws -> Int
    {
        let events = try self.events(for: strokes)
        try Task.checkCancellation()
        var posted = 0
        var held: [CGKeyCode] = []
        do {
            for (index, event) in events.enumerated() {
                self.post(event)
                posted += 1
                didPost?(strokes[index])
                if strokes[index].keyDown {
                    held.append(strokes[index].keyCode)
                } else {
                    held.removeAll { $0 == strokes[index].keyCode }
                }
                guard index < events.count - 1 else { break }
                let pause = pauses[index] ?? self.stepDelayNanoseconds
                if pause > 0 {
                    try await self.sleep(pause)
                }
            }
        } catch {
            // Release what is down, newest first, using the planned key-up for each key.
            let postedBeforeError = posted
            for keyCode in held.reversed() {
                if let release = zip(strokes, events).dropFirst(postedBeforeError)
                    .first(where: { !$0.0.keyDown && $0.0.keyCode == keyCode })
                {
                    self.post(release.1)
                    posted += 1
                    didPost?(release.0)
                }
            }
            throw ModifierKeySequenceInterrupted(emittedEventCount: posted, underlying: error)
        }
        return posted
    }

    /// Posts without pauses. Used to release held keys after a failure.
    func postImmediately(_ strokes: [ModifierKeyStroke]) {
        for event in strokes.compactMap(self.makeEvent) {
            self.post(event)
        }
    }

    private func events(for strokes: [ModifierKeyStroke]) throws -> [CGEvent] {
        try strokes.map { stroke in
            guard let event = self.makeEvent(stroke) else {
                throw PeekabooError.operationError(message: "Failed to create keyboard events")
            }
            return event
        }
    }

    static func makeEvent(_ stroke: ModifierKeyStroke) -> CGEvent? {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: stroke.keyCode, keyDown: stroke.keyDown)
        else { return nil }
        event.flags = Self.hardwareFlags(stroke.flags)
        return event
    }

    /// Adds what a hardware keyboard sets next to the device-independent modifier flags: the left-side device
    /// bit of each held modifier (only left keys are pressed) and the non-coalesced bit.
    static func hardwareFlags(_ flags: CGEventFlags) -> CGEventFlags {
        var raw = flags.rawValue | Self.nonCoalescedBit
        for (flag, deviceBit) in Self.leftDeviceBits where flags.contains(flag) {
            raw |= deviceBit
        }
        return CGEventFlags(rawValue: raw)
    }

    /// IOKit NX_NONCOALSESCEDMASK and the NX_DEVICEL*KEYMASK bits.
    static let nonCoalescedBit: UInt64 = 0x100
    static let leftDeviceBits: [(CGEventFlags, UInt64)] = [
        (.maskControl, 0x1),
        (.maskShift, 0x2),
        (.maskCommand, 0x8),
        (.maskAlternate, 0x20),
    ]
}

extension ModifierKeyDeliveryMode {
    static let environmentKey = "PEEKABOO_MODIFIER_KEY_MODE"
    static let stepDelayEnvironmentKey = "PEEKABOO_MODIFIER_KEY_STEP_DELAY_MS"
    static let localStepDelayNanoseconds: UInt64 = 5_000_000
    static let remoteCanvasStepDelayNanoseconds: UInt64 = 15_000_000

    /// Real modifier key events are the default in every app. `PEEKABOO_MODIFIER_KEY_MODE=flags` turns them off.
    static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment) -> ModifierKeyDeliveryMode
    {
        environment[self.environmentKey]?.lowercased() == "flags" ? .flags : .keys
    }

    static let localKeyHoldNanoseconds: UInt64 = 1_000_000

    /// How long a plain key is held while typing: at most 1 ms locally, as before keys mode; a remote canvas
    /// keeps its step delay because it batches input.
    static func keyHoldNanoseconds(
        bundleIdentifier: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment) -> UInt64
    {
        let step = self.stepDelayNanoseconds(bundleIdentifier: bundleIdentifier, environment: environment)
        return RemoteCanvasApplications.contains(bundleIdentifier: bundleIdentifier, environment: environment)
            ? step
            : min(self.localKeyHoldNanoseconds, step)
    }

    /// Pause between the steps of a modifier-key sequence: short for local apps, longer for remote canvases,
    /// which batch input. `PEEKABOO_MODIFIER_KEY_STEP_DELAY_MS` overrides both.
    static func stepDelayNanoseconds(
        bundleIdentifier: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment) -> UInt64
    {
        if let raw = environment[self.stepDelayEnvironmentKey], let milliseconds = UInt64(raw), milliseconds <= 1000 {
            return milliseconds * 1_000_000
        }
        return RemoteCanvasApplications.contains(bundleIdentifier: bundleIdentifier, environment: environment)
            ? self.remoteCanvasStepDelayNanoseconds
            : self.localStepDelayNanoseconds
    }
}

/// Types characters as physical keys with real modifier key events, holding a modifier across a run of
/// characters that need it. Call `finish()` after the run, or `releaseNow()` after a failure.
@MainActor
final class ModifierKeyTypingSession {
    typealias StrokeResolver = @MainActor (Character) -> (keyCode: CGKeyCode, flags: CGEventFlags)?

    private let poster: ModifierKeyStrokePoster
    private let resolveStroke: StrokeResolver
    private var held: [(flag: CGEventFlags, keyCode: CGKeyCode)] = []

    init(poster: ModifierKeyStrokePoster, resolveStroke: @escaping StrokeResolver) {
        self.poster = poster
        self.resolveStroke = resolveStroke
    }

    /// - Returns: false when the character has no key on the layout; held modifiers are released first and
    ///   the caller must type the character another way.
    func type(_ character: Character) async throws -> Bool {
        guard let stroke = self.resolveStroke(character) else {
            try await self.finish()
            return false
        }
        let needed = ModifierKeySequence.modifierKeys.filter { stroke.flags.contains($0.flag) }
        var flags = self.heldFlags
        var strokes: [ModifierKeyStroke] = []
        for modifier in self.held.reversed() where !needed.contains(where: { $0.keyCode == modifier.keyCode }) {
            flags.remove(modifier.flag)
            strokes.append(ModifierKeyStroke(keyCode: modifier.keyCode, keyDown: false, flags: flags))
        }
        for modifier in needed where !self.held.contains(where: { $0.keyCode == modifier.keyCode }) {
            flags.insert(modifier.flag)
            strokes.append(ModifierKeyStroke(keyCode: modifier.keyCode, keyDown: true, flags: flags))
        }
        strokes.append(ModifierKeyStroke(keyCode: stroke.keyCode, keyDown: true, flags: flags))
        strokes.append(ModifierKeyStroke(keyCode: stroke.keyCode, keyDown: false, flags: flags))
        // Step delay between modifier events and their neighbours; a plain key is held for the key hold only.
        let pauses = [strokes.count - 2: self.poster.keyHoldNanoseconds ?? self.poster.stepDelayNanoseconds]
        try await self.post(strokes, pauses: pauses)
        return true
    }

    /// Presses a shortcut such as Cmd+A with real modifier keys, holding the key for `holdNanoseconds`.
    /// `character` is resolved on the current layout, so the shortcut follows the key's label.
    func chord(_ character: Character, flags: CGEventFlags, holdNanoseconds: UInt64) async throws {
        try await self.finish()
        let keyCode = self.resolveStroke(character)?.keyCode ?? 0x00
        let strokes = ModifierKeySequence.chord(keyCode: keyCode, flags: flags)
        let keyDownIndex = strokes.firstIndex { !Self.isModifier($0) && $0.keyDown } ?? 0
        try await self.post(strokes, pauses: [keyDownIndex: holdNanoseconds])
        await self.settleAfterRelease()
    }

    /// Releases every held modifier, then pauses one step so the next key action is separate from the release.
    func finish() async throws {
        let releases = self.releaseStrokes()
        guard !releases.isEmpty else { return }
        try await self.post(releases)
        await self.settleAfterRelease()
    }

    /// One step after the final release, so the next key action is separate from it. Every key is up by now,
    /// so a cancel here is ignored: it must not turn input that was fully sent into a plain cancellation.
    private func settleAfterRelease() async {
        if self.poster.stepDelayNanoseconds > 0 {
            try? await self.poster.sleep(self.poster.stepDelayNanoseconds)
        }
        self.lastEventWasModifier = nil
    }

    /// Releases every held modifier at once, without pauses.
    func releaseNow() {
        self.poster.postImmediately(self.releaseStrokes())
        self.held.removeAll()
    }

    private var heldFlags: CGEventFlags {
        CGEventFlags(self.held.map(\.flag))
    }

    private func releaseStrokes() -> [ModifierKeyStroke] {
        var flags = self.heldFlags
        return self.held.reversed().map { modifier in
            flags.remove(modifier.flag)
            return ModifierKeyStroke(keyCode: modifier.keyCode, keyDown: false, flags: flags)
        }
    }

    /// nil before the first event and after `finish()`; otherwise whether the last event was a modifier key.
    private var lastEventWasModifier: Bool?

    private func pause(_ nanoseconds: UInt64) async throws {
        guard nanoseconds > 0 else { return }
        do {
            try await self.poster.sleep(nanoseconds)
        } catch {
            self.releaseNow()
            throw error
        }
    }

    private func post(_ strokes: [ModifierKeyStroke], pauses: [Int: UInt64] = [:]) async throws {
        guard let first = strokes.first, let last = strokes.last else { return }
        if let lastEventWasModifier, lastEventWasModifier || Self.isModifier(first) {
            try await self.pause(self.poster.stepDelayNanoseconds)
        }
        self.postedCharacterKeyDown = false
        defer { self.lastEventWasModifier = Self.isModifier(last) }
        do {
            try await self.poster.post(strokes, pauses: pauses, didPost: self.record)
        } catch let interrupted as ModifierKeySequenceInterrupted {
            self.releaseNow()
            if self.postedCharacterKeyDown {
                throw ModifierKeyCharacterInterrupted(underlying: interrupted.underlying)
            }
            throw interrupted.underlying
        }
    }

    private var postedCharacterKeyDown = false

    private static func isModifier(_ stroke: ModifierKeyStroke) -> Bool {
        ModifierKeySequence.modifierKeys.contains { $0.keyCode == stroke.keyCode }
    }

    private func record(_ stroke: ModifierKeyStroke) {
        guard let modifier = ModifierKeySequence.modifierKeys.first(where: { $0.keyCode == stroke.keyCode })
        else {
            if stroke.keyDown { self.postedCharacterKeyDown = true }
            return
        }
        if stroke.keyDown {
            self.held.append(modifier)
        } else {
            self.held.removeAll { $0.keyCode == modifier.keyCode }
        }
    }
}

/// A synthetic input driver that can post raw keyboard events to the focused app.
/// Only the real driver conforms, so test doubles never reach the real event tap.
@MainActor
protocol ForegroundKeyboardEventPosting {
    func postForegroundKeyboardEvent(_ event: CGEvent)
}
