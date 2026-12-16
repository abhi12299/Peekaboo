import AppKit
import enum AXorcist.MouseButton
import enum AXorcist.SpecialKey
import CoreGraphics
import Foundation
import PeekabooFoundation
import Testing
@testable import PeekabooAutomationKit

/// Foreground typing sends Shift and Option as real modifier key events, so receivers that read modifier
/// state from key events (remote-desktop clients) get the same text as local apps.
@MainActor
struct TypeServiceModifierKeyTypingTests {
    typealias Event = ModifierKeyTypingFixture.PostedEvent

    @Test
    func `a run of shifted characters shares one shift hold`() async throws {
        let fixture = ModifierKeyTypingFixture()
        defer { fixture.cleanup() }

        _ = try await fixture.service.typeActions([.text("A:")], cadence: .fixed(milliseconds: 0), snapshotId: nil)

        #expect(fixture.events == [
            Event(type: .flagsChanged, keyCode: 0x38, flags: .maskShift),
            Event(type: .keyDown, keyCode: 0x00, flags: .maskShift),
            Event(type: .keyUp, keyCode: 0x00, flags: .maskShift),
            Event(type: .keyDown, keyCode: 0x29, flags: .maskShift),
            Event(type: .keyUp, keyCode: 0x29, flags: .maskShift),
            Event(type: .flagsChanged, keyCode: 0x38, flags: []),
        ])
        #expect(fixture.synthetic.typedText.isEmpty)
    }

    @Test
    func `a driver that posts keyboard events gets real shift keys by default`() async throws {
        let driver = PostingModifierKeyTypingSyntheticDriver()
        let coordinationRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("modifier-key-default-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: coordinationRoot) }
        let service = TypeService(
            inputPolicy: UIInputPolicy(defaultStrategy: .synthOnly),
            syntheticInputDriver: driver,
            randomSource: SystemTypingCadenceRandomSource(),
            focusedElementSecurityProbe: { _ in false },
            desktopOperationExecutor: DesktopOperationExecutor(laneCoordinator: DesktopOperationLaneCoordinator(
                coordinationRootURL: coordinationRoot)))

        _ = try await service.typeActions([.text("A")], cadence: .fixed(milliseconds: 0), snapshotId: nil)

        // "A" needs Shift on every Latin layout; its key code depends on the layout.
        #expect(driver.events.first == Event(type: .flagsChanged, keyCode: 0x38, flags: .maskShift))
        #expect(driver.events.last == Event(type: .flagsChanged, keyCode: 0x38, flags: []))
        #expect(driver.events.map(\.type) == [.flagsChanged, .keyDown, .keyUp, .flagsChanged])
        #expect(driver.typedText.isEmpty)
    }

    @Test
    func `changing modifiers releases the old one before pressing the next`() async throws {
        let fixture = ModifierKeyTypingFixture()
        defer { fixture.cleanup() }

        _ = try await fixture.service.typeActions([.text("aB@\n")], cadence: .fixed(milliseconds: 0), snapshotId: nil)

        #expect(fixture.events == [
            Event(type: .keyDown, keyCode: 0x00, flags: []),
            Event(type: .keyUp, keyCode: 0x00, flags: []),
            Event(type: .flagsChanged, keyCode: 0x38, flags: .maskShift),
            Event(type: .keyDown, keyCode: 0x0B, flags: .maskShift),
            Event(type: .keyUp, keyCode: 0x0B, flags: .maskShift),
            Event(type: .flagsChanged, keyCode: 0x38, flags: []),
            Event(type: .flagsChanged, keyCode: 0x3A, flags: .maskAlternate),
            Event(type: .keyDown, keyCode: 0x13, flags: .maskAlternate),
            Event(type: .keyUp, keyCode: 0x13, flags: .maskAlternate),
            Event(type: .flagsChanged, keyCode: 0x3A, flags: []),
            Event(type: .keyDown, keyCode: 0x24, flags: []),
            Event(type: .keyUp, keyCode: 0x24, flags: []),
        ])
    }

    @Test
    func `a character with no key releases shift and falls back to unicode typing`() async throws {
        let fixture = ModifierKeyTypingFixture()
        defer { fixture.cleanup() }

        _ = try await fixture.service.typeActions([.text("Aé")], cadence: .fixed(milliseconds: 0), snapshotId: nil)

        #expect(fixture.events == [
            Event(type: .flagsChanged, keyCode: 0x38, flags: .maskShift),
            Event(type: .keyDown, keyCode: 0x00, flags: .maskShift),
            Event(type: .keyUp, keyCode: 0x00, flags: .maskShift),
            Event(type: .flagsChanged, keyCode: 0x38, flags: []),
        ])
        #expect(fixture.synthetic.typedText == ["é"])
    }

    @Test
    func `an interrupted run releases the held shift`() async {
        let fixture = ModifierKeyTypingFixture(stepDelayNanoseconds: 5_000_000, sleepError: CancellationError())
        defer { fixture.cleanup() }

        await #expect(throws: (any Error).self) {
            _ = try await fixture.service.typeActions([.text("AB")], cadence: .fixed(milliseconds: 0), snapshotId: nil)
        }
        #expect(fixture.events == [
            Event(type: .flagsChanged, keyCode: 0x38, flags: .maskShift),
            Event(type: .flagsChanged, keyCode: 0x38, flags: []),
        ])
    }
}

