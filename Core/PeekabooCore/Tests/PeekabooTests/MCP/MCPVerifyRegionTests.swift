import CoreGraphics
import Foundation
import PeekabooAutomationKit
import PeekabooAutomationKitTestSupport
import PeekabooFoundation
import TachikomaMCP
import Testing
@testable import PeekabooAgentRuntime

/// Pixel-only windows (remote desktops) have no accessibility tree to poll. Region predicates wait on OCR text
/// or on pixels that stop changing, inside one exact window.
@MainActor
@Suite(.serialized)
struct MCPVerifyRegionTests {
    nonisolated static let window = SystemWindowIdentity(
        windowID: 77,
        ownerProcessIdentifier: 4242,
        title: "VDI",
        bounds: CGRect(x: 100, y: 50, width: 800, height: 600),
        layer: 0,
        alpha: 1,
        isOnScreen: true,
        sharingState: nil)

    @Test
    func `region text succeeds on the sample where the text appears`() async throws {
        let capture = SequencedAreaCaptureService([Self.windowImage()])
        let ocr = QueuedOCR(["", "", "Ran 12 tests. Done"])
        let context = await MCPToolTestHelpers.makeContext(screenCapture: capture)
        let tool = VerifyStateTool(
            context: context,
            processStartIdentityProvider: { _ in 1 },
            windowIdentityProvider: { $0 == 77 ? Self.window : nil })

        let response = try await MCPScreenRegionProbe.$ocrRecognizer.withValue(ocr) {
            try await tool.execute(arguments: ToolArguments(raw: [
                "pid": 4242,
                "window_id": 77,
                "timeout_ms": 5000,
                "predicates": [[
                    "kind": "region_text",
                    "roi": ["x": 10, "y": 20, "width": 300, "height": 40],
                    "text": "Done",
                ]],
            ]))
        }

        #expect(!response.isError)
        let meta = try #require(response.meta?.objectValue)
        #expect(meta["status"] == .string("satisfied"))
        #expect(meta["sample_count"] == .int(3))
        #expect(meta["elapsed_ms"] != nil)
        // The exact window is captured and cropped, so a window on top cannot supply the text.
        #expect(capture.capturedAreas.isEmpty)
        #expect(capture.capturedWindowIDs.first == 77)
    }

    @Test
    func `region stable succeeds after the frames stop changing`() async throws {
        let frames = (0..<3).map { Self.windowImage(block: CGRect(x: 20 + $0 * 60, y: 5, width: 30, height: 30)) }
        let still = Self.windowImage(block: CGRect(x: 250, y: 5, width: 30, height: 30))
        let capture = SequencedAreaCaptureService(frames + [still, still, still])
        let response = try await self.verify(capture: capture, timeoutMilliseconds: 5000, stableSamples: 3)

        #expect(response.meta?.objectValue?["status"] == .string("satisfied"))
        #expect(response.meta?.objectValue?["sample_count"] == .int(6))
    }

    @Test
    func `region stable times out while every frame differs`() async throws {
        let frames = (0..<40).map { Self.windowImage(block: CGRect(x: $0 * 7, y: 5, width: 6, height: 30)) }
        let response = try await self.verify(
            capture: SequencedAreaCaptureService(frames),
            timeoutMilliseconds: 800,
            stableSamples: 2)

        #expect(response.meta?.objectValue?["status"] == .string("unsatisfied"))
    }

    @Test
    func `region predicates cannot be mixed with accessibility predicates`() async throws {
        let context = await MCPToolTestHelpers.makeContext(screenCapture: SequencedAreaCaptureService([]))
        let response = try await VerifyStateTool(context: context).execute(arguments: ToolArguments(raw: [
            "pid": 4242,
            "window_id": 77,
            "predicates": [
                ["kind": "region_stable", "roi": ["x": 0, "y": 0, "width": 10, "height": 10]],
                ["kind": "window_exists", "expected": true],
            ],
        ]))

        #expect(response.isError)
    }

