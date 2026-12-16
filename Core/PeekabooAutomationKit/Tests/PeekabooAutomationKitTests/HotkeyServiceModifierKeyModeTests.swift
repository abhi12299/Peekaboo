import AppKit
import CoreGraphics
import Foundation
import PeekabooFoundation
import Testing
@testable import PeekabooAutomationKit

/// Remote-desktop clients read modifier state from real modifier key events, not from flags on the
/// character event. In modifier-key mode a foreground chord sends each modifier as its own key.
@MainActor
struct HotkeyServiceModifierKeyModeTests {
    typealias Event = ModifierKeyHotkeyFixture.PostedEvent

    @Test(arguments: [
        ("ctrl,shift,x", [
            Event(type: .flagsChanged, keyCode: 0x3B, flags: .maskControl),
            Event(type: .flagsChanged, keyCode: 0x38, flags: [.maskControl, .maskShift]),
            Event(type: .keyDown, keyCode: 0x07, flags: [.maskControl, .maskShift]),
            Event(type: .keyUp, keyCode: 0x07, flags: [.maskControl, .maskShift]),
            Event(type: .flagsChanged, keyCode: 0x38, flags: .maskControl),
            Event(type: .flagsChanged, keyCode: 0x3B, flags: []),
        ]),
        ("cmd,shift,4", [
            Event(type: .flagsChanged, keyCode: 0x38, flags: .maskShift),
            Event(type: .flagsChanged, keyCode: 0x37, flags: [.maskShift, .maskCommand]),
            Event(type: .keyDown, keyCode: 0x15, flags: [.maskShift, .maskCommand]),
            Event(type: .keyUp, keyCode: 0x15, flags: [.maskShift, .maskCommand]),
            Event(type: .flagsChanged, keyCode: 0x37, flags: .maskShift),
            Event(type: .flagsChanged, keyCode: 0x38, flags: []),
        ]),
        ("cmd,alt,k", [
            Event(type: .flagsChanged, keyCode: 0x3A, flags: .maskAlternate),
            Event(type: .flagsChanged, keyCode: 0x37, flags: [.maskAlternate, .maskCommand]),
            Event(type: .keyDown, keyCode: 0x28, flags: [.maskAlternate, .maskCommand]),
            Event(type: .keyUp, keyCode: 0x28, flags: [.maskAlternate, .maskCommand]),
            Event(type: .flagsChanged, keyCode: 0x37, flags: .maskAlternate),
            Event(type: .flagsChanged, keyCode: 0x3A, flags: []),
        ]),
        ("fn,f1", [
            Event(type: .keyDown, keyCode: 0x7A, flags: .maskSecondaryFn),
            Event(type: .keyUp, keyCode: 0x7A, flags: []),
        ]),
        ("return", [
            Event(type: .keyDown, keyCode: 0x24, flags: []),
            Event(type: .keyUp, keyCode: 0x24, flags: []),
        ]),
    ])
    func `default service nests real modifier keys around chords in a local app`(
        keys: String,
        expected: [Event]) async throws
    {
        let fixture = ModifierKeyHotkeyFixture(mode: nil)
        defer { fixture.removeCoordinationDirectory() }

        _ = try await fixture.makeService().hotkey(keys: keys, holdDuration: 0)

        #expect(fixture.events == expected)
    }

