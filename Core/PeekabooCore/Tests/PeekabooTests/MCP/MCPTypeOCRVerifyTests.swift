import Foundation
import PeekabooAutomationKit
import PeekabooFoundation
import TachikomaMCP
import Testing
@testable import PeekabooAgentRuntime

/// Long lines typed into a remote desktop can arrive scrambled. verify=ocr reads the region back after typing and
/// reports a mismatch before the agent presses Enter.
@MainActor
@Suite(.serialized)
struct MCPTypeOCRVerifyTests {
    /// The typed text must end the current (last) line: a longer line, a garbled line under an old matching
    /// one, or a scrambled line is a mismatch. A line the terminal wrapped still matches.
    @Test(arguments: [
        ("PS C:\\> echo pypi", false),
        ("PS C:\\> echo pypi done", true),
        ("PS C:\\> cho pypiech", true),
        ("PS C:\\> echo pypi\nPS C:\\> cho pypiech", true),
        ("PS C:\\> echo py\npi", false),
    ])
    func `ocr verify accepts only the typed text at the end of the current line`(
        observed: String,
        mismatch: Bool) async throws
    {
        let automation = PacingRecordingTypeAutomation(accessibilityGranted: true)
        let capture = SequencedAreaCaptureService([RegionTestImages.png()])
        let context = await MCPToolTestHelpers.makeContext(automation: automation, screenCapture: capture)

        let response = try await MCPScreenRegionProbe.$ocrRecognizer.withValue(QueuedOCR([observed])) {
            try await TypeTool(context: context).execute(arguments: ToolArguments(raw: [
                "text": "echo pypi",
                "foreground": true,
                "roi": "10,10,600,30",
                "verify": "ocr",
            ]))
        }

        #expect(response.isError == mismatch)
        #expect(response.meta?.objectValue?["ocr_match"] == .bool(!mismatch))
        #expect(automation.typeActionsCallCount == 1)
    }

    /// The OCR read-back is evidence. When it fails after typing, the text was still sent: say so, keep the
    /// type metadata, and leave ocr_match unknown.
    @Test
    func `a failed ocr read back after typing says the text was dispatched`() async throws {
        let automation = PacingRecordingTypeAutomation(accessibilityGranted: true)
        let capture = SequencedAreaCaptureService([RegionTestImages.png()])
        capture.failingCaptures = [0]
        let context = await MCPToolTestHelpers.makeContext(automation: automation, screenCapture: capture)

        let response = try await TypeTool(context: context).execute(arguments: ToolArguments(raw: [
            "text": "echo pypi",
            "foreground": true,
            "roi": "10,10,600,30",
            "verify": "ocr",
        ]))

        #expect(response.isError)
        let text = response.content.compactMap { content -> String? in
            if case let .text(text, _, _) = content { return text }
            return nil
        }.joined()
        #expect(text.contains("was dispatched"))
        let meta = try #require(response.meta?.objectValue)
        #expect(meta["ocr_match"] == .null)
        #expect(meta["characters_typed"] != nil)
        #expect(automation.typeActionsCallCount == 1)
    }

    @Test
    func `ocr verify needs a region`() async throws {
        let automation = PacingRecordingTypeAutomation(accessibilityGranted: true)
        let context = await MCPToolTestHelpers.makeContext(automation: automation)

        let response = try await TypeTool(context: context).execute(arguments: ToolArguments(raw: [
            "text": "echo pypi",
            "foreground": true,
            "verify": "ocr",
        ]))

        #expect(response.isError)
        #expect(automation.typeActionsCallCount == 0)
    }
}
