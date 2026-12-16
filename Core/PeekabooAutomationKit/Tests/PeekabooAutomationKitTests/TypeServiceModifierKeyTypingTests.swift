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

    init(stepDelayNanoseconds: UInt64 = 0, sleepError: (any Error)? = nil) {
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
                                flags: event.flags))
                        },
                        sleep: { nanoseconds in
                            self.sleeps.append(nanoseconds)
                            if let sleepError { throw sleepError }
                        },
                        stepDelayNanoseconds: stepDelayNanoseconds),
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
            flags: event.flags))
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
