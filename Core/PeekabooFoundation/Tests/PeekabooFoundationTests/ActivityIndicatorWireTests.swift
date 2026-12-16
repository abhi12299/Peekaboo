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
                kCGWindowOwnerName as String: "peekaboo",
                kCGWindowNumber as String: NSNumber(value: 77),
            ],
            [kCGWindowNumber as String: NSNumber(value: 11)],
        ]
        #expect(PhantomCursorEndpoint.overlayWindowIDs(in: windows) == [77])
    }

    /// Every process that owns an overlay window, on screen or not, is a live renderer: its pill can appear at
    /// any moment, so captures treat the whole process as an overlay.
    @Test
    func `overlay owners are found from windows on or off screen`() {
        let windows: [[String: Any]] = [
            [kCGWindowName as String: "Inbox", kCGWindowOwnerPID as String: NSNumber(value: 10)],
            [
                kCGWindowName as String: PhantomCursorEndpoint.windowTitle,
                kCGWindowOwnerName as String: "peekaboo",
                kCGWindowOwnerPID as String: NSNumber(value: 501),
                kCGWindowIsOnscreen as String: false,
            ],
            [
                kCGWindowName as String: PhantomCursorEndpoint.windowTitle,
                kCGWindowOwnerName as String: "peekaboo",
                kCGWindowOwnerPID as String: NSNumber(value: 502),
            ],
        ]
        #expect(PhantomCursorEndpoint.overlayOwnerPIDs(in: windows) == [501, 502])
    }

    /// The system screencapture tool cannot exclude windows. Under the capture lock no pill can appear, so it
    /// may run while no overlay is on screen; an overlay on screen, or an unreadable window list, refuses it.
    @Test
    func `the classic engine runs only while no overlay is on screen`() {
        #expect(PhantomCursorEndpoint.classicCaptureAllowed(onScreenOverlays: []))
        #expect(!PhantomCursorEndpoint.classicCaptureAllowed(onScreenOverlays: [77]))
        #expect(!PhantomCursorEndpoint.classicCaptureAllowed(onScreenOverlays: nil))
    }

    /// ScreenCaptureKit excludes every renderer it lists, which covers its windows that appear later. Only a
    /// renderer with an overlay on screen that cannot be excluded refuses the capture; an unknown renderer set
    /// refuses too.
    @Test(arguments: OverlayExclusionCase.allCases)
    func `screen capture excludes every renderer or refuses`(_ item: OverlayExclusionCase) {
        #expect(PhantomCursorEndpoint.applicationsToExclude(
            renderers: item.renderers,
            onScreenOwners: item.onScreen,
            listedApplications: item.listed) == item.expected)
    }
}

/// Without a registry entry, an overlay window is the `peekaboo` binary's window with the overlay title, or with no
/// readable title (no Screen Recording) above the normal window layer.
struct OverlayWindowRecognitionTests {
    @Test(arguments: [
        (PhantomCursorEndpoint.windowTitle, "peekaboo", 0, true),
        (PhantomCursorEndpoint.windowTitle, "Pages", 0, false),
        ("", "peekaboo", 102, true),
        ("", "peekaboo", 0, false),
        ("", "Peekaboo", 102, false),
        ("Inbox", "Mail", 0, false),
    ])
    func `overlay windows are recognized by title or by their renderer owner`(
        title: String,
        owner: String,
        layer: Int,
        isOverlay: Bool)
    {
        var info: [String: Any] = [
            kCGWindowOwnerName as String: owner,
            kCGWindowLayer as String: NSNumber(value: layer),
            kCGWindowOwnerPID as String: NSNumber(value: 501),
        ]
        if !title.isEmpty { info[kCGWindowName as String] = title }
        #expect(PhantomCursorEndpoint.isOverlayWindow(info) == isOverlay)
        #expect(PhantomCursorEndpoint.overlayOwnerPIDs(in: [info]) == (isOverlay ? [501] : []))
    }
}

/// A renderer that cannot start must not cost every tool call a full wait: after a failed start the client
/// stops spawning and waiting for a cool-down, then tries again.
struct PhantomCursorSpawnBackoffTests {
    @Test
    func `a failed start pauses spawning for the cool-down`() {
        var backoff = PhantomCursorSpawnBackoff()
        let start = Date(timeIntervalSince1970: 1000)

        #expect(backoff.maySpawn(now: start))
        backoff.recordFailure(now: start)
        #expect(!backoff.maySpawn(now: start.addingTimeInterval(1)))
        #expect(!backoff.maySpawn(now: start.addingTimeInterval(PhantomCursorSpawnBackoff.coolDown - 1)))
        #expect(backoff.maySpawn(now: start.addingTimeInterval(PhantomCursorSpawnBackoff.coolDown + 1)))
    }

    @Test
    func `a working renderer clears the cool-down`() {
        var backoff = PhantomCursorSpawnBackoff()
        let start = Date(timeIntervalSince1970: 1000)

        backoff.recordFailure(now: start)
        backoff.recordSuccess()

        #expect(backoff.maySpawn(now: start.addingTimeInterval(1)))
    }
}

enum OverlayExclusionCase: CaseIterable, Sendable {
    case noRenderer
    case allListed
    case unknownRenderers
    case hiddenRendererNotListed
    case visibleRendererNotListed
    case listingFailedNothingVisible
    case listingFailedPillVisible

    var renderers: Set<pid_t>? {
        switch self {
        case .noRenderer: []
        case .unknownRenderers: nil
        default: [501, 502]
        }
    }

    var onScreen: Set<pid_t> {
        switch self {
        case .visibleRendererNotListed, .listingFailedPillVisible: [502]
        case .allListed: [501]
        default: []
        }
    }

    var listed: Set<pid_t>? {
        switch self {
        case .listingFailedNothingVisible, .listingFailedPillVisible: nil
        case .hiddenRendererNotListed, .visibleRendererNotListed: [10, 501]
        default: [10, 501, 502]
        }
    }

    var expected: Set<pid_t>? {
        switch self {
        case .noRenderer, .listingFailedNothingVisible: []
        case .allListed: [501, 502]
        case .hiddenRendererNotListed: [501]
        case .unknownRenderers, .visibleRendererNotListed, .listingFailedPillVisible: nil
        }
    }
}
