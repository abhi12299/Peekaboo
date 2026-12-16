import CoreGraphics
import Foundation
import PeekabooAutomationKit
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
        let capture = SequencedAreaCaptureService([RegionTestImages.png()])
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
        #expect(capture.capturedAreas.first == CGRect(x: 110, y: 70, width: 300, height: 40))
    }

    @Test
    func `region stable succeeds after the frames stop changing`() async throws {
        let frames = (0..<3).map { RegionTestImages.png(block: CGRect(x: 20 + $0 * 60, y: 5, width: 30, height: 30)) }
        let still = RegionTestImages.png(block: CGRect(x: 250, y: 5, width: 30, height: 30))
        let capture = SequencedAreaCaptureService(frames + [still, still, still])
        let response = try await self.verify(capture: capture, timeoutMilliseconds: 5000, stableSamples: 3)

        #expect(response.meta?.objectValue?["status"] == .string("satisfied"))
        #expect(response.meta?.objectValue?["sample_count"] == .int(6))
    }

    @Test
    func `region stable times out while every frame differs`() async throws {
        let frames = (0..<40).map { RegionTestImages.png(block: CGRect(x: $0 * 7, y: 5, width: 6, height: 30)) }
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

    init(_ texts: [String]) {
        self.texts = texts
    }

    func recognizeText(in _: Data, timeoutSeconds _: TimeInterval) async throws -> OCRTextResult {
        let text = self.lock.withLock { self.texts.count > 1 ? self.texts.removeFirst() : self.texts.first ?? "" }
        return OCRTextResult(
            observations: text.isEmpty ? [] : [OCRTextObservation(
                text: text, confidence: 1, boundingBox: CGRect(x: 0, y: 0, width: 1, height: 1))],
            imageSize: CGSize(width: 300, height: 40))
    }
}
