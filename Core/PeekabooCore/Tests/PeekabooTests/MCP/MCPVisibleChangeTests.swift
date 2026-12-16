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

    /// visible_change is evidence only. A capture that fails before or after the action never stops the action
    /// or changes its outcome; the evidence is reported as unavailable.
    @Test(arguments: [0, 1])
    func `a failed region capture never changes the type outcome`(failingCapture: Int) async throws {
        let capture = SequencedAreaCaptureService([RegionTestImages.png()])
        capture.failingCaptures = [failingCapture]
        let automation = PacingRecordingTypeAutomation(accessibilityGranted: true)
        let context = await MCPToolTestHelpers.makeContext(automation: automation, screenCapture: capture)

        let response = try await TypeTool(context: context).execute(arguments: ToolArguments(raw: [
            "text": "a",
            "foreground": true,
            "roi": "100,200,300,40",
        ]))

        #expect(!response.isError)
        #expect(automation.typeActionsCallCount == 1)
        #expect(response.meta?.objectValue?["visible_change"] == .string("unavailable"))
    }

    @Test
    func `a failed after capture keeps the press response`() async throws {
        let capture = SequencedAreaCaptureService([RegionTestImages.png()])
        capture.failingCaptures = [1]
        let automation = HotkeyCountingAutomation(accessibilityGranted: true)
        let context = await MCPToolTestHelpers.makeContext(automation: automation, screenCapture: capture)

        let response = try await PressTool(context: context).execute(arguments: ToolArguments(raw: [
            "keys": ["return"],
            "foreground": true,
            "roi": "10,10,300,40",
        ]))

        #expect(!response.isError)
        #expect(automation.hotkeys.count == 1)
        #expect(response.meta?.objectValue?["visible_change"] == .string("unavailable"))
    }

    /// A request cancelled while it waits for the redraw stops there: no after capture on a stale screen.
    @Test
    func `a cancelled request does not capture after the settle`() async {
        let capture = SequencedAreaCaptureService([RegionTestImages.png()])
        capture.cancellingCapture = 0
        let automation = PacingRecordingTypeAutomation(accessibilityGranted: true)
        let context = await MCPToolTestHelpers.makeContext(automation: automation, screenCapture: capture)

        _ = try? await TypeTool(context: context).execute(arguments: ToolArguments(raw: [
            "text": "a",
            "foreground": true,
            "roi": "100,200,300,40",
        ]))

        #expect(capture.capturedAreas.count == 1)
    }

    /// A finite but huge roi must be refused before any key is sent, not trap after.
    @Test
    func `an roi far outside any display is refused before typing`() async throws {
        let capture = SequencedAreaCaptureService([RegionTestImages.png()])
        let automation = PacingRecordingTypeAutomation(accessibilityGranted: true)
        let context = await MCPToolTestHelpers.makeContext(automation: automation, screenCapture: capture)

        let response = try await TypeTool(context: context).execute(arguments: ToolArguments(raw: [
            "text": "a",
            "foreground": true,
            "roi": "1e300,0,10,10",
        ]))

        #expect(response.isError)
        #expect(automation.typeActionsCallCount == 0)
    }

    /// press takes roi in every mode, as type does; the schema must say so.
    @Test
    func `the background-only press schema offers roi`() async {
        let context = await MCPToolTestHelpers.makeContext(executionPolicy: .backgroundOnly)
        let properties = PressTool(context: context).inputSchema.objectValue?["properties"]?.objectValue
        #expect(properties?["roi"] != nil)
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
