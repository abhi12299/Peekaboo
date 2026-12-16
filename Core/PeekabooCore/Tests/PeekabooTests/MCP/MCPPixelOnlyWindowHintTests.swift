import CoreGraphics
import PeekabooAutomationKit
import Testing
@testable import PeekabooAgentRuntime

/// Over RDP, `see` found only the window buttons and a scroll area, and the agent converted coordinates by hand.
/// `see` now says when a window is pixel-only and points at image_pixels coordinates.
struct MCPPixelOnlyWindowHintTests {
    static let window = CGRect(x: 100, y: 50, width: 1000, height: 600)

    static func element(_ role: String, _ frame: CGRect, actionable: Bool = true) -> UIElement {
        UIElement(id: role, elementId: role, role: role, frame: frame, isActionable: actionable)
    }

    static let remoteDesktopElements = [
        element("AXButton", CGRect(x: 108, y: 56, width: 14, height: 14)),
        element("AXButton", CGRect(x: 128, y: 56, width: 14, height: 14)),
        element("AXButton", CGRect(x: 148, y: 56, width: 14, height: 14)),
        element("AXScrollArea", CGRect(x: 100, y: 78, width: 1000, height: 572), actionable: false),
    ]

    @Test
    func `a window with only title bar buttons and a scroll area is pixel only`() {
        #expect(PixelOnlyWindowHint.applies(elements: Self.remoteDesktopElements, windowBounds: Self.window))
    }

    @Test
    func `a window with a control in its content area is not pixel only`() {
        let elements = Self.remoteDesktopElements + [Self.element("AXTextField", CGRect(
            x: 300, y: 200, width: 200, height: 24))]
        #expect(!PixelOnlyWindowHint.applies(elements: elements, windowBounds: Self.window))
    }

    @Test
    @MainActor
    func `see summary names a pixel only window`() async {
        let snapshot = UISnapshot()
        await snapshot.setScreenshot(
            path: "/tmp/pixel-only.png",
            metadata: CaptureMetadata(
                size: CGSize(width: 2000, height: 1200),
                mode: .window,
                windowInfo: ServiceWindowInfo(windowID: 9, title: "VDI", bounds: Self.window, index: 0)))
        let text = await SeeSummaryBuilder(
            snapshot: snapshot,
            elements: Self.remoteDesktopElements,
            screenshotPath: "/tmp/pixel-only.png",
            truncationInfo: nil,
            traversalBudget: nil,
            selectionSummaries: []).build()

        #expect(text.contains(PixelOnlyWindowHint.text))
    }

    @Test
    func `a screen capture without a window gets no hint`() {
        #expect(!PixelOnlyWindowHint.applies(elements: Self.remoteDesktopElements, windowBounds: nil))
    }
}
