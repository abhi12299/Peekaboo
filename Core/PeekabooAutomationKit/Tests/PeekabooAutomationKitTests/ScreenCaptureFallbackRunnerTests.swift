import CoreGraphics
import Darwin
import Foundation
import PeekabooFoundation
import Testing
@testable @_spi(Testing) import PeekabooAutomationKit

@Suite(.serialized)
struct ScreenCaptureFallbackRunnerTests {
    @Test
    func `engine setting takes precedence even when empty and legacy disable applies last`() {
        let engine = "PEEKABOO_CAPTURE_ENGINE"
        let oldSetting = "PEEKABOO_USE_MODERN_CAPTURE"
        for setting in ["", "unknown", "AuTo"] {
            let apis = ScreenCaptureAPIResolver.resolve(environment: [engine: setting, oldSetting: "yes"])
            #expect(apis == [.legacy, .modern])
        }
        #expect(ScreenCaptureAPIResolver.resolve(environment: [oldSetting: "TrUe"]) == [.modern, .legacy])
        #expect(ScreenCaptureAPIResolver.resolve(environment: [engine: "ScK", oldSetting: "no"]) == [.modern])
        let disabled = [engine: "classic", "PEEKABOO_DISABLE_CGWINDOWLIST": "YES"]
        #expect(ScreenCaptureAPIResolver.resolve(environment: disabled) == [.modern])
    }

    /// While an overlay is on screen, auto mode tries ScreenCaptureKit (which excludes it) first; classic stays
    /// as the fallback. An explicit engine keeps its order.
    @Test
    @MainActor
    func `auto mode tries ScreenCaptureKit first while an overlay is on screen`() {
        PhantomCursorEndpoint.$overlayOwnersOverride.withValue([501]) {
            PhantomCursorEndpoint.$onScreenOverlaysOverride.withValue([77]) {
                #expect(ScreenCaptureService.overlayAwareOrder([.legacy, .modern]) == [.modern, .legacy])
                #expect(ScreenCaptureService.overlayAwareOrder([.legacy]) == [.legacy])
                #expect(!WatchCaptureFrameProvider.overlaysAllowLegacyAreaCapture)
            }
            PhantomCursorEndpoint.$onScreenOverlaysOverride.withValue([]) {
                #expect(ScreenCaptureService.overlayAwareOrder([.legacy, .modern]) == [.legacy, .modern])
            }
        }
    }

    /// Classic cannot exclude windows: with an overlay on screen it asks every renderer to hide it for a lease,
    /// captures only once nothing is on screen, and releases them after. A hidden overlay can stay in the window list
    /// for a moment after its renderer confirms (the window server applies the hide a little later), so the capture
    /// waits briefly for it to leave. A renderer that does not confirm, or an overlay that stays, refuses the capture.
    @Test(arguments: ClassicSuppressionCase.allCases)
    @MainActor
    func `classic capture suppresses overlays or refuses`(_ item: ClassicSuppressionCase) async throws {
        let suppressor = FakeOverlaySuppressor(confirms: item != .notConfirmed)
        let lateReads = ReadCounter()
        let onScreen: @Sendable () -> Set<CGWindowID>? = {
            if item == .leavesLate, suppressor.suppressed { return lateReads.next() <= 3 ? [77] : [] }
            return suppressor.suppressed && item != .stillOnScreen ? [] : (item == .nothingOnScreen ? [] : [77])
        }
        let run: () async throws -> Void = {
            try await PhantomCursorEndpoint.$overlayOwnersOverride.withValue([501]) {
                try await PhantomCursorEndpoint.$onScreenOverlaysProvider.withValue(onScreen) {
                    try await ScreenCaptureService.$overlaySuppressorOverride.withValue(suppressor) {
                        _ = try await ScreenCaptureService.withClassicOverlayGuard { 1 }
                    }
                }
            }
        }

        if item.captures {
            try await run()
        } else {
            await #expect(throws: OperationError.self) { try await run() }
        }
        #expect(suppressor.suppressCalls == (item == .nothingOnScreen ? 0 : 1))
        #expect(suppressor.released == (item != .nothingOnScreen && item != .notConfirmed))
    }

    @Test
    @MainActor
    func `auto capture falls back from quarantined or contended modern capture`() async throws {
        let failures: [PeekabooError] = [
            .captureFailed("ScreenCaptureKit is quarantined after an abandoned captureImage call"),
            .timeout(operation: "SCScreenshotManager waiting for ScreenCaptureKit gate", duration: 0.1),
        ]

        for modernFailure in failures {
            var attempts: [ScreenCaptureAPI] = []
            let runner = ScreenCaptureFallbackRunner(apis: [.modern, .legacy])
            let result = try await runner.runCapture(
                operationName: "captureWindow",
                logger: MockLoggingService().logger(category: "test"),
                correlationId: UUID().uuidString)
            { api in
                attempts.append(api)
                if api == .modern {
                    throw modernFailure
                }
                return Self.captureResult()
            }

            #expect(attempts == [.modern, .legacy])
            #expect(result.metadata.diagnostics?.engine == ScreenCaptureAPI.legacy.description)
            #expect(result.metadata.diagnostics?.fallbackReason?.contains("ScreenCaptureKit") == true)
        }
    }

    @Test
    @MainActor
    func `explicit modern capture fails honestly without legacy fallback`() async {
        var attempts: [ScreenCaptureAPI] = []
        let runner = ScreenCaptureFallbackRunner(apis: [.legacy, .modern])

        do {
            _ = try await runner.runCapture(
                operationName: "captureWindow",
                logger: MockLoggingService().logger(category: "test"),
                correlationId: UUID().uuidString,
                apis: runner.apis(for: .modern))
            { api in
                attempts.append(api)
                throw PeekabooError.captureFailed("ScreenCaptureKit is quarantined")
            }
            Issue.record("Expected explicit modern capture to fail")
        } catch {
            #expect(String(describing: error).contains("quarantined"))
        }
        #expect(attempts == [.modern])
    }

