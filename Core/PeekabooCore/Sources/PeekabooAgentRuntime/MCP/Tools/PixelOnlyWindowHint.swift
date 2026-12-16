import CoreGraphics
import PeekabooAutomationKit

/// Detects a window whose content is only pixels (a remote desktop, a VM, a canvas app): no control in the
/// content area, only the title bar buttons and containers such as a scroll area.
enum PixelOnlyWindowHint {
    static let text =
        "Pixel-only window: the content area has no accessibility elements. For click, drag and scroll, pass " +
        "coords with coordinate_space: image_pixels and coordinate_reference set to this snapshot's ID. Use " +
        "verify_state region_text/region_stable to wait."

    private static let containerRoles: Set<String> = [
        "AXScrollArea", "AXGroup", "AXWindow", "AXSplitGroup", "AXLayoutArea", "AXUnknown", "AXImage",
        "AXSplitter", "AXScrollBar", "AXValueIndicator",
    ]

    static func applies(elements: [UIElement], windowBounds: CGRect?) -> Bool {
        guard let windowBounds, windowBounds.width > 0, windowBounds.height > 0 else { return false }
        let content = CGRect(
            x: windowBounds.minX,
            y: windowBounds.minY + DragWindowChrome.titleBar,
            width: windowBounds.width,
            height: windowBounds.height - DragWindowChrome.titleBar)
        return !elements.contains { element in
            !element.isOCRSemanticEvidence &&
                !Self.containerRoles.contains(element.role) &&
                content.contains(CGPoint(x: element.frame.midX, y: element.frame.midY))
        }
    }
}