    @Test
    func `keys mode sends control as its own key around the chord`() async throws {
        let fixture = ModifierKeyHotkeyFixture(mode: .keys)
        defer { fixture.removeCoordinationDirectory() }

        let result = try await fixture.makeService().hotkey(keys: "ctrl,c", holdDuration: 0)

        #expect(fixture.events == [
            .init(type: .flagsChanged, keyCode: 0x3B, flags: .maskControl),
            .init(type: .keyDown, keyCode: 0x08, flags: .maskControl),
            .init(type: .keyUp, keyCode: 0x08, flags: .maskControl),
            .init(type: .flagsChanged, keyCode: 0x3B, flags: []),
        ])
        #expect(result.outcome.delivery == .init(mechanism: .globalEvents, mode: .foreground))
    }

    @Test
    func `keys mode pauses between steps and holds the chord key`() async throws {
        let fixture = ModifierKeyHotkeyFixture(mode: .keys, stepDelayNanoseconds: 15_000_000)
        defer { fixture.removeCoordinationDirectory() }

        _ = try await fixture.makeService().hotkey(keys: "cmd,shift,v", holdDuration: 50)

        #expect(fixture.events.map(\.keyCode) == [0x38, 0x37, 0x09, 0x09, 0x37, 0x38])
        #expect(fixture.sleeps == [15_000_000, 15_000_000, 50_000_000, 15_000_000, 15_000_000])
        #expect(fixture.eventCountsAtSleep == [1, 2, 3, 4, 5])
    }

    @Test
    func `keys mode releases only the pressed modifiers when interrupted`() async throws {
        let fixture = ModifierKeyHotkeyFixture(
            mode: .keys,
            stepDelayNanoseconds: 15_000_000,
            sleepError: CancellationError())
        defer { fixture.removeCoordinationDirectory() }

        do {
            _ = try await fixture.makeService().hotkey(keys: "ctrl,c", holdDuration: 0)
            Issue.record("Expected the interrupted chord to throw")
        } catch let error as InputDeliveryIndeterminateError {
            #expect(error.emittedUnitCount == 2)
            #expect(error.delivery == .init(mechanism: .globalEvents, mode: .foreground))
        }
        #expect(fixture.events == [
            .init(type: .flagsChanged, keyCode: 0x3B, flags: .maskControl),
            .init(type: .flagsChanged, keyCode: 0x3B, flags: []),
        ])
    }
}

@MainActor
final class ModifierKeyHotkeyFixture {
    struct PostedEvent: Equatable {
        let type: CGEventType
        let keyCode: Int64
        let flags: CGEventFlags
    }

    private let coordinationRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("modifier-key-hotkey-\(UUID())")
    private let mode: ModifierKeyDeliveryMode?
    private let sleepError: (any Error)?
    private(set) var events: [PostedEvent] = []
    private(set) var sleeps: [UInt64] = []
    private(set) var eventCountsAtSleep: [Int] = []
    private(set) var resolvedApplications: [String?] = []

    private let stepDelayNanoseconds: UInt64

    /// - Parameter mode: nil keeps the service's own default mode and step delay.
    init(mode: ModifierKeyDeliveryMode?, stepDelayNanoseconds: UInt64 = 0, sleepError: (any Error)? = nil) {
        self.mode = mode
        self.stepDelayNanoseconds = stepDelayNanoseconds
        self.sleepError = sleepError
    }

    func makeService() -> HotkeyService {
        let foregroundEventPoster: @MainActor @Sendable (CGEvent) -> Void = { event in
            self.events.append(PostedEvent(
                type: event.type,
                keyCode: event.getIntegerValueField(.keyboardEventKeycode),
                flags: event.flags.deviceIndependent))
        }
        let holdSleeper: @MainActor @Sendable (UInt64) async throws -> Void = { nanoseconds in
            self.sleeps.append(nanoseconds)
            self.eventCountsAtSleep.append(self.events.count)
            if let sleepError = self.sleepError {
                throw sleepError
            }
        }
        let executor = DesktopOperationExecutor(
            laneCoordinator: DesktopOperationLaneCoordinator(coordinationRootURL: self.coordinationRoot))
        guard let mode = self.mode else {
            return HotkeyService(
                inputPolicy: UIInputPolicy(defaultStrategy: .synthOnly),
                postEventAccessEvaluator: { false },
                eventPoster: { _, _ in Issue.record("Foreground fixture unexpectedly posted targeted input") },
                foregroundEventPoster: foregroundEventPoster,
                frontmostApplicationResolver: { nil },
                holdSleeper: holdSleeper,
                desktopOperationExecutor: executor)
        }
        return HotkeyService(
            inputPolicy: UIInputPolicy(defaultStrategy: .synthOnly),
            postEventAccessEvaluator: { false },
            eventPoster: { _, _ in Issue.record("Foreground fixture unexpectedly posted targeted input") },
            foregroundEventPoster: foregroundEventPoster,
            frontmostApplicationResolver: { nil },
            holdSleeper: holdSleeper,
            desktopOperationExecutor: executor,
            modifierKeyMode: { application in
                self.resolvedApplications.append(application?.bundleIdentifier)
                return mode
            },
            modifierKeyStepDelay: { _ in self.stepDelayNanoseconds })
    }

    func removeCoordinationDirectory() {
        try? FileManager.default.removeItem(at: self.coordinationRoot)
    }
}