extension TypeServiceModifierKeyTypingTests {
    /// The character's key-down was posted before the cancel, and its key-up follows in cleanup: the character
    /// was typed, so the caller must not see a plain cancellation it could retry.
    @Test
    func `a cancel inside the first character reports one dispatched unit`() async {
        let fixture = ModifierKeyTypingFixture(stepDelayNanoseconds: 5_000_000, sleepError: CancellationError())
        defer { fixture.cleanup() }

        let error = await #expect(throws: InputDeliveryIndeterminateError.self) {
            _ = try await fixture.service.typeActions([.text("a")], cadence: .fixed(milliseconds: 0), snapshotId: nil)
        }
        #expect(error?.emittedUnitCount == 1)
        #expect(fixture.events.map(\.type) == [.keyDown, .keyUp])
    }
}

extension TypeServiceModifierKeyTypingTests {
    static let shiftedAB: [Event] = [
        Event(type: .flagsChanged, keyCode: 0x38, flags: .maskShift),
        Event(type: .keyDown, keyCode: 0x00, flags: .maskShift),
        Event(type: .keyUp, keyCode: 0x00, flags: .maskShift),
        Event(type: .flagsChanged, keyCode: 0x38, flags: []),
        Event(type: .flagsChanged, keyCode: 0x38, flags: .maskShift),
        Event(type: .keyDown, keyCode: 0x0B, flags: .maskShift),
        Event(type: .keyUp, keyCode: 0x0B, flags: .maskShift),
        Event(type: .flagsChanged, keyCode: 0x38, flags: []),
    ]

    /// The Mac is shared: Shift held across a long pause would shift the user's own keys and clicks.
    @Test
    func `shift is released before a slow keystroke delay`() async throws {
        let fixture = ModifierKeyTypingFixture()
        defer { fixture.cleanup() }

        _ = try await fixture.service.typeActions([.text("AB")], cadence: .fixed(milliseconds: 150), snapshotId: nil)

        #expect(fixture.events == Self.shiftedAB)
    }

    @Test
    func `shift is released before a chunk pause`() async throws {
        let fixture = ModifierKeyTypingFixture()
        defer { fixture.cleanup() }
        let pacing = TypingPacing.Request(chunkSize: 1, chunkPauseMilliseconds: 150, minimumKeyDelayMilliseconds: 0)

        _ = try await TypingPacing.$requested.withValue(pacing) {
            try await fixture.service.typeActions([.text("AB")], cadence: .fixed(milliseconds: 0), snapshotId: nil)
        }

        #expect(fixture.events == Self.shiftedAB)
    }

    /// Step delay next to every modifier event, including after the final release, so the next key action is
    /// separated from it; a plain key is held for the short key hold only.
    @Test
    func `pauses sit next to modifier events and plain keys use the short hold`() async throws {
        let fixture = ModifierKeyTypingFixture(stepDelayNanoseconds: 5_000_000, keyHoldNanoseconds: 1_000_000)
        defer { fixture.cleanup() }

        _ = try await fixture.service.typeActions([.text("Ab")], cadence: .fixed(milliseconds: 0), snapshotId: nil)

        // Shift down | A down-up | (shift up next) | shift up | b down-up.
        #expect(fixture.sleeps == [5_000_000, 1_000_000, 5_000_000, 5_000_000, 1_000_000])
    }

    @Test
    func `plain local typing pauses only for the key hold`() async throws {
        let fixture = ModifierKeyTypingFixture(stepDelayNanoseconds: 5_000_000, keyHoldNanoseconds: 1_000_000)
        defer { fixture.cleanup() }

        _ = try await fixture.service.typeActions([.text("ab")], cadence: .fixed(milliseconds: 0), snapshotId: nil)

        #expect(fixture.sleeps == [1_000_000, 1_000_000])
    }
}

