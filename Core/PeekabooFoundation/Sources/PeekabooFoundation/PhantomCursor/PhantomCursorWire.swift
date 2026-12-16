import CoreGraphics
import Darwin
import Foundation

/// Wire format and endpoints for the phantom cursor renderer.
///
/// Each automation process (typically one MCP server per agent) owns at most one renderer: a hidden
/// child process of the same `peekaboo` binary that draws an agent cursor without moving the real
/// pointer. Requests are one JSON line per connection over a per-owner Unix socket; the renderer
/// answers with one JSON line. All coordinates are global display coordinates (top-left origin).
public struct PhantomCursorRequest: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        /// Travel to `point`; the reply is sent once the cursor has arrived.
        case move
        /// Play the click effect at `point` (travelling there first if needed). Replies immediately.
        case click
        /// Hide the cursor, for example while the real pointer is driven in the foreground.
        case hide
        case ping
        /// An action that reads or drives the desktop started; show the activity pill. `activityID` names the
        /// action (a repeated begin refreshes its watchdog), `label` the target app. The reply is sent once the
        /// pill is ordered in, or as soon as it waits for a running capture.
        case activityBegin
        /// Action `activityID` ended; the pill hides shortly after the last one.
        case activityEnd
        /// Hide every overlay at once for a capture that cannot exclude windows, for at most `leaseMilliseconds`.
        /// The reply is sent once they are hidden.
        case suppressOverlays
        /// The capture is done; overlays come back if their actions still run.
        case releaseOverlays
    }

    public enum Click: String, Codable, Sendable {
        case single
        case double
        case right
    }

    public var kind: Kind
    public var x: Double?
    public var y: Double?
    public var target: PhantomCursorRect?
    public var click: Click?
    public var label: String?
    public var activityID: String?
    public var leaseMilliseconds: Int?

    public init(
        kind: Kind,
        point: CGPoint? = nil,
        target: CGRect? = nil,
        click: Click? = nil,
        label: String? = nil,
        activityID: String? = nil,
        leaseMilliseconds: Int? = nil)
    {
        self.kind = kind
        self.x = point.map { Double($0.x) }
        self.y = point.map { Double($0.y) }
        self.target = target.map(PhantomCursorRect.init)
        self.click = click
        self.label = label
        self.activityID = activityID
        self.leaseMilliseconds = leaseMilliseconds
    }

    public var point: CGPoint? {
        guard let x, let y, x.isFinite, y.isFinite else { return nil }
        return CGPoint(x: x, y: y)
    }
}

public struct PhantomCursorRect: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(_ rect: CGRect) {
        self.x = Double(rect.origin.x)
        self.y = Double(rect.origin.y)
        self.width = Double(rect.width)
        self.height = Double(rect.height)
    }

    public var cgRect: CGRect {
        CGRect(x: self.x, y: self.y, width: self.width, height: self.height)
    }
}

public struct PhantomCursorReply: Codable, Sendable, Equatable {
    public var ok: Bool
    public var detail: String?

    public init(ok: Bool, detail: String? = nil) {
        self.ok = ok
        self.detail = detail
    }
}

public enum PhantomCursorEndpoint {
    /// Bumped when the wire format changes so an old renderer is never reused by a newer client.
    public static let protocolVersion = 2
    /// argv[1] that turns the `peekaboo` binary into a renderer host; argv[2] is the owner PID.
    public static let hostArgument = "__phantom-cursor-host"
    /// Title shared by every renderer window, so captures can exclude them.
    public static let windowTitle = "Peekaboo Phantom Cursor"

    public static let enableVariable = "PEEKABOO_PHANTOM_CURSOR"
    public static let labelVariable = "PEEKABOO_PHANTOM_CURSOR_LABEL"
    public static let hostPathVariable = "PEEKABOO_PHANTOM_CURSOR_HOST"

    public static func isEnabled(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        switch environment[self.enableVariable]?.lowercased() {
        case "1", "true", "yes", "on": true
        default: false
        }
    }

    public static func label(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        guard let label = environment[self.labelVariable]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !label.isEmpty
        else { return nil }
        return String(label.prefix(48))
    }

