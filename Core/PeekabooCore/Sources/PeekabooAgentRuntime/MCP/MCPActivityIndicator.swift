import AppKit
import Foundation
import PeekabooFoundation
import TachikomaMCP

protocol MCPActivitySink: Sendable {
    func begin(id: String, label: String?) async
    /// Keeps a running action alive or renames it; never starts a renderer.
    func refresh(id: String, label: String?) async
    func end(id: String) async
}

/// Shows the activity pill ("Peekaboo is active · <app>") while a tool reads or drives the desktop.
///
/// Nothing is shown until the `peekaboo mcp` command installs the real sink at startup, so library users and
/// tests never put a window on screen. `PEEKABOO_ACTIVITY_INDICATOR=0` turns it off.
public enum MCPActivityIndicator {
    /// Tools that read or drive the desktop. Others (sleep, shell, clipboard, agent, browser, permissions,
    /// analyze of a file) show nothing.
    static let desktopTools: Set<String> = [
        "action", "app", "batch", "capture", "click", "dialog", "dock", "drag", "image", "inspect_ui", "menu",
        "move", "paste", "press", "scroll", "see", "select_text", "set_value", "space", "type", "verify_state",
        "window",
    ]

    /// Test seam: replaces the installed sink for one task.
    @TaskLocal static var sink: (any MCPActivitySink)?
    /// How often a running call refreshes its action; well under the pill's 120 s watchdog. Test seam.
    @TaskLocal static var refreshInterval: Duration = .seconds(60)
    /// The action of the call this task runs, so a batch step can name its app on it.
    @TaskLocal static var current: Activity?

    final class Activity: @unchecked Sendable {
        let id: String
        let sink: any MCPActivitySink
        private let lock = NSLock()
        private var storedLabel: String?

        init(id: String, sink: any MCPActivitySink, label: String?) {
            self.id = id
            self.sink = sink
            self.storedLabel = label
        }

        var label: String? {
            self.lock.withLock { self.storedLabel }
        }

        /// Sets the label; false when it was already that.
        func setLabel(_ label: String) -> Bool {
            self.lock.withLock {
                guard self.storedLabel != label else { return false }
                self.storedLabel = label
                return true
            }
        }
    }

    /// Names the app of a step that runs inside the current action (a batch step) on that action.
    static func relabel(
        toolName: String,
        arguments: ToolArguments,
        snapshotApp: (String) async -> String? = { _ in nil }) async
    {
        guard let activity = self.current, self.desktopTools.contains(toolName),
              let label = await self.label(
                  toolName: toolName,
                  arguments: arguments,
                  snapshotApp: snapshotApp,
                  windowOwner: self.windowOwnerName),
              activity.setLabel(label)
        else { return }
        await activity.sink.refresh(id: activity.id, label: label)
    }

    private static let installed = InstalledSink()

    /// Called once by `peekaboo mcp` before it serves. No-op when the pill is turned off.
    public static func installForThisProcess(
        environment: [String: String] = ProcessInfo.processInfo.environment)
    {
        guard ActivityIndicatorEndpoint.isEnabled(environment) else { return }
        self.installed.set(RendererActivitySink())
    }

