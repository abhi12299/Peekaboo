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
    @Test(arguments: [("echo pypi done", false), ("cho pypiech done", true)])
    func `ocr verify reports a mismatch as an error`(observed: String, mismatch: Bool) async throws {
        let automation = PacingRecordingTypeAutomation(accessibilityGranted: true)
        let capture = SequencedAreaCaptureService([RegionTestImages.png()])
        let context = await MCPToolTestHelpers.makeContext(automation: automation, screenCapture: capture)

        let response = try await MCPScreenRegionProbe.$ocrRecognizer.withValue(QueuedOCR(["PS C:\\> " + observed])) {
            try await TypeTool(context: context).execute(arguments: ToolArguments(raw: [
                "text": "echo pypi",
                "foreground": true,
                "roi": "10,10,600,30",
                "verify": "ocr",
            ]))
        }

        #expect(response.isError == mismatch)
        let meta = try #require(response.meta?.objectValue)
        #expect(meta["ocr_match"] == .bool(!mismatch))
        #expect(meta["ocr_text"] == .string("PS C:\\> " + observed))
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