    /// The system `screencapture` tool cannot exclude windows. Under ``OverlayCaptureLock`` no pill can appear
    /// during the capture, so it may run while no overlay is on screen. An overlay on screen, or a window list
    /// that could not be read (nil), refuses it. Overlays are never hidden for a capture.
    public static func classicCaptureAllowed(onScreenOverlays: Set<CGWindowID>?) -> Bool {
        onScreenOverlays?.isEmpty ?? false
    }

    /// The renderer processes a ScreenCaptureKit capture excludes: every renderer it lists (that also covers a
    /// pill the renderer orders in later). nil, so the capture is refused, when the renderers are unknown or one
    /// with an overlay on screen cannot be excluded. A renderer with nothing on screen and not listed cannot
    /// show anything during the capture (``OverlayCaptureLock``), so it does not refuse.
    public static func applicationsToExclude(
        renderers: Set<pid_t>?,
        onScreenOwners: Set<pid_t>,
        listedApplications: Set<pid_t>?) -> Set<pid_t>?
    {
        guard let renderers else { return nil }
        let listed = listedApplications ?? []
        guard onScreenOwners.isSubset(of: listed) else { return nil }
        return renderers.intersection(listed)
    }

    /// Test seam: the endpoint directory.
    @TaskLocal static var directoryOverride: String?

    /// The endpoint directory: sockets, host locks (the renderer registry) and the capture lock.
    static var directory: String {
        self.directoryOverride ?? self.sharedDirectory
    }

    /// One fixed directory per user, `/tmp/peekaboo-<uid>/`, so processes with different TMPDIR values (two MCP
    /// clients) share the registry and the capture lock; short enough for `sun_path`. It must be this user's and
    /// private (0700). Otherwise every process of this user uses `~/Library/Caches/peekaboo-overlays/` instead:
    /// never the per-process TMPDIR, which would split the lock.
    public static var sharedDirectory: String {
        self.sharedDirectory(primary: "/tmp/peekaboo-\(getuid())", home: self.accountHome)
    }

    /// A path where every lock, socket and registry read fails: with no verified directory there is no
    /// coordination, so captures refuse and no renderer registers (no pill).
    static let unavailableDirectory = "/dev/null/peekaboo-overlays-unavailable/"

    /// The account's home from the user database (NSHomeDirectory can be an app container).
    static var accountHome: String? {
        guard let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir else { return nil }
        return String(cString: directory)
    }

    static func sharedDirectory(primary: String, home: String?) -> String {
        if self.privateDirectory(primary) { return primary + "/" }
        guard let home else { return self.unavailableDirectory }
        let fallback = home + "/Library/Caches/peekaboo-overlays"
        _ = try? FileManager.default.createDirectory(
            atPath: home + "/Library/Caches",
            withIntermediateDirectories: true)
        return self.privateDirectory(fallback) ? fallback + "/" : self.unavailableDirectory
    }

    /// Makes `path` (0700) if missing; true when it is a real directory of this user with no group/other access.
    private static func privateDirectory(_ path: String) -> Bool {
        _ = mkdir(path, 0o700)
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == getuid() &&
            info.st_mode & 0o077 == 0
    }