    static func around<T>(
        toolName: String,
        arguments: ToolArguments,
        snapshotApp: (String) async -> String? = { _ in nil },
        _ body: () async throws -> T) async rethrows -> T
    {
        // A call that is already cancelled shows nothing and never waits for the renderer.
        guard self.desktopTools.contains(toolName), !Task.isCancelled,
              let sink = self.sink ?? self.installed.value
        else {
            return try await body()
        }
        let id = UUID().uuidString
        let label = await self.label(
            toolName: toolName,
            arguments: arguments,
            snapshotApp: snapshotApp,
            windowOwner: self.windowOwnerName)
        await sink.begin(id: id, label: label)
        let activity = Activity(id: id, sink: sink, label: label)
        // A long call refreshes its action, so the pill's watchdog only expires actions whose end was lost.
        let interval = self.refreshInterval
        let refresh = Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
                await sink.refresh(id: id, label: activity.label)
            }
        }
        // A refresh begin still in flight must reach the pill before the end, or it would start the action again.
        let finish = {
            refresh.cancel()
            await refresh.value
            await sink.end(id: id)
        }
        do {
            let result = try await self.$current.withValue(activity) { try await body() }
            await finish()
            return result
        } catch {
            await finish()
            throw error
        }
    }

    /// The app the call targets, from the arguments each tool takes: app, app_target (not a screen or the
    /// frontmost alias; an "App:2" index is dropped), the app and dock tools' name and to, drag's to_app, a pid,
    /// or the app of the snapshot (snapshot, coordinate_reference) or window (window_id) the call is routed through.
    static func label(
        toolName: String,
        arguments: ToolArguments,
        snapshotApp: (String) async -> String?,
        windowOwner: (Int) -> String?) async -> String?
    {
        func text(_ key: String) -> String? {
            guard let value = arguments.getString(key)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty
            else { return nil }
            return value
        }
        var keys = ["app", "to_app"]
        if toolName == "app" || toolName == "dock" { keys += ["name", "to"] }
        for key in keys {
            if let value = text(key) { return value }
        }
        if let target = text("app_target"), let app = self.appName(fromTarget: target) { return app }
        if let pid = arguments.getValue(for: "pid")?.intValue, let pid = pid_t(exactly: pid) {
            return NSRunningApplication(processIdentifier: pid)?.localizedName
        }
        for key in ["snapshot", "coordinate_reference"] {
            if let id = text(key), let app = await snapshotApp(id) { return app }
        }
        if let windowID = arguments.getValue(for: "window_id")?.intValue, let app = windowOwner(windowID) {
            return app
        }
        return nil
    }

    static func appName(fromTarget target: String) -> String? {
        let lowered = target.lowercased()
        if lowered == "frontmost" { return NSWorkspace.shared.frontmostApplication?.localizedName }
        guard lowered != "screen", !lowered.hasPrefix("screen:"), !["menubar", "desktop"].contains(lowered)
        else { return nil }
        if lowered.hasPrefix("pid:"), let pid = pid_t(target.dropFirst(4)) {
            return NSRunningApplication(processIdentifier: pid)?.localizedName
        }
        if let colon = target.lastIndex(of: ":"), Int(target[target.index(after: colon)...]) != nil {
            return String(target[..<colon])
        }
        return target
    }

    /// The owner app of a window, from the window list (no Screen Recording needed for the owner name).
    static func windowOwnerName(_ windowID: Int) -> String? {
        guard let id = CGWindowID(exactly: windowID),
              let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.first
        else { return nil }
        return info[kCGWindowOwnerName as String] as? String
    }

    private final class InstalledSink: @unchecked Sendable {
        private let lock = NSLock()
        private var sink: (any MCPActivitySink)?

        var value: (any MCPActivitySink)? {
            self.lock.withLock { self.sink }
        }

        func set(_ sink: any MCPActivitySink) {
            self.lock.withLock { self.sink = sink }
        }
    }
}

/// Sends begin/end to this process's overlay renderer (the phantom cursor host), starting it on demand.
/// Begin waits for the reply, which comes once the pill is on screen, so a capture that follows excludes it.
struct RendererActivitySink: MCPActivitySink {
    func begin(id: String, label: String?) async {
        await PhantomCursorClient.send(
            PhantomCursorRequest(kind: .activityBegin, label: label, activityID: id),
            timeout: 2.0,
            spawnIfNeeded: true)
    }

    func refresh(id: String, label: String?) async {
        await PhantomCursorClient.send(
            PhantomCursorRequest(kind: .activityBegin, label: label, activityID: id),
            timeout: 0.3,
            spawnIfNeeded: false)
    }

    func end(id: String) async {
        await PhantomCursorClient.send(
            PhantomCursorRequest(kind: .activityEnd, activityID: id),
            timeout: 0.3,
            spawnIfNeeded: false)
    }
}
