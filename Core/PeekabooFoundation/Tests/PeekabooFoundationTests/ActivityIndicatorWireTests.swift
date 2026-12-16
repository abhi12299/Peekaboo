import CoreGraphics
import Foundation
import Testing
@testable import PeekabooFoundation

/// The activity pill shows while Peekaboo drives or reads the desktop. It is on by default and has an off switch.
struct ActivityIndicatorWireTests {
    @Test(arguments: [
        ([String: String](), true),
        (["PEEKABOO_ACTIVITY_INDICATOR": "1"], true),
        (["PEEKABOO_ACTIVITY_INDICATOR": "0"], false),
        (["PEEKABOO_ACTIVITY_INDICATOR": "off"], false),
        (["PEEKABOO_ACTIVITY_INDICATOR": "FALSE"], false),
    ])
    func `the pill is on unless turned off`(environment: [String: String], enabled: Bool) {
        #expect(ActivityIndicatorEndpoint.isEnabled(environment) == enabled)
    }

    @Test
    func `begin and end requests carry the target app over the wire`() throws {
        let begin = PhantomCursorRequest(kind: .activityBegin, label: "Windows App")
        let decoded = try JSONDecoder().decode(PhantomCursorRequest.self, from: JSONEncoder().encode(begin))
        #expect(decoded == begin)
        #expect(decoded.kind == .activityBegin)
        #expect(PhantomCursorRequest.Kind(rawValue: "activityEnd") == .activityEnd)
    }

    /// An older renderer cannot decode the new kinds, so the socket path changes with the wire version.
    @Test
    func `the wire version is bumped for the activity kinds`() {
        #expect(PhantomCursorEndpoint.protocolVersion == 2)
        #expect(PhantomCursorEndpoint.socketPath(owner: 42).contains("-v2-42.sock"))
    }

    /// Captures exclude every window that carries the overlay title; the pill uses that title, so a window list
    /// with the pill on screen yields its window ID for exclusion, and no other window.
    @Test
    func `the pill window is found for capture exclusion`() {
        let windows: [[String: Any]] = [
            [kCGWindowName as String: "Inbox", kCGWindowNumber as String: NSNumber(value: 10)],
            [
                kCGWindowName as String: PhantomCursorEndpoint.windowTitle,
                kCGWindowNumber as String: NSNumber(value: 77),
            ],
            [kCGWindowNumber as String: NSNumber(value: 11)],
        ]
        #expect(PhantomCursorEndpoint.overlayWindowIDs(in: windows) == [77])
    }

    /// The system screencapture tool cannot exclude windows, so overlays are hidden first whenever one may show.
    @Test(arguments: [
        ([String: String](), 1, true),
        ([String: String](), 0, false),
        (["PEEKABOO_ACTIVITY_INDICATOR": "0"], 1, false),
        (["PEEKABOO_ACTIVITY_INDICATOR": "0", "PEEKABOO_PHANTOM_CURSOR": "1"], 1, true),
    ])
    func `overlays are hidden before a capture that cannot exclude them`(
        environment: [String: String],
        liveOverlays: Int,
        hides: Bool)
    {
        #expect(PhantomCursorEndpoint.shouldHideOverlaysBeforeSystemCapture(
            environment: environment,
            liveOverlayCount: liveOverlays) == hides)
    }
}