    /// Takes the host lock for `owner` and writes the renderer's PID into it, so other processes can tell a live
    /// renderer from its lock. Returns the descriptor to keep open, or nil when another host holds it.
    public static func registerRenderer(owner: pid_t, pid: pid_t = getpid()) -> Int32? {
        let fd = open(self.hostLockPath(owner: owner), O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        // A registry read holds the lock shared for an instant; only a lock still held after a short wait means
        // another host owns it.
        var attempts = 0
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            attempts += 1
            guard attempts < 20 else {
                close(fd)
                return nil
            }
            usleep(5000)
        }
        let line = Array("\(pid)\n".utf8)
        _ = ftruncate(fd, 0)
        _ = line.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) }
        return fd
    }

    /// PIDs of live renderers: lock files a host holds (a stale file is free). nil when the directory cannot be
    /// read, which callers treat as unknown, never as "none".
    public static func rendererPIDs() -> Set<pid_t>? {
        self.rendererEndpoints().map { Set($0.values) }
    }

    /// Live renderers as owner PID (whose socket they serve) to renderer PID. nil when the directory cannot be read.
    public static func rendererEndpoints() -> [pid_t: pid_t]? {
        let prefix = "peekaboo-cursor-v\(self.protocolVersion)-"
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: self.directory) else { return nil }
        var endpoints: [pid_t: pid_t] = [:]
        for name in names where name.hasPrefix(prefix) && name.hasSuffix(".lock") {
            guard let owner = pid_t(name.dropFirst(prefix.count).dropLast(".lock".count)) else { continue }
            let fd = open(self.directory + name, O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            if flock(fd, LOCK_SH | LOCK_NB) == 0 {
                flock(fd, LOCK_UN)
                continue
            }
            var buffer = [UInt8](repeating: 0, count: 32)
            let count = pread(fd, &buffer, buffer.count, 0)
            guard count > 0,
                  let text = String(bytes: buffer.prefix(count), encoding: .utf8),
                  let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0
            else { continue }
            endpoints[owner] = pid
        }
        return endpoints
    }

    public static func socketPath(owner: pid_t) -> String {
        "\(self.directory)peekaboo-cursor-v\(self.protocolVersion)-\(owner).sock"
    }

    public static func hostLockPath(owner: pid_t) -> String {
        "\(self.directory)peekaboo-cursor-v\(self.protocolVersion)-\(owner).lock"
    }

    /// Test seam: the on-screen overlay windows.
    @TaskLocal public static var onScreenOverlaysOverride: Set<CGWindowID>?
    /// Test seam: the on-screen overlay windows, read each time (they change while a test runs).
    @TaskLocal public static var onScreenOverlaysProvider: (@Sendable () -> Set<CGWindowID>?)?

    /// Test seam: the owners of on-screen overlay windows.
    @TaskLocal public static var onScreenOverlayOwnersOverride: Set<pid_t>?

    /// Owners of on-screen overlay windows. nil when the window list cannot be read.
    public static func onScreenOverlayOwnerPIDs(renderers: Set<pid_t>) -> Set<pid_t>? {
        if let onScreenOverlayOwnersOverride { return onScreenOverlayOwnersOverride }
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        return self.overlayOwnerPIDs(in: windows, renderers: renderers)
    }

    /// On-screen overlay windows of the given renderers (all owners). nil when the window list cannot be read.
    public static func onScreenOverlayWindowIDs(renderers: Set<pid_t>) -> Set<CGWindowID>? {
        if let onScreenOverlaysProvider { return onScreenOverlaysProvider() }
        if let onScreenOverlaysOverride { return onScreenOverlaysOverride }
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        return self.overlayWindowIDs(in: windows, renderers: renderers)
    }

    /// Test seam: the live overlay owners.
    @TaskLocal public static var overlayOwnersOverride: Set<pid_t>?

    /// Renderer processes, from the registry plus, where the registry cannot see one (another temporary
    /// directory), the peekaboo binary's overlay windows. nil when this cannot be known.
    public static func liveOverlayOwnerPIDs() -> Set<pid_t>? {
        if let overlayOwnersOverride { return overlayOwnersOverride }
        guard let registered = self.rendererPIDs(), let windows = CGWindowListCopyWindowInfo(
            [.optionAll],
            kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        return registered.union(self.overlayOwnerPIDs(in: windows, renderers: registered))
    }

    /// Renderer processes from the registry alone (cheap: no window list), for leaving them out of app lookups.
    /// Empty when the registry cannot be read.
    public static func registeredRendererPIDs() -> Set<pid_t> {
        self.overlayOwnersOverride ?? self.rendererPIDs() ?? []
    }

    /// Process name of the renderer host (the `peekaboo` binary).
    public static let hostProcessName = "peekaboo"

    /// True for a Peekaboo overlay window (phantom cursor or activity pill): a renderer owns it. Without a
    /// registered renderer, a window of the peekaboo binary with the overlay title, or with no readable title
    /// (no Screen Recording) above the normal layer. A window title alone never counts: any app can use it.
    public static func isOverlayWindow(_ window: [String: Any], renderers: Set<pid_t> = []) -> Bool {
        if let owner = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, renderers.contains(owner) {
            return true
        }
        guard (window[kCGWindowOwnerName as String] as? String) == self.hostProcessName else { return false }
        if let title = window[kCGWindowName as String] as? String { return title == self.windowTitle }
        return ((window[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0) != 0
    }

    /// Owner PIDs of the Peekaboo overlay windows in a window list.
    public static func overlayOwnerPIDs(in windows: [[String: Any]], renderers: Set<pid_t> = []) -> Set<pid_t> {
        var pids = Set<pid_t>()
        for window in windows where self.isOverlayWindow(window, renderers: renderers) {
            if let owner = window[kCGWindowOwnerPID as String] as? NSNumber {
                pids.insert(owner.int32Value)
            }
        }
        return pids
    }

    /// IDs of the windows titled as Peekaboo overlays (phantom cursor and activity pill) in a window list.
    public static func overlayWindowIDs(in windows: [[String: Any]], renderers: Set<pid_t> = []) -> Set<CGWindowID> {
        var ids = Set<CGWindowID>()
        for window in windows where self.isOverlayWindow(window, renderers: renderers) {
            if let number = window[kCGWindowNumber as String] as? NSNumber {
                ids.insert(number.uint32Value)
            }
        }
        return ids
    }
}

/// The activity pill: a small "Peekaboo is active" label at the top of the screen while an action runs. It is
/// drawn by the same renderer process as the phantom cursor, in a window with the shared overlay title, so every
/// capture path that excludes the cursor excludes the pill too.
public enum ActivityIndicatorEndpoint {
    public static let enableVariable = "PEEKABOO_ACTIVITY_INDICATOR"

    /// On by default; "0", "false", "no" or "off" turn it off.
    public static func isEnabled(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        switch environment[self.enableVariable]?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "0", "false", "no", "off": false
        default: true
        }
    }
}

/// Minimal blocking Unix-socket helpers shared by the client and the renderer host.
public enum PhantomCursorSocket {
    public static func address(for path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return address
    }

    public static func makeSocket() -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        return fd
    }

    /// Connects to `path`; returns nil quickly when nothing is listening.
    public static func connect(path: String) -> Int32? {
        guard var address = self.address(for: path), let fd = self.makeSocket() else { return nil }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    public static func setTimeouts(fd: Int32, seconds: TimeInterval) {
        let clamped = max(seconds, 0.01)
        var value = timeval(
            tv_sec: Int(clamped),
            tv_usec: Int32((clamped - floor(clamped)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
    }

    public static func writeLine(_ data: Data, fd: Int32) -> Bool {
        var payload = data
        payload.append(0x0A)
        return payload.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < raw.count {
                let written = write(fd, base.advanced(by: offset), raw.count - offset)
                if written <= 0 {
                    if written < 0, errno == EINTR { continue }
                    return false
                }
                offset += written
            }
            return true
        }
    }

    /// Reads up to the first newline (bounded at 16 KiB) or until the socket timeout fires.
    public static func readLine(fd: Int32, limit: Int = 16 * 1024) -> Data? {
        var buffer = Data()
        var byte: UInt8 = 0
        while buffer.count < limit {
            let count = read(fd, &byte, 1)
            if count == 1 {
                if byte == 0x0A { return buffer }
                buffer.append(byte)
            } else if count < 0, errno == EINTR {
                continue
            } else {
                return buffer.isEmpty ? nil : buffer
            }
        }
        return buffer
    }
}

/// Keeps a pill from appearing while a capture runs. Captures hold the lock shared from before they read the
/// overlay owners until their image is taken; a renderer takes it exclusively, briefly, before it orders a hidden
/// pill in. A pill already on screen is excluded (ScreenCaptureKit) or refused (classic) by the capture itself.
public enum OverlayCaptureLock {
    static var path: String {
        PhantomCursorEndpoint.directory + "peekaboo-overlay-capture.lock"
    }

    /// Takes the lock shared, waiting at most `timeout` seconds for a pill being ordered in. nil on timeout.
    public static func beginCapture(timeout: TimeInterval) -> Int32? {
        let fd = open(self.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        while flock(fd, LOCK_SH | LOCK_NB) != 0 {
            guard Date() < deadline else {
                close(fd)
                return nil
            }
            usleep(5000)
        }
        return fd
    }

    /// Takes the lock exclusively without waiting; nil while a capture runs.
    public static func tryBeginShowing() -> Int32? {
        let fd = open(self.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    public static func end(_ fd: Int32) {
        flock(fd, LOCK_UN)
        close(fd)
    }
}
