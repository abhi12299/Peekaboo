import CoreGraphics
import Foundation
import PeekabooAutomationKit
import PeekabooFoundation
import TachikomaMCP
import Testing
@testable import PeekabooAgentRuntime

/// Clicks in pixel-only windows have no element map to catch a target that moved. expect_text re-reads the target
/// just before the click and refuses on a mismatch; return_crop shows what the click hit.
@MainActor
@Suite(.serialized)
struct MCPClickExpectationTests {
    @Test(arguments: [("Cancel", false), ("Accept card", true)])
    func `expect text refuses a target that no longer shows the text`(observed: String, clicks: Bool) async throws {
        let automation = MockAutomationService(accessibilityGranted: true)
        let capture = SequencedAreaCaptureService([RegionTestImages.png()])
        let context = await MCPToolTestHelpers.makeContext(automation: automation, screenCapture: capture)

        let response = try await MCPScreenRegionProbe.$ocrRecognizer.withValue(QueuedOCR([observed])) {
            try await ClickTool(context: context).execute(arguments: ToolArguments(raw: [
                "coords": "500,300",
                "foreground": true,
                "expect_text": "Accept",
            ]))
        }

        #expect(response.isError == !clicks)
        #expect(automation.clickCalls.count == (clicks ? 1 : 0))
        #expect(capture.capturedAreas.first == CGRect(x: 420, y: 270, width: 160, height: 60))
    }

    @Test
    func `return crop attaches a crop centred on the click point`() async throws {
        let automation = MockAutomationService(accessibilityGranted: true)
        let capture = SequencedAreaCaptureService([RegionTestImages.png(width: 120, height: 120)])
        let context = await MCPToolTestHelpers.makeContext(automation: automation, screenCapture: capture)

        let response = try await ClickTool(context: context).execute(arguments: ToolArguments(raw: [
            "coords": "500,300",
            "foreground": true,
            "return_crop": true,
        ]))

        #expect(!response.isError)
        #expect(automation.clickCalls.count == 1)
        #expect(capture.capturedAreas == [CGRect(x: 440, y: 240, width: 120, height: 120)])
        #expect(response.content.contains { content in
            if case .image = content { return true }
            return false
        })
    }
}

extension MCPClickExpectationTests {
    @Test(arguments: [false, true])
    func `expect unchanged refuses when the target area moved since the snapshot`(moved: Bool) async throws {
        let automation = MockAutomationService(accessibilityGranted: true)
        // The snapshot is a 2x capture of a 1000x500 pt window at (100,50): one point is two pixels.
        let snapshotImage = RegionTestImages.png(
            width: 2000, height: 1000, block: CGRect(x: 960, y: 480, width: 80, height: 40))
        let sameArea = RegionTestImages.png(width: 120, height: 80, block: CGRect(x: 20, y: 20, width: 80, height: 40))
        let capture = SequencedAreaCaptureService([moved ? RegionTestImages.png(width: 120, height: 80) : sameArea])
        let bounds = CGRect(x: 100, y: 50, width: 1000, height: 500)
        let window = ServiceWindowInfo(
            windowID: 42, title: "VDI", bounds: bounds, index: 0,
            mutationIdentity: WindowMutationIdentity(
                windowID: 42, ownerProcessIdentifier: 111, ownerProcessStartIdentity: 7, capturedBounds: bounds))
        let context = await MCPToolTestHelpers.makeContext(
            automation: automation,
            screenCapture: capture,
            windows: PointerPolicyWindowService(window: window),
            snapshots: InMemorySnapshotManager())
        let snapshot = try await MCPToolTestHelpers.createSnapshot(in: context)
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("expect-unchanged-\(UUID()).png")
        try snapshotImage.write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        await snapshot.setScreenshot(
            path: path.path,
            metadata: CaptureMetadata(
                size: CGSize(width: 2000, height: 1000),
                mode: .window,
                applicationInfo: ServiceApplicationInfo(
                    processIdentifier: 111, processStartIdentity: 7, bundleIdentifier: "com.example.vdi", name: "VDI"),
                windowInfo: window))
        try await MCPToolTestHelpers.publishSnapshotMetadata(snapshot, in: context)

        let response = try await ClickTool(context: context).execute(arguments: ToolArguments(raw: [
            "coords": "600,300",
            "foreground": true,
            "snapshot": snapshot.id,
            "expect_unchanged": true,
        ]))

        #expect(response.isError == moved)
        #expect(automation.clickCalls.count == (moved ? 0 : 1))
        #expect(capture.capturedAreas == [CGRect(x: 570, y: 280, width: 60, height: 40)])
    }
}
