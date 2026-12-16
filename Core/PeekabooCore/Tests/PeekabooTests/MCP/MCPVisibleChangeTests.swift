import Foundation
import PeekabooAutomationKit
import PeekabooFoundation
import TachikomaMCP
import Testing
@testable import PeekabooAgentRuntime

/// Pixel-only windows (remote desktops) give no accessibility read-back. With a region, type and press compare
/// it before and after, and report whether it visibly changed. That is evidence, not verified delivery.
@MainActor
@Suite(.serialized)
struct MCPVisibleChangeTests {
    @Test(arguments: [true, false])
    func `type with a region reports whether it visibly changed`(changes: Bool) async throws {
        let before = RegionTestImages.png()
        let after = changes ? RegionTestImages.png(block: RegionTestImages.glyph) : before
        let capture = SequencedAreaCaptureService([before, after])
        let automation = PacingRecordingTypeAutomation(accessibilityGranted: true)
        let context = await MCPToolTestHelpers.makeContext(automation: automation, screenCapture: capture)

        let response = try await TypeTool(context: context).execute(arguments: ToolArguments(raw: [
            "text": "a",
            "foreground": true,
            "roi": "100,200,300,40",
        ]))

        #expect(!response.isError)
        let meta = try #require(response.meta?.objectValue)
        #expect(meta["visible_change"] == .string(changes ? "changed" : "unchanged"))
        #expect(capture.capturedAreas == [
            CGRect(x: 100, y: 200, width: 300, height: 40),
            CGRect(x: 100, y: 200, width: 300, height: 40),
        ])
    }

    @Test
    func `press with a region reports whether it visibly changed`() async throws {
        let capture = SequencedAreaCaptureService([
            RegionTestImages.png(),
            RegionTestImages.png(block: RegionTestImages.glyph),
        ])
        let automation = HotkeyCountingAutomation(accessibilityGranted: true)
        let context = await MCPToolTestHelpers.makeContext(automation: automation, screenCapture: capture)

        let response = try await PressTool(context: context).execute(arguments: ToolArguments(raw: [
            "keys": ["return"],
            "foreground": true,
            "roi": "10,10,300,40",
        ]))

        #expect(!response.isError)
        #expect(response.meta?.objectValue?["visible_change"] == .string("changed"))
        #expect(automation.hotkeys.count == 1)
        #expect(capture.capturedAreas.count == 2)
    }
}
