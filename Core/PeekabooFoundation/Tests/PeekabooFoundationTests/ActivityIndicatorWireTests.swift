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

    /// Every process that owns an overlay window, on screen or not, is a live renderer: its pill can appear at
    /// any moment, so captures treat the whole process as an overlay.
    @Test
    func `overlay owners are found from windows on or off screen`() {
        let windows: [[String: Any]] = [
            [kCGWindowName as String: "Inbox", kCGWindowOwnerPID as String: NSNumber(value: 10)],
            [
                kCGWindowName as String: PhantomCursorEndpoint.windowTitle,
                kCGWindowOwnerPID as String: NSNumber(value: 501),
                kCGWindowIsOnscreen as String: false,
            ],
            [
                kCGWindowName as String: PhantomCursorEndpoint.windowTitle,
                kCGWindowOwnerPID as String: NSNumber(value: 502),
            ],
        ]
        #expect(PhantomCursorEndpoint.overlayOwnerPIDs(in: windows) == [501, 502])
    }

    /// The system screencapture tool cannot exclude windows: it may run only while no renderer exists, never by
    /// hiding the pill (that would hide it mid-action, for this process or another).
    @Test
    func `the classic engine runs only while no overlay renderer exists`() {
        #expect(PhantomCursorEndpoint.classicCaptureAllowed(overlayOwners: []))
        #expect(!PhantomCursorEndpoint.classicCaptureAllowed(overlayOwners: [501]))
    }

    /// ScreenCaptureKit excludes every renderer process, which covers its windows that appear later. A renderer
    /// it cannot list, or a failed listing, refuses the capture rather than risk the pill in it.
    @Test(arguments: OverlayExclusionCase.allCases)
    func `screen capture excludes every renderer or refuses`(_ item: OverlayExclusionCase) {
        #expect(PhantomCursorEndpoint.applicationsToExclude(
            overlayOwners: item.owners,
            listedApplications: item.listed) == item.expected)
    }
}

/// An overlay window is known by its title, or, where the title is hidden (a process without Screen Recording
/// reads no titles), by its owner: the `peekaboo` renderer process above the normal window layer.
struct OverlayWindowRecognitionTests {
    @Test(arguments: [
        (PhantomCursorEndpoint.windowTitle, "anything", 0, true),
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
    case listingFailed
    case rendererNotListed

    var owners: Set<pid_t> {
        self == .noRenderer ? [] : [501, 502]
    }

    var listed: Set<pid_t>? {
        switch self {
        case .noRenderer: nil
        case .allListed: [10, 501, 502]
        case .listingFailed: nil
        case .rendererNotListed: [10, 501]
        }
    }

    var expected: Set<pid_t>? {
        switch self {
        case .noRenderer: []
        case .allListed: [501, 502]
        case .listingFailed, .rendererNotListed: nil
        }
    }
}
