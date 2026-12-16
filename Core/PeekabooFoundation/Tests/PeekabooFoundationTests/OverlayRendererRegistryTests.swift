import CoreGraphics
import Darwin
import Foundation
import Testing
@testable import PeekabooFoundation

/// Renderers are known by the lock file each host holds with its PID inside, not by a window title anyone can
/// set or an executable name a custom host path can change.
@Suite(.serialized)
struct OverlayRendererRegistryTests {
    @Test
    func `a held lock file names a live renderer and a stale one does not`() throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }

        try PhantomCursorEndpoint.$directoryOverride.withValue(directory) {
            let held = try #require(PhantomCursorEndpoint.registerRenderer(owner: 7001, pid: 4501))
            defer { close(held) }
            FileManager.default.createFile(
                atPath: PhantomCursorEndpoint.hostLockPath(owner: 7002),
                contents: Data("4502\n".utf8))

            #expect(PhantomCursorEndpoint.rendererPIDs() == [4501])
        }
    }

    /// A window counts as an overlay when a renderer owns it. A window titled like an overlay in another app does
    /// not hide that app; without a registry, only the peekaboo binary's untitled high-layer windows count.
    @Test(arguments: [
        (4501, "Notes", "Peekaboo Phantom Cursor", 0, true),
        (900, "Pages", "Peekaboo Phantom Cursor", 0, false),
        (900, "peekaboo", "Peekaboo Phantom Cursor", 102, true),
        (900, "peekaboo", "", 102, true),
        (900, "peekaboo", "", 0, false),
    ])
    func `overlay windows belong to a renderer`(
        owner: Int,
        ownerName: String,
        title: String,
        layer: Int,
        isOverlay: Bool)
    {
        var window: [String: Any] = [
            kCGWindowOwnerPID as String: NSNumber(value: owner),
            kCGWindowOwnerName as String: ownerName,
            kCGWindowLayer as String: NSNumber(value: layer),
        ]
        if !title.isEmpty { window[kCGWindowName as String] = title }

        #expect(PhantomCursorEndpoint.isOverlayWindow(window, renderers: [4501]) == isOverlay)
    }

    /// Captures hold the lock shared; a pill takes it exclusively before it first appears, so no pill can appear
    /// while a capture runs. Captures do not block each other.
    @Test
    func `a pill cannot appear while a capture holds the lock`() throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }

        try PhantomCursorEndpoint.$directoryOverride.withValue(directory) {
            let first = try #require(OverlayCaptureLock.beginCapture(timeout: 0.1))
            let second = try #require(OverlayCaptureLock.beginCapture(timeout: 0.1))
            #expect(OverlayCaptureLock.tryBeginShowing() == nil)
            OverlayCaptureLock.end(first)
            #expect(OverlayCaptureLock.tryBeginShowing() == nil)
            OverlayCaptureLock.end(second)

            let showing = try #require(OverlayCaptureLock.tryBeginShowing())
            #expect(OverlayCaptureLock.beginCapture(timeout: 0.05) == nil)
            OverlayCaptureLock.end(showing)
            #expect(OverlayCaptureLock.beginCapture(timeout: 0.05) != nil)
        }
    }

    static func temporaryDirectory() throws -> String {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("pkb-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        return path.path + "/"
    }
}

/// A renderer that accepts connections but never answers costs one wait: the next begin returns at once.
@Suite(.serialized)
struct PhantomCursorSilentRendererTests {
    @Test
    func `a silent renderer is not waited for again`() throws {
        let directory = try OverlayRendererRegistryTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try PhantomCursorEndpoint.$directoryOverride.withValue(directory) {
            PhantomCursorClient.resetSpawnStateForTesting()
            defer { PhantomCursorClient.resetSpawnStateForTesting() }
            let path = PhantomCursorEndpoint.socketPath(owner: getpid())
            let server = try #require(Self.silentServer(path: path))
            defer { close(server) }
            let begin = PhantomCursorRequest(kind: .activityBegin, activityID: "a")

            let first = Date()
            #expect(!PhantomCursorClient.sendBlocking(begin, timeout: 0.3, spawnIfNeeded: true))
            #expect(Date().timeIntervalSince(first) >= 0.25)

            let second = Date()
            #expect(!PhantomCursorClient.sendBlocking(begin, timeout: 0.3, spawnIfNeeded: true))
            #expect(Date().timeIntervalSince(second) < 0.1)
        }
    }

    /// Listens and accepts through the backlog, never reads or replies.
    static func silentServer(path: String) -> Int32? {
        guard var address = PhantomCursorSocket.address(for: path), let fd = PhantomCursorSocket.makeSocket()
        else { return nil }
        unlink(path)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(fd, 8) == 0 else {
            close(fd)
            return nil
        }
        return fd
    }
}