extension TypeServiceModifierKeyTypingTests {
    /// Clearing a field over RDP must send Cmd as a real key too, or the remote side gets a plain "a".
    @Test
    func `clearing a field sends select all with a real command key`() async throws {
        let fixture = ModifierKeyTypingFixture()
        defer { fixture.cleanup() }

        _ = try await fixture.service.typeActions([.clear], cadence: .fixed(milliseconds: 0), snapshotId: nil)

        #expect(fixture.events == [
            Event(type: .flagsChanged, keyCode: 0x37, flags: .maskCommand),
            Event(type: .keyDown, keyCode: 0x00, flags: .maskCommand),
            Event(type: .keyUp, keyCode: 0x00, flags: .maskCommand),
            Event(type: .flagsChanged, keyCode: 0x37, flags: []),
        ])
    }
}

extension TypeServiceModifierKeyTypingTests {
    @Test
    func `the simple type entry releases shift before a long typing delay`() async throws {
        let fixture = ModifierKeyTypingFixture()
        defer { fixture.cleanup() }

        _ = try await fixture.service.type(
            text: "AB",
            target: nil,
            clearExisting: false,
            typingDelay: 150,
            snapshotId: nil)

        #expect(fixture.events == Self.shiftedAB)
    }

    /// The pause after the final release only separates it from the next action. A cancel there must not turn
    /// text that was fully typed into a plain cancellation.
    @Test
    func `a cancel in the pause after the final release keeps the typed result`() async throws {
        // Sleeps: after shift down, key hold, before shift up, after shift up (fails).
        let fixture = ModifierKeyTypingFixture(stepDelayNanoseconds: 5_000_000, failingSleepIndex: 3)
        defer { fixture.cleanup() }

        _ = try await fixture.service.type(
            text: "A",
            target: nil,
            clearExisting: false,
            typingDelay: 0,
            snapshotId: nil)

        #expect(fixture.events.map(\.type) == [.flagsChanged, .keyDown, .keyUp, .flagsChanged])
    }

    @Test
    func `a cancel in the pause after select all keeps the clear`() async throws {
        // Sleeps: after cmd down, key hold, after a up, after cmd up (fails).
        let fixture = ModifierKeyTypingFixture(stepDelayNanoseconds: 5_000_000, failingSleepIndex: 3)
        defer { fixture.cleanup() }

        _ = try await fixture.service.typeActions([.clear], cadence: .fixed(milliseconds: 0), snapshotId: nil)

        #expect(fixture.events.map(\.type) == [.flagsChanged, .keyDown, .keyUp, .flagsChanged])
        #expect(fixture.synthetic.tappedKeys == [.delete])
    }
}

/// Test layout: lowercase letters and `;` unshifted, uppercase letters and `:` with Shift, `@` with Option.
@MainActor
func modifierKeyTestStroke(_ character: Character) -> (keyCode: CGKeyCode, flags: CGEventFlags)? {
    let letters: [Character: CGKeyCode] = ["a": 0x00, "b": 0x0B, "c": 0x08]
    switch character {
    case "\n": return (0x24, [])
    case "\t": return (0x30, [])
    case ";": return (0x29, [])
    case ":": return (0x29, .maskShift)
    case "@": return (0x13, .maskAlternate)
    default:
        let lower = Character(character.lowercased())
        guard let keyCode = letters[lower] else { return nil }
        return (keyCode, character == lower ? [] : .maskShift)
    }
}

@MainActor
final class ModifierKeyTypingFixture {
    struct PostedEvent: Equatable {
        let type: CGEventType
        let keyCode: Int64
        let flags: CGEventFlags
    }

    let synthetic = ModifierKeyTypingSyntheticDriver()
    private(set) var events: [PostedEvent] = []
    private(set) var sleeps: [UInt64] = []
    private(set) var service: TypeService!
    private let coordinationRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("modifier-key-typing-\(UUID().uuidString)", isDirectory: true)

