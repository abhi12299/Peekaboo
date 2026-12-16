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
        // "Now" is a fresh 1x capture of the same window (the snapshot's pipeline), not of the screen area, so a
        // window on top cannot change the answer.
        let sameWindow = RegionTestImages.png(
            width: 1000, height: 500, block: CGRect(x: 480, y: 240, width: 40, height: 20))
        let capture = SequencedAreaCaptureService([moved ? RegionTestImages.png(width: 1000, height: 500) : sameWindow])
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

        let response = try await DragWindowChrome.$liveWindowsOverride.withValue(Self.targetWindowOnTop) {
            try await ClickTool(context: context).execute(arguments: ToolArguments(raw: [
                "coords": "600,300",
                "foreground": true,
                "snapshot": snapshot.id,
                "expect_unchanged": true,
            ]))
        }

        #expect(response.isError == moved)
        #expect(automation.clickCalls.count == (moved ? 0 : 1))
        #expect(capture.capturedWindowIDs == [42])
        #expect(capture.capturedAreas.isEmpty)
    }

    /// A later see with the same output path overwrites the file. The snapshot must not compare new pixels
    /// with themselves.
    @Test
    func `expect unchanged refuses when the snapshot image file was overwritten`() async throws {
        let automation = MockAutomationService(accessibilityGranted: true)
        let window = RegionTestImages.png(width: 1000, height: 500)
        let capture = SequencedAreaCaptureService([window])
        let bounds = CGRect(x: 100, y: 50, width: 1000, height: 500)
        let info = ServiceWindowInfo(
            windowID: 42, title: "VDI", bounds: bounds, index: 0,
            mutationIdentity: WindowMutationIdentity(
                windowID: 42, ownerProcessIdentifier: 111, ownerProcessStartIdentity: 7, capturedBounds: bounds))
        let context = await MCPToolTestHelpers.makeContext(
            automation: automation,
            screenCapture: capture,
            windows: PointerPolicyWindowService(window: info),
            snapshots: InMemorySnapshotManager())
        let snapshot = try await MCPToolTestHelpers.createSnapshot(in: context)
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("expect-unchanged-\(UUID()).png")
        try RegionTestImages.png(width: 1000, height: 500, block: CGRect(x: 480, y: 240, width: 40, height: 20))
            .write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        await snapshot.setScreenshot(
            path: path.path,
            metadata: CaptureMetadata(
                size: CGSize(width: 1000, height: 500),
                mode: .window,
                applicationInfo: ServiceApplicationInfo(
                    processIdentifier: 111, processStartIdentity: 7, bundleIdentifier: "com.example.vdi", name: "VDI"),
                windowInfo: info))
        try await MCPToolTestHelpers.publishSnapshotMetadata(snapshot, in: context)
        // A second see writes the current screen (which matches "now") to the same path.
        try window.write(to: path)

        let response = try await ClickTool(context: context).execute(arguments: ToolArguments(raw: [
            "coords": "600,300",
            "foreground": true,
            "snapshot": snapshot.id,
            "expect_unchanged": true,
        ]))

        #expect(response.isError)
        #expect(automation.clickCalls.isEmpty)
    }

    /// Near a display edge the read area is clipped to the display, or the capture would fail.
    @Test
    func `expect text reads only the part of the area on the display`() async throws {
        let automation = MockAutomationService(accessibilityGranted: true)
        let capture = SequencedAreaCaptureService([RegionTestImages.png()])
        let context = await MCPToolTestHelpers.makeContext(automation: automation, screenCapture: capture)

        let response = try await MCPScreenRegionProbe.$displayFramesOverride.withValue([
            CGRect(x: 0, y: 0, width: 1000, height: 1000),
        ]) {
            try await MCPScreenRegionProbe.$ocrRecognizer.withValue(QueuedOCR(["Start"])) {
                try await ClickTool(context: context).execute(arguments: ToolArguments(raw: [
                    "coords": "990,985",
                    "foreground": true,
                    "expect_text": "Start",
                ]))
            }
        }

        #expect(!response.isError)
        #expect(capture.capturedAreas == [CGRect(x: 910, y: 955, width: 90, height: 45)])
    }

    /// A read that fails before the click is a refusal: nothing was clicked.
    @Test
    func `a failed expect text read refuses without clicking`() async throws {
        let automation = MockAutomationService(accessibilityGranted: true)
        let capture = SequencedAreaCaptureService([RegionTestImages.png()])
        capture.failingCaptures = [0]
        let context = await MCPToolTestHelpers.makeContext(automation: automation, screenCapture: capture)

        let response = try await ClickTool(context: context).execute(arguments: ToolArguments(raw: [
            "coords": "500,300",
            "foreground": true,
            "expect_text": "Accept",
        ]))

        #expect(response.isError)
        #expect(automation.clickCalls.isEmpty)
        #expect(response.meta?.objectValue?["effect"] == .string("refused"))
    }

    /// The crop is optional evidence: a failed crop keeps the click's response.
    @Test
    func `a failed crop keeps the click response`() async throws {
        let automation = MockAutomationService(accessibilityGranted: true)
        let capture = SequencedAreaCaptureService([RegionTestImages.png()])
        capture.failingCaptures = [0]
        let context = await MCPToolTestHelpers.makeContext(automation: automation, screenCapture: capture)

        let response = try await ClickTool(context: context).execute(arguments: ToolArguments(raw: [
            "coords": "500,300",
            "foreground": true,
            "return_crop": true,
        ]))

        #expect(!response.isError)
        #expect(automation.clickCalls.count == 1)
        #expect(response.meta?.objectValue?["crop_error"] != nil)
    }

    nonisolated static let targetWindowOnTop = [
        DragWindowChrome.LiveWindow(windowID: 42, frame: CGRect(x: 100, y: 50, width: 1000, height: 500)),
    ]

    /// A transparent overlay panel (a dictation app's idle panel) draws nothing at the point, so the click
    /// passes through it to the target: no refusal.
    @Test
    func `expect unchanged ignores a transparent overlay panel at the point`() async throws {
        let fixture = try await self.unchangedFixture(
            snapshotImage: RegionTestImages.png(width: 1000, height: 500),
            imageSize: CGSize(width: 1000, height: 500),
            viewport: nil,
            now: RegionTestImages.png(width: 1000, height: 500))
        defer { try? FileManager.default.removeItem(at: fixture.path) }
        fixture.capture.enqueue(RegionTestImages.transparentPNG(width: 450, height: 450))
        let windows = [
            DragWindowChrome.LiveWindow(windowID: 98, frame: CGRect(x: 400, y: 100, width: 450, height: 450), layer: 3),
            Self.targetWindowOnTop[0],
        ]

        let response = try await DragWindowChrome.$liveWindowsOverride.withValue(windows) {
            try await ClickTool(context: fixture.context).execute(arguments: ToolArguments(raw: [
                "coords": "600,300",
                "foreground": true,
                "snapshot": fixture.snapshotID,
                "expect_unchanged": true,
            ]))
        }

        #expect(!response.isError)
        #expect(fixture.automation.clickCalls.count == 1)
    }

    /// A window that moves over the target while "now" is captured still takes a foreground click: the cover
    /// check runs after the capture.
    @Test
    func `expect unchanged refuses when a window covers the target during the capture`() async throws {
        let fixture = try await self.unchangedFixture(
            snapshotImage: RegionTestImages.png(width: 1000, height: 500),
            imageSize: CGSize(width: 1000, height: 500),
            viewport: nil,
            now: RegionTestImages.png(width: 1000, height: 500))
        defer { try? FileManager.default.removeItem(at: fixture.path) }
        let box = DragWindowChrome.LiveWindowBox(Self.targetWindowOnTop)
        fixture.capture.onWindowCapture = {
            box.set([DragWindowChrome.LiveWindow(windowID: 99, frame: CGRect(x: 500, y: 200, width: 300, height: 300))]
                + Self.targetWindowOnTop)
        }

        let response = try await DragWindowChrome.$liveWindowsBox.withValue(box) {
            try await ClickTool(context: fixture.context).execute(arguments: ToolArguments(raw: [
                "coords": "600,300",
                "foreground": true,
                "snapshot": fixture.snapshotID,
                "expect_unchanged": true,
            ]))
        }

        #expect(response.isError)
        #expect(fixture.automation.clickCalls.isEmpty)
    }

    /// A window that moves over the target while a transparent panel is captured (the alpha check) also counts:
    /// the window list is read again after that capture. So does the target closing or moving off the point.
    @Test(arguments: [false, true])
    func `expect unchanged refuses when a window covers the target during the panel capture`(
        targetCloses: Bool) async throws
    {
        let fixture = try await self.unchangedFixture(
            snapshotImage: RegionTestImages.png(width: 1000, height: 500),
            imageSize: CGSize(width: 1000, height: 500),
            viewport: nil,
            now: RegionTestImages.png(width: 1000, height: 500))
        defer { try? FileManager.default.removeItem(at: fixture.path) }
        fixture.capture.enqueue(RegionTestImages.transparentPNG(width: 450, height: 450))
        let panel = DragWindowChrome.LiveWindow(
            windowID: 98, frame: CGRect(x: 400, y: 100, width: 450, height: 450), layer: 3)
        let box = DragWindowChrome.LiveWindowBox([panel] + Self.targetWindowOnTop)
        let captures = LookupCounter()
        fixture.capture.onWindowCapture = {
            // The first capture is "now" of the target; the second is the panel.
            if captures.next() == 1 {
                box.set(targetCloses ? [panel] : [panel, DragWindowChrome.LiveWindow(
                    windowID: 99, frame: CGRect(x: 500, y: 200, width: 300, height: 300))] + Self.targetWindowOnTop)
            }
        }

        let response = try await DragWindowChrome.$liveWindowsBox.withValue(box) {
            try await ClickTool(context: fixture.context).execute(arguments: ToolArguments(raw: [
                "coords": "600,300",
                "foreground": true,
                "snapshot": fixture.snapshotID,
                "expect_unchanged": true,
            ]))
        }

        #expect(response.isError)
        #expect(fixture.automation.clickCalls.isEmpty)
    }

    /// A snapshot as `see` stores it: `imageSize` pixels of `logical` (the window, or an ROI of it).
    func unchangedFixture(
        snapshotImage: Data,
        imageSize: CGSize,
        viewport: CaptureViewport?,
        now: Data) async throws -> UnchangedFixture
    {
        let automation = MockAutomationService(accessibilityGranted: true)
        let capture = SequencedAreaCaptureService([now])
        let bounds = CGRect(x: 100, y: 50, width: 1000, height: 500)
        let info = ServiceWindowInfo(
            windowID: 42, title: "VDI", bounds: bounds, index: 0,
            mutationIdentity: WindowMutationIdentity(
                windowID: 42, ownerProcessIdentifier: 111, ownerProcessStartIdentity: 7, capturedBounds: bounds))
        let context = await MCPToolTestHelpers.makeContext(
            automation: automation,
            screenCapture: capture,
            windows: PointerPolicyWindowService(window: info),
            snapshots: InMemorySnapshotManager())
        let snapshot = try await MCPToolTestHelpers.createSnapshot(in: context)
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("expect-unchanged-\(UUID()).png")
        try snapshotImage.write(to: path)
        await snapshot.setScreenshot(
            path: path.path,
            metadata: CaptureMetadata(
                size: imageSize,
                mode: .window,
                applicationInfo: ServiceApplicationInfo(
                    processIdentifier: 111, processStartIdentity: 7, bundleIdentifier: "com.example.vdi", name: "VDI"),
                windowInfo: info,
                viewport: viewport))
        try await MCPToolTestHelpers.publishSnapshotMetadata(snapshot, in: context)
        return await UnchangedFixture(
            context: context, automation: automation, capture: capture, snapshotID: snapshot.id, path: path)
    }

    /// see with roi stores only the ROI; "now" is the whole window, so it must be cut with the window frame.
    @Test
    func `expect unchanged maps an roi snapshot against the whole window`() async throws {
        let viewport = CaptureViewport(
            sourceLogicalBounds: CGRect(x: 100, y: 50, width: 1000, height: 500),
            requestedWindowRelativeBounds: CGRect(x: 200, y: 100, width: 400, height: 200),
            deliveredWindowRelativeBounds: CGRect(x: 200, y: 100, width: 400, height: 200),
            logicalBounds: CGRect(x: 300, y: 150, width: 400, height: 200),
            sourceImageSize: CGSize(width: 2000, height: 1000))
        // Snapshot: 2x ROI image, target block at ROI points (280,140,40,20). Now: 1x window, same block at
        // window points (480,240,40,20).
        let fixture = try await self.unchangedFixture(
            snapshotImage: RegionTestImages.png(
                width: 800, height: 400, block: CGRect(x: 560, y: 280, width: 80, height: 40)),
            imageSize: CGSize(width: 800, height: 400),
            viewport: viewport,
            now: RegionTestImages.png(width: 1000, height: 500, block: CGRect(x: 480, y: 240, width: 40, height: 20)))
        defer { try? FileManager.default.removeItem(at: fixture.path) }

        let response = try await DragWindowChrome.$liveWindowsOverride.withValue(Self.targetWindowOnTop) {
            try await ClickTool(context: fixture.context).execute(arguments: ToolArguments(raw: [
                "coords": "600,300",
                "foreground": true,
                "snapshot": fixture.snapshotID,
                "expect_unchanged": true,
            ]))
        }

        #expect(!response.isError)
        #expect(fixture.automation.clickCalls.count == 1)
    }

    /// "Now" is captured at the snapshot's scale, so both sides go through the same rasterization.
    @Test
    func `expect unchanged captures now at the snapshot scale`() async throws {
        let fixture = try await self.unchangedFixture(
            snapshotImage: RegionTestImages.png(width: 1000, height: 500),
            imageSize: CGSize(width: 1000, height: 500),
            viewport: nil,
            now: RegionTestImages.png(width: 1000, height: 500))
        defer { try? FileManager.default.removeItem(at: fixture.path) }

        _ = try await DragWindowChrome.$liveWindowsOverride.withValue(Self.targetWindowOnTop) {
            try await ClickTool(context: fixture.context).execute(arguments: ToolArguments(raw: [
                "coords": "600,300",
                "foreground": true,
                "snapshot": fixture.snapshotID,
                "expect_unchanged": true,
            ]))
        }

        #expect(fixture.capture.capturedWindowScales == [.logical1x])
    }

    /// A foreground click goes to whatever is on top at the point. If another window covers the target, the
    /// window capture still looks unchanged, so the click is refused. A floating panel counts; a window list
    /// without the target at the point is refused too.
    @Test(arguments: CoverCase.allCases)
    func `expect unchanged refuses a foreground click on a covered target`(_ covering: CoverCase) async throws {
        let fixture = try await self.unchangedFixture(
            snapshotImage: RegionTestImages.png(width: 1000, height: 500),
            imageSize: CGSize(width: 1000, height: 500),
            viewport: nil,
            now: RegionTestImages.png(width: 1000, height: 500))
        defer { try? FileManager.default.removeItem(at: fixture.path) }
        let windows = covering.windows

        let response = try await DragWindowChrome.$liveWindowsOverride.withValue(windows) {
            try await ClickTool(context: fixture.context).execute(arguments: ToolArguments(raw: [
                "coords": "600,300",
                "foreground": true,
                "snapshot": fixture.snapshotID,
                "expect_unchanged": true,
            ]))
        }

        #expect(response.isError)
        #expect(fixture.automation.clickCalls.isEmpty)
    }
}

struct UnchangedFixture {
    let context: MCPToolContext
    let automation: MockAutomationService
    let capture: SequencedAreaCaptureService
    let snapshotID: String
    let path: URL
}

enum CoverCase: CaseIterable, Sendable {
    case normalWindow
    case floatingPanel
    case noWindowAtPoint

    var windows: [DragWindowChrome.LiveWindow] {
        let target = DragWindowChrome.LiveWindow(windowID: 42, frame: CGRect(x: 100, y: 50, width: 1000, height: 500))
        switch self {
        case .normalWindow:
            return [
                DragWindowChrome.LiveWindow(windowID: 99, frame: CGRect(x: 500, y: 200, width: 300, height: 300)),
                target,
            ]
        case .floatingPanel:
            return [DragWindowChrome.LiveWindow(
                windowID: 98, frame: CGRect(x: 500, y: 200, width: 300, height: 300), layer: 3), target]
        case .noWindowAtPoint:
            return [DragWindowChrome.LiveWindow(windowID: 42, frame: CGRect(x: 2000, y: 50, width: 100, height: 100))]
        }
    }
}