    /// A 1x capture of the 800x600 pt window; `block` is in window points.
    static func windowImage(block: CGRect? = nil) -> Data {
        RegionTestImages.png(width: 800, height: 600, block: block)
    }

    func tool(
        capture: SequencedAreaCaptureService,
        applications: (any ApplicationServiceProtocol)? = nil,
        window: SystemWindowIdentity = MCPVerifyRegionTests.window,
        startIdentity: @escaping @Sendable (pid_t) -> UInt64? = { _ in 1 }) async -> VerifyStateTool
    {
        let context = await MCPToolTestHelpers.makeContext(screenCapture: capture, applications: applications)
        return VerifyStateTool(
            context: context,
            processStartIdentityProvider: startIdentity,
            windowIdentityProvider: { $0 == 77 ? window : nil })
    }

    nonisolated(unsafe) static let textPredicate: [String: Any] = [
        "kind": "region_text",
        "roi": ["x": 10, "y": 20, "width": 300, "height": 40],
        "text": "Done",
    ]

    enum BadRegionRequest: String, CaseIterable, Sendable {
        case appAndPID, outOfRangePID, windowTitle, windowIndex, finalScreenshot, singleStableSample
        case textAndPattern, emptyPattern

        var arguments: [String: Any] {
            var predicate = MCPVerifyRegionTests.textPredicate
            var arguments: [String: Any] = ["pid": 4242, "window_id": 77, "timeout_ms": 1000]
            switch self {
            case .appAndPID: arguments["app"] = "VDI"
            case .outOfRangePID: arguments["pid"] = 5_000_000_000
            case .windowTitle: arguments["window_title"] = "VDI"
            case .windowIndex: arguments["window_index"] = 0
            case .finalScreenshot: arguments["final_screenshot"] = true
            case .singleStableSample:
                arguments["stable_samples"] = 1
                predicate = ["kind": "region_stable", "roi": ["x": 10, "y": 20, "width": 300, "height": 40]]
            case .textAndPattern: predicate["pattern"] = "Done"
            case .emptyPattern:
                predicate.removeValue(forKey: "text")
                predicate["pattern"] = ""
            }
            arguments["predicates"] = [predicate]
            return arguments
        }
    }

    /// Inputs that would read the wrong window or wait forever are refused before any capture.
    @Test(arguments: BadRegionRequest.allCases)
    func `region requests that cannot be honoured are refused`(request: BadRegionRequest) async throws {
        let capture = SequencedAreaCaptureService([Self.windowImage()])

        let response = try await self.tool(capture: capture).execute(arguments: ToolArguments(raw: request.arguments))

        #expect(response.isError)
        #expect(capture.capturedWindowIDs.isEmpty)
    }

    /// app resolves to its PID; a window owned by another process is not this app's.
    @Test
    func `an app whose process does not own the window is unknown`() async throws {
        let capture = SequencedAreaCaptureService([Self.windowImage()])
        let applications = MockApplicationService(applications: [AutomationTestFixtures.application(
            processIdentifier: 999, processStartIdentity: 9, bundleIdentifier: "com.example.other", name: "Other")])

        let response = try await self.tool(capture: capture, applications: applications)
            .execute(arguments: ToolArguments(raw: [
                "app": "Other", "window_id": 77, "timeout_ms": 1000, "predicates": [Self.textPredicate],
            ]))

        #expect(response.meta?.objectValue?["status"] == .string("unknown"))
        #expect(capture.capturedWindowIDs.isEmpty)
    }

    @Test
    func `a window that is not on screen is unknown`() async throws {
        let capture = SequencedAreaCaptureService([Self.windowImage()])
        let hidden = SystemWindowIdentity(
            windowID: 77, ownerProcessIdentifier: 4242, title: "VDI",
            bounds: CGRect(x: 100, y: 50, width: 800, height: 600),
            layer: 0, alpha: 1, isOnScreen: false, sharingState: nil)

        let response = try await self.tool(capture: capture, window: hidden).execute(arguments: ToolArguments(raw: [
            "pid": 4242, "window_id": 77, "timeout_ms": 1000, "predicates": [Self.textPredicate],
        ]))

        #expect(response.meta?.objectValue?["status"] == .string("unknown"))
        #expect(capture.capturedWindowIDs.isEmpty)
    }