    init(
        stepDelayNanoseconds: UInt64 = 0,
        keyHoldNanoseconds: UInt64? = nil,
        sleepError: (any Error)? = nil,
        failingSleepIndex: Int? = nil)
    {
        self.service = TypeService(
            inputPolicy: UIInputPolicy(defaultStrategy: .synthOnly),
            syntheticInputDriver: self.synthetic,
            randomSource: SystemTypingCadenceRandomSource(),
            focusedElementSecurityProbe: { _ in false },
            desktopOperationExecutor: DesktopOperationExecutor(laneCoordinator: DesktopOperationLaneCoordinator(
                coordinationRootURL: self.coordinationRoot)),
            modifierKeyTypingSession: {
                ModifierKeyTypingSession(
                    poster: ModifierKeyStrokePoster(
                        post: { event in
                            self.events.append(PostedEvent(
                                type: event.type,
                                keyCode: event.getIntegerValueField(.keyboardEventKeycode),
                                flags: event.flags.deviceIndependent))
                        },
                        sleep: { nanoseconds in
                            self.sleeps.append(nanoseconds)
                            if let sleepError { throw sleepError }
                            if let failingSleepIndex, self.sleeps.count - 1 == failingSleepIndex {
                                throw CancellationError()
                            }
                        },
                        stepDelayNanoseconds: stepDelayNanoseconds,
                        keyHoldNanoseconds: keyHoldNanoseconds ?? stepDelayNanoseconds),
                    resolveStroke: modifierKeyTestStroke)
            })
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: self.coordinationRoot)
    }
}

@MainActor
final class ModifierKeyTypingSyntheticDriver: SyntheticInputDriving {
    private let pointer = ClickRecordingSyntheticInputDriver()
    private(set) var typedText: [String] = []
    private(set) var tappedKeys: [SpecialKey] = []

    func type(_ text: String, delayPerCharacter _: TimeInterval) throws {
        self.typedText.append(text)
    }

    func tapKey(_ key: SpecialKey, modifiers _: CGEventFlags) throws {
        self.tappedKeys.append(key)
    }

    func hotkey(keys _: [String], holdDuration _: TimeInterval) throws {
        Issue.record("Unexpected synthetic hotkey")
    }

    func click(at point: CGPoint, button: MouseButton, count: Int) throws -> DesktopActionOutcome {
        try self.pointer.click(at: point, button: button, count: count)
    }

    func click(at point: CGPoint, button: MouseButton, count: Int, targetProcessIdentifier: pid_t) async throws
        -> DesktopActionOutcome
    {
        try await self.pointer.click(
            at: point, button: button, count: count, targetProcessIdentifier: targetProcessIdentifier)
    }

    func move(to point: CGPoint) throws {
        try self.pointer.move(to: point)
    }

    func currentLocation() -> CGPoint? {
        self.pointer.currentLocation()
    }

    func pressHold(at point: CGPoint, button: MouseButton, duration: TimeInterval) async throws {
        try await self.pointer.pressHold(at: point, button: button, duration: duration)
    }

    func scroll(deltaX: Double, deltaY: Double, at point: CGPoint?) throws {
        try self.pointer.scroll(deltaX: deltaX, deltaY: deltaY, at: point)
    }
}

@MainActor
final class PostingModifierKeyTypingSyntheticDriver: SyntheticInputDriving, ForegroundKeyboardEventPosting {
    private let base = ModifierKeyTypingSyntheticDriver()
    private(set) var events: [ModifierKeyTypingFixture.PostedEvent] = []
    var typedText: [String] { self.base.typedText }

    func postForegroundKeyboardEvent(_ event: CGEvent) {
        self.events.append(.init(
            type: event.type,
            keyCode: event.getIntegerValueField(.keyboardEventKeycode),
            flags: event.flags.deviceIndependent))
    }

    func type(_ text: String, delayPerCharacter: TimeInterval) throws {
        try self.base.type(text, delayPerCharacter: delayPerCharacter)
    }

    func tapKey(_ key: SpecialKey, modifiers: CGEventFlags) throws {
        try self.base.tapKey(key, modifiers: modifiers)
    }

    func hotkey(keys: [String], holdDuration: TimeInterval) throws {
        try self.base.hotkey(keys: keys, holdDuration: holdDuration)
    }

    func click(at point: CGPoint, button: MouseButton, count: Int) throws -> DesktopActionOutcome {
        try self.base.click(at: point, button: button, count: count)
    }

    func click(at point: CGPoint, button: MouseButton, count: Int, targetProcessIdentifier: pid_t) async throws
        -> DesktopActionOutcome
    {
        try await self.base.click(
            at: point, button: button, count: count, targetProcessIdentifier: targetProcessIdentifier)
    }

    func move(to point: CGPoint) throws {
        try self.base.move(to: point)
    }

    func currentLocation() -> CGPoint? {
        self.base.currentLocation()
    }

    func pressHold(at point: CGPoint, button: MouseButton, duration: TimeInterval) async throws {
        try await self.base.pressHold(at: point, button: button, duration: duration)
    }

    func scroll(deltaX: Double, deltaY: Double, at point: CGPoint?) throws {
        try self.base.scroll(deltaX: deltaX, deltaY: deltaY, at: point)
    }
}