    @Test
    func `default resolver retains a safe legacy fallback`() {
        let apis = ScreenCaptureAPIResolver.resolve(environment: [:])
        #expect(apis.contains(.legacy))
        #expect(ScreenCaptureFallbackRunner(apis: apis).apis(for: .auto) == apis)
    }

    @Test
    @MainActor
    func `Bridge modern-first scope reorders only automatic capture and restores afterward`() async {
        let runner = ScreenCaptureFallbackRunner(apis: [.legacy, .modern])

        let scoped = await ScreenCaptureService.withModernFirstAutomaticCapture(true) {
            (
                auto: runner.apis(for: .auto),
                modern: runner.apis(for: .modern),
                legacy: runner.apis(for: .legacy))
        }

        #expect(scoped.auto == [.modern, .legacy])
        #expect(scoped.modern == [.modern])
        #expect(scoped.legacy == [.legacy])
        #expect(runner.apis(for: .auto) == [.legacy, .modern])
    }

    @Test
    @MainActor
    func `wedged system screencapture child is killed and reaped without blocking main actor`() async throws {
        let readyURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: readyURL) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "trap '' TERM; printf ready > \"$1\"; exec /bin/sleep 30", "fixture", readyURL.path]
        try process.run()
        defer {
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
        }
        // Start the timeout only after the child has installed its TERM handler.
        let readinessDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !FileManager.default.fileExists(atPath: readyURL.path), ContinuousClock.now < readinessDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(FileManager.default.fileExists(atPath: readyURL.path))
        let processIdentifier = process.processIdentifier
        let startedAt = ContinuousClock.now

        let heartbeat = ConfirmationRecorder()
        let waitTask = Task {
            try await LegacyScreenCaptureOperator.waitForSystemScreencaptureExit(
                process,
                timeoutSeconds: 0.05,
                operationName: "test screencapture")
        }
        Task { @MainActor in heartbeat.confirm() }
        try await Task.sleep(for: .milliseconds(10))
        #expect(heartbeat.wasConfirmed)
        await #expect(throws: PeekabooError.self) {
            try await waitTask.value
        }

        #expect(startedAt.duration(to: .now) < .seconds(2))
        #expect(!process.isRunning)
        #expect(process.terminationReason == .uncaughtSignal)
        #expect(process.terminationStatus == SIGKILL)
        errno = 0
        #expect(kill(processIdentifier, 0) == -1)
        #expect(errno == ESRCH)
    }

    private static func captureResult() -> CaptureResult {
        let size = CGSize(width: 20, height: 10)
        return CaptureResult(
            imageData: Data([1]),
            metadata: CaptureMetadata(
                size: size,
                mode: .window,
                diagnostics: CaptureDiagnostics(
                    requestedScale: .logical1x,
                    nativeScale: 1,
                    outputScale: 1,
                    scaleSource: "test",
                    finalPixelSize: size)))
    }
}

@MainActor
private final class ConfirmationRecorder {
    private(set) var wasConfirmed = false

    func confirm() {
        self.wasConfirmed = true
    }
}

/// A capture cancelled while it waits for a hidden overlay to leave the window list stops there: it reports the
/// cancellation, never runs the capture, and lets the renderers show their overlays again.
@Suite
struct ClassicGuardCancellationTests {
    @Test
    @MainActor
    func `a capture cancelled while it waits for the overlay to leave does not run`() async throws {
        let suppressor = FakeOverlaySuppressor(confirms: true)
        let reads = ReadCounter()
        let ran = ReadCounter()
        let task = Task { @MainActor in
            try await PhantomCursorEndpoint.$overlayOwnersOverride.withValue([501]) {
                try await PhantomCursorEndpoint.$onScreenOverlaysProvider.withValue({ _ = reads.next(); return [77] }) {
                    try await ScreenCaptureService.$overlaySuppressorOverride.withValue(suppressor) {
                        try await ScreenCaptureService.withClassicOverlayGuard { _ = ran.next() }
                    }
                }
            }
        }
        while !suppressor.suppressed { await Task.yield() }
        task.cancel()

        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ran.next() == 1)
        #expect(reads.next() < 10)
        #expect(suppressor.released)
    }
}

enum ClassicSuppressionCase: CaseIterable, Sendable {
    case nothingOnScreen
    case suppressed
    case notConfirmed
    case stillOnScreen
    /// Still in the window list for the first few reads after the renderer confirmed.
    case leavesLate

    var captures: Bool {
        self == .nothingOnScreen || self == .suppressed || self == .leavesLate
    }
}

final class ReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() -> Int {
        self.lock.withLock {
            self.count += 1
            return self.count
        }
    }
}

final class FakeOverlaySuppressor: OverlaySuppressing, @unchecked Sendable {
    private let lock = NSLock()
    private let confirms: Bool
    private var state = (suppressed: false, calls: 0, released: false)

    init(confirms: Bool) {
        self.confirms = confirms
    }

    var suppressed: Bool { self.lock.withLock { self.state.suppressed } }
    var suppressCalls: Int { self.lock.withLock { self.state.calls } }
    var released: Bool { self.lock.withLock { self.state.released } }

    func suppress(lease _: TimeInterval) async -> [pid_t]? {
        self.lock.withLock {
            self.state.calls += 1
            self.state.suppressed = self.confirms
        }
        return self.confirms ? [601] : nil
    }

    func release(_: [pid_t]) async {
        self.lock.withLock {
            self.state.released = true
            self.state.suppressed = false
        }
    }
}
