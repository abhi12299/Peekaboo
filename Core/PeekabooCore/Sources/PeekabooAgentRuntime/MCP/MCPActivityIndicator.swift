import AppKit
import Foundation
import PeekabooFoundation
import TachikomaMCP

protocol MCPActivitySink: Sendable {
    func begin(label: String?) async
    func end() async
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
        _ body: () async throws -> T) async rethrows -> T
    {
        guard self.desktopTools.contains(toolName), let sink = self.sink ?? self.installed.value else {
            return try await body()
        }
        await sink.begin(label: self.label(arguments))
        do {
            let result = try await body()
            await sink.end()
            return result
        } catch {
            await sink.end()
            throw error
        }
    }

    static func label(_ arguments: ToolArguments) -> String? {
        for key in ["app", "target_app"] {
            if let app = arguments.getString(key)?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty {
                return app
            }
        }
        if let pid = arguments.getValue(for: "pid")?.intValue, let pid = pid_t(exactly: pid) {
            return NSRunningApplication(processIdentifier: pid)?.localizedName
        }
        return nil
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
    func begin(label: String?) async {
        await PhantomCursorClient.send(
            PhantomCursorRequest(kind: .activityBegin, label: label),
            timeout: 2.0,
            spawnIfNeeded: true)
    }

    func end() async {
        await PhantomCursorClient.send(PhantomCursorRequest(kind: .activityEnd), timeout: 0.3, spawnIfNeeded: false)
    }
}