    @Test
    func `an roi outside the window is refused`() async throws {
        let capture = SequencedAreaCaptureService([Self.windowImage()])
        var predicate = Self.textPredicate
        predicate["roi"] = ["x": 700, "y": 20, "width": 300, "height": 40]

        let response = try await self.tool(capture: capture).execute(arguments: ToolArguments(raw: [
            "pid": 4242, "window_id": 77, "timeout_ms": 1000, "predicates": [predicate],
        ]))

        #expect(response.isError)
        #expect(capture.capturedWindowIDs.isEmpty)
    }

    /// A sample that finishes after the deadline does not count, and OCR gets only the time that is left.
    @Test
    func `a sample that ends after the deadline is not satisfied`() async throws {
        let capture = SequencedAreaCaptureService([Self.windowImage()])
        let ocr = QueuedOCR(["Done"], delay: .milliseconds(400))

        let response = try await MCPScreenRegionProbe.$ocrRecognizer.withValue(ocr) {
            try await self.tool(capture: capture).execute(arguments: ToolArguments(raw: [
                "pid": 4242, "window_id": 77, "timeout_ms": 100, "predicates": [Self.textPredicate],
            ]))
        }

        #expect(response.meta?.objectValue?["status"] == .string("unsatisfied"))
        #expect((ocr.timeouts.first ?? 99) <= 0.1)
    }

    /// timeout_ms bounds the whole call, a stalled capture included.
    @Test
    func `a capture that outlasts the deadline still ends the call on time`() async throws {
        let capture = SequencedAreaCaptureService([Self.windowImage()])
        capture.windowCaptureDelay = .seconds(5)
        let started = ContinuousClock.now

        let response = try await self.tool(capture: capture).execute(arguments: ToolArguments(raw: [
            "pid": 4242, "window_id": 77, "timeout_ms": 200, "predicates": [Self.textPredicate],
        ]))

        #expect(response.meta?.objectValue?["status"] == .string("unsatisfied"))
        #expect(started.duration(to: .now) < .seconds(2))
    }

    /// Without a process generation the owner cannot be pinned.
    @Test
    func `an owner without a process generation is unknown`() async throws {
        let capture = SequencedAreaCaptureService([Self.windowImage()])

        let response = try await self.tool(capture: capture, startIdentity: { _ in nil })
            .execute(arguments: ToolArguments(raw: [
                "pid": 4242, "window_id": 77, "timeout_ms": 1000, "predicates": [Self.textPredicate],
            ]))

        #expect(response.meta?.objectValue?["status"] == .string("unknown"))
        #expect(capture.capturedWindowIDs.isEmpty)
    }

    /// A window that moves or resizes while it is captured gives a frame mapped with the wrong size: that sample
    /// does not count.
    @Test
    func `a sample taken while the window changed does not count`() async throws {
        // Frames of the resized window, so only the change during the first capture can drop a sample.
        let capture = SequencedAreaCaptureService([RegionTestImages.png(width: 900, height: 600)])
        let lookups = LookupCounter()
        let resized = SystemWindowIdentity(
            windowID: 77, ownerProcessIdentifier: 4242, title: "VDI",
            bounds: CGRect(x: 100, y: 50, width: 900, height: 600),
            layer: 0, alpha: 1, isOnScreen: true, sharingState: nil)
        let context = await MCPToolTestHelpers.makeContext(screenCapture: capture)
        let tool = VerifyStateTool(
            context: context,
            processStartIdentityProvider: { _ in 1 },
            windowIdentityProvider: { _ in lookups.next() == 0 ? Self.window : resized })

        let response = try await MCPScreenRegionProbe.$ocrRecognizer.withValue(QueuedOCR(["Done"])) {
            try await tool.execute(arguments: ToolArguments(raw: [
                "pid": 4242, "window_id": 77, "timeout_ms": 5000, "predicates": [Self.textPredicate],
            ]))
        }

        #expect(response.meta?.objectValue?["status"] == .string("satisfied"))
        #expect(response.meta?.objectValue?["sample_count"] == .int(2))
    }

