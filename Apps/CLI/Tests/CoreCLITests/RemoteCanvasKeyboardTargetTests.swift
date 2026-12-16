import CoreGraphics
import Foundation
import PeekabooAutomationKit
import PeekabooAutomationKitTestSupport
import PeekabooCore
import PeekabooFoundation
import Testing
@testable import PeekabooCLI

/// `press`, `type` and `paste` resolve their background target here, before the AX focus check and before
/// paste touches the clipboard. A remote-desktop window has no AX focus, and background keys never reach the
/// remote side, so the refusal with its foreground hint must come first.
@Suite(.serialized, .tags(.safe))
@MainActor
struct RemoteCanvasKeyboardTargetTests {
    @Test
    func `background keyboard target in a remote desktop window is refused with the foreground hint`() async throws {
        let target = AutomationTestFixtures.linkedDesktopTarget(
            bundleIdentifier: "com.microsoft.rdc.macos",
            applicationName: "Windows App",
            windowID: 77
        )
        let graph = try LinkedApplicationInventoryGraph(linkedTargets: [target])
        let services = RemoteCanvasKeyboardServices(
            applications: ScriptedApplicationInventoryService(graph: graph),
            windows: ScriptedWindowInventoryService(graph: graph)
        )
        var options = InteractionTargetOptions()
        options.windowId = 77
        let remotePID = target.processIdentity.processIdentifier
        let isRemote: @Sendable (pid_t) -> Bool = { $0 == remotePID }

        do {
            _ = try await RemoteCanvasApplications.$processOverride.withValue(isRemote) {
                try await KeyboardDeliverySupport.requireBackgroundKeyboardTarget(
                    target: options,
                    snapshotId: nil,
                    services: services,
                    requiresExplicitExactWindow: true
                )
            }
            Issue.record("Expected the remote desktop refusal")
        } catch let error as PreDispatchActionError {
            #expect(error.failure.message.contains("remote desktop"))
            #expect(error.hint?.contains("foreground=true") == true)
            #expect(error.failure.outcome.refusalReason == .operationUnsupported)
        }
    }
}

@MainActor
private final class RemoteCanvasKeyboardServices: ForwardingTestServices {
    let base = PeekabooServices(snapshotManager: InMemorySnapshotManager())
    private let stubApplications: any ApplicationServiceProtocol
    private let stubWindows: any WindowManagementServiceProtocol

    init(applications: any ApplicationServiceProtocol, windows: any WindowManagementServiceProtocol) {
        self.stubApplications = applications
        self.stubWindows = windows
    }

    var applications: any ApplicationServiceProtocol {
        self.stubApplications
    }

    var windows: any WindowManagementServiceProtocol {
        self.stubWindows
    }
}
