import AppKit
import Foundation
import PeekabooFoundation

/// Apps whose windows stream a remote screen as pixels (remote desktop, VNC, VDI clients).
///
/// Accessibility sees only the client's own chrome in these windows, and the client forwards only input it
/// receives as the active app. Add more bundle IDs with `PEEKABOO_REMOTE_CANVAS_BUNDLE_IDS` (comma-separated).
public enum RemoteCanvasApplications {
    /// Test seam: replaces the bundle-ID check of `isRemoteCanvasProcess` for one task.
    @TaskLocal public static var processOverride: (@Sendable (pid_t) -> Bool)?

    static let environmentKey = "PEEKABOO_REMOTE_CANVAS_BUNDLE_IDS"

    static let defaultBundleIdentifiers: Set<String> = [
        "com.microsoft.rdc.macos",
        "com.apple.screensharing",
        "com.citrix.receiver.icaviewer.mac",
        "com.vmware.horizon",
        "com.omnissa.horizonapp",
        "com.omnissa.horizon.client.mac",
        "com.realvnc.vncviewer",
    ]

    static func contains(
        bundleIdentifier: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool
    {
        guard let bundleIdentifier = bundleIdentifier?.lowercased(), !bundleIdentifier.isEmpty else { return false }
        return self.bundleIdentifiers(environment: environment).contains(bundleIdentifier)
    }

    static func bundleIdentifiers(environment: [String: String]) -> Set<String> {
        let extra = (environment[self.environmentKey] ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        return self.defaultBundleIdentifiers.union(extra)
    }

    @MainActor
    static func isRemoteCanvasProcess(_ processIdentifier: pid_t) -> Bool {
        if let processOverride { return processOverride(processIdentifier) }
        return self
            .contains(bundleIdentifier: NSRunningApplication(processIdentifier: processIdentifier)?.bundleIdentifier)
    }

    /// For tools that do work before the executor (a temporary clipboard write, a focus check): the refusal
    /// for background input to `processIdentifier`, or nil when it is not a remote-desktop client.
    @MainActor
    public static func backgroundInputRefusal(forProcess processIdentifier: pid_t?) -> DesktopActionFailure? {
        guard let processIdentifier, self.isRemoteCanvasProcess(processIdentifier) else { return nil }
        return self.backgroundInputRefusal()
    }

    /// Background input never reaches a remote-desktop window; say so before anything is sent.
    static func backgroundInputRefusal() -> DesktopActionFailure {
        .preDispatchRefusal(
            reason: .operationUnsupported,
            message: "This window streams a remote desktop. Background input does not reach the remote side, " +
                "so nothing was sent.",
            hint: "Use foreground=true for clicks, typing, keys, scrolls and drags in this window.")
    }
}