    /// A frame whose size does not fit the window read before and after it (it changed and changed back during
    /// the capture) is not mapped with the wrong size: that sample does not count.
    @Test(arguments: [true, false])
    func `a capture that does not match the window does not count`(byReceipt: Bool) async throws {
        let capture: SequencedAreaCaptureService
        if byReceipt {
            capture = SequencedAreaCaptureService([Self.windowImage()])
            capture.reportedWindowBounds = [
                CGRect(x: 100, y: 50, width: 900, height: 600),
                Self.window.bounds,
            ]
        } else {
            capture = SequencedAreaCaptureService([
                RegionTestImages.png(width: 900, height: 600),
                Self.windowImage(),
            ])
        }

        let response = try await MCPScreenRegionProbe.$ocrRecognizer.withValue(QueuedOCR(["Done"])) {
            try await self.tool(capture: capture).execute(arguments: ToolArguments(raw: [
                "pid": 4242, "window_id": 77, "timeout_ms": 5000, "predicates": [Self.textPredicate],
            ]))
        }

        #expect(response.meta?.objectValue?["status"] == .string("satisfied"))
        #expect(response.meta?.objectValue?["sample_count"] == .int(2))
    }

    private func verify(
        capture: SequencedAreaCaptureService,
        timeoutMilliseconds: Int,
        stableSamples: Int) async throws -> ToolResponse
    {
        let context = await MCPToolTestHelpers.makeContext(screenCapture: capture)
        let tool = VerifyStateTool(
            context: context,
            processStartIdentityProvider: { _ in 1 },
            windowIdentityProvider: { $0 == 77 ? Self.window : nil })
        return try await tool.execute(arguments: ToolArguments(raw: [
            "pid": 4242,
            "window_id": 77,
            "timeout_ms": timeoutMilliseconds,
            "stable_samples": stableSamples,
            "predicates": [["kind": "region_stable", "roi": ["x": 0, "y": 0, "width": 300, "height": 40]]],
        ]))
    }
}

/// Returns queued OCR text, one entry per call; the last entry repeats.
final class QueuedOCR: OCRRecognizing, @unchecked Sendable {
    private let lock = NSLock()
    private var texts: [String]
    private let delay: Duration?
    private(set) var timeouts: [TimeInterval] = []

    init(_ texts: [String], delay: Duration? = nil) {
        self.texts = texts
        self.delay = delay
    }

    func recognizeText(in _: Data, timeoutSeconds: TimeInterval) async throws -> OCRTextResult {
        self.lock.withLock { self.timeouts.append(timeoutSeconds) }
        if let delay { try await Task.sleep(for: delay) }
        let text = self.lock.withLock { self.texts.count > 1 ? self.texts.removeFirst() : self.texts.first ?? "" }
        // One observation per line, in Vision's convention: normalized, origin at the bottom left. They are
        // returned bottom line first, so a reader must sort them into reading order.
        let lines = text.isEmpty ? [] : text.components(separatedBy: "\n")
        let height = 1 / CGFloat(max(lines.count, 1))
        let observations = lines.enumerated().map { index, line in
            OCRTextObservation(
                text: line,
                confidence: 1,
                boundingBox: CGRect(x: 0, y: 1 - CGFloat(index + 1) * height, width: 1, height: height))
        }
        return OCRTextResult(observations: observations.reversed(), imageSize: CGSize(width: 300, height: 40))
    }
}

final class LookupCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() -> Int {
        self.lock.withLock {
            defer { self.count += 1 }
            return self.count
        }
    }
}
