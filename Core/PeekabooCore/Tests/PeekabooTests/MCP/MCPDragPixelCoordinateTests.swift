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

    /// One authoritative snapshot: points are mapped and dispatched against the same capture.
    @Test
    func `drag refuses differing snapshot and coordinate_reference`() async throws {
        let automation = MockAutomationService(accessibilityGranted: true)
        let (context, snapshotID) = try await Self.contextWithSnapshot(automation: automation)

        let response = try await DragTool(context: context).execute(arguments: ToolArguments(raw: [
            "from_coords": "1000,500",
            "to_coords": "1200,500",
            "coordinate_space": "image_pixels",
            "coordinate_reference": snapshotID,
            "snapshot": "ps1_0123456789abcdef0123456789abcdef",
            "foreground": true,
        ]))

        #expect(response.isError)
        #expect(automation.dragRequests.isEmpty)
    }

    /// macOS starts a resize a few points outside the frame too.
    @Test
    func `the edge band reaches a few points outside the frame`() {
        #expect(DragWindowChrome.contains(CGPoint(x: 97, y: 300), windowBounds: Self.bounds, screens: []))
        #expect(!DragWindowChrome.contains(CGPoint(x: 90, y: 300), windowBounds: Self.bounds, screens: []))
    }

    /// The RDP incident: hand-made global coordinates with no snapshot. The live window under the start point
    /// is guarded; no older snapshot is used.
    @Test
    func `a foreground global drag without a snapshot is guarded by the live window under the start`() async throws {
        let automation = MockAutomationService(accessibilityGranted: true)
        let context = await MCPToolTestHelpers.makeContext(automation: automation)
        let windows = [DragWindowChrome.LiveWindow(windowID: 42, frame: Self.bounds)]

        let response = try await DragWindowChrome.$liveWindowsOverride.withValue(windows) {
            try await DragTool(context: context).execute(arguments: ToolArguments(raw: [
                "from_coords": "101,300",
                "to_coords": "500,300",
                "foreground": true,
            ]))
        }

        #expect(response.isError)
        #expect(automation.dragRequests.isEmpty)
    }

    /// Transparent, tiny and display-filling helper windows are not the window the user would drag.
    @Test
    func `the live window list skips transparent and tiny windows`() {
        let list: [[String: Any]] = [
            [
                kCGWindowLayer as String: 0,
                kCGWindowNumber as String: 1,
                kCGWindowAlpha as String: 0.0,
                kCGWindowBounds as String: ["X": 0, "Y": 0, "Width": 500, "Height": 500],
            ],
            [
                kCGWindowLayer as String: 0,
                kCGWindowNumber as String: 2,
                kCGWindowAlpha as String: 1.0,
                kCGWindowBounds as String: ["X": 0, "Y": 0, "Width": 1, "Height": 1],
            ],
            [
                kCGWindowLayer as String: 0,
                kCGWindowNumber as String: 3,
                kCGWindowAlpha as String: 1.0,
                kCGWindowBounds as String: ["X": 100, "Y": 50, "Width": 1000, "Height": 500],
            ],
        ]

        #expect(DragWindowChrome.liveWindows(from: list).map(\.windowID) == [3])
    }

    /// The pill and cursor panels never count as windows in front of a target, even where the window title is
    /// hidden (a server without Screen Recording): the renderer owner is recognized instead.
    @Test
    func `the visible window list skips Peekaboo overlays without a title`() {
        let list: [[String: Any]] = [
            [
                kCGWindowLayer as String: 102,
                kCGWindowNumber as String: 5,
                kCGWindowOwnerName as String: "peekaboo",
                kCGWindowBounds as String: ["X": 600, "Y": 40, "Width": 200, "Height": 26],
            ],
            [
                kCGWindowLayer as String: 0,
                kCGWindowNumber as String: 3,
                kCGWindowOwnerName as String: "Mail",
                kCGWindowBounds as String: ["X": 100, "Y": 30, "Width": 1000, "Height": 500],
            ],
        ]

        #expect(DragWindowChrome.visibleWindows(from: list).map(\.windowID) == [3])
    }

    @Test
    func `a display-filling window does not hide the window under it from the guard`() async throws {
        let automation = MockAutomationService(accessibilityGranted: true)
        let context = await MCPToolTestHelpers.makeContext(automation: automation)
        let display = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let windows = [
            DragWindowChrome.LiveWindow(windowID: 7, frame: display),
            DragWindowChrome.LiveWindow(windowID: 42, frame: Self.bounds),
        ]

        let response = try await MCPScreenRegionProbe.$displayFramesOverride.withValue([display]) {
            try await DragWindowChrome.$liveWindowsOverride.withValue(windows) {
                try await DragTool(context: context).execute(arguments: ToolArguments(raw: [
                    "from_coords": "101,300",
                    "to_coords": "500,300",
                    "foreground": true,
                ]))
            }
        }

        #expect(response.isError)
        #expect(automation.dragRequests.isEmpty)
    }

    /// The window moved after `see`: the guard uses where it is now.
    @Test
    func `the edge guard uses the live frame of the snapshot window`() async throws {
        let automation = MockAutomationService(accessibilityGranted: true)
        let (context, snapshotID) = try await Self.contextWithSnapshot(automation: automation)
        let moved = Self.bounds.offsetBy(dx: 300, dy: 0)
        let windows = [DragWindowChrome.LiveWindow(windowID: 42, frame: moved)]

        let response = try await DragWindowChrome.$liveWindowsOverride.withValue(windows) {
            try await DragTool(context: context).execute(arguments: ToolArguments(raw: [
                "from_coords": "\(Int(moved.minX) + 2),300",
                "to_coords": "\(Int(moved.midX)),300",
                "coordinate_reference": snapshotID,
                "foreground": true,
            ]))
        }

        #expect(response.isError)
        #expect(automation.dragRequests.isEmpty)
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
