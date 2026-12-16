import CoreGraphics
import Foundation
import PeekabooAutomationKit
import PeekabooFoundation
import TachikomaMCP
import Testing
@testable import PeekabooAgentRuntime

/// Pixel-only windows force hand-made coordinates. drag maps image pixels through a snapshot the way click does,
/// and refuses a start point on the window edge or title bar, which would move or resize the window.
@MainActor
@Suite(.serialized)
struct MCPDragPixelCoordinateTests {
    static let bounds = CGRect(x: 100, y: 50, width: 1000, height: 500)

    @Test
    func `drag maps image pixels to the same global points as click`() async throws {
        let automation = MockAutomationService(accessibilityGranted: true)
        let (context, snapshotID) = try await Self.contextWithSnapshot(automation: automation)

        let response = try await DragTool(context: context).execute(arguments: ToolArguments(raw: [
            "from_coords": "1000,500",
            "to_coords": "1200,500",
            "coordinate_space": "image_pixels",
            "coordinate_reference": snapshotID,
            "foreground": true,
        ]))

        #expect(!response.isError)
        let request = try #require(automation.dragRequests.first)
        #expect(request.from == CGPoint(x: 600, y: 300))
        #expect(request.to == CGPoint(x: 700, y: 300))
    }

    /// Image pixels (2x): (4,500) is 2 pt inside the left edge; (1000,20) is on the title bar.
    @Test(arguments: [("4,500", "200,500"), ("1000,20", "1000,400")])
    func `drag refuses a start on the window edge or title bar`(from: String, to: String) async throws {
        let automation = MockAutomationService(accessibilityGranted: true)
        let (context, snapshotID) = try await Self.contextWithSnapshot(automation: automation)
        let arguments: [String: Any] = [
            "from_coords": from,
            "to_coords": to,
            "coordinate_space": "image_pixels",
            "coordinate_reference": snapshotID,
            "foreground": true,
        ]

        let refused = try await DragTool(context: context).execute(arguments: ToolArguments(raw: arguments))
        #expect(refused.isError)
        #expect(automation.dragRequests.isEmpty)

        let allowed = try await DragTool(context: context).execute(arguments: ToolArguments(
            raw: arguments.merging(["allow_window_resize": true]) { $1 }))
        #expect(!allowed.isError)
        #expect(automation.dragRequests.count == 1)
    }

    @Test
    func `a full screen window has no frame or title bar to grab`() {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        #expect(!DragWindowChrome.contains(CGPoint(x: 2, y: 10), windowBounds: screen, screens: [screen]))
        #expect(DragWindowChrome.contains(CGPoint(x: 2, y: 10), windowBounds: screen, screens: []))
        #expect(!DragWindowChrome.contains(CGPoint(x: 600, y: 400), windowBounds: screen, screens: []))
    }

    /// A 2x capture of a 1000x500 pt window at (100,50), as `see` would store it.
    static func contextWithSnapshot(automation: MockAutomationService) async throws -> (MCPToolContext, String) {
        let window = ServiceWindowInfo(
            windowID: 42, title: "VDI", bounds: Self.bounds, index: 0,
            mutationIdentity: WindowMutationIdentity(
                windowID: 42, ownerProcessIdentifier: 111, ownerProcessStartIdentity: 7, capturedBounds: Self.bounds))
        let context = await MCPToolTestHelpers.makeContext(
            automation: automation,
            windows: PointerPolicyWindowService(window: window),
            snapshots: InMemorySnapshotManager())
        let snapshot = try await MCPToolTestHelpers.createSnapshot(in: context)
        await snapshot.setScreenshot(
            path: "/tmp/drag-pixel-snapshot.png",
            metadata: CaptureMetadata(
                size: CGSize(width: 2000, height: 1000),
                mode: .window,
                applicationInfo: ServiceApplicationInfo(
                    processIdentifier: 111, processStartIdentity: 7, bundleIdentifier: "com.example.vdi", name: "VDI"),
                windowInfo: window))
        try await MCPToolTestHelpers.publishSnapshotMetadata(snapshot, in: context)
        return await (context, snapshot.id)
    }
}
