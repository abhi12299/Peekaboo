import Foundation
import PeekabooFoundation
import Testing
@testable import PeekabooAutomationKit

/// A remote-desktop window forwards only input it receives as the active app. Background input never reaches
/// the remote side, so it is refused before anything is sent instead of being reported as dispatched.
@MainActor
struct RemoteCanvasBackgroundRefusalTests {
    @Test
    func `the classifier puts the Windows App in the remote canvas kind`() {
        let metadata = WindowRoutedApplicationClassifier.Metadata(
            bundleIdentifier: "com.microsoft.rdc.macos",
            principalClass: "NSApplication",
            hasElectronAsarIntegrity: false,
            isCatalyst: false)
        #expect(WindowRoutedApplicationClassifier(metadata: metadata).kind == .remoteCanvas)
    }

    @Test
    func `a background operation on a remote canvas is refused before it runs`() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-canvas-refusal-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executor = DesktopOperationExecutor(
            laneCoordinator: DesktopOperationLaneCoordinator(coordinationRootURL: root),
            isRemoteCanvasProcess: { $0 == 4242 })
        var ranSteps: [String] = []
        let plan = try DesktopOperationPlan(
            verb: .click,
            selector: .focused,
            captureReceipt: DesktopOperationPlan.CaptureReceipt(
                target: .process(UIAutomationTarget.Process(processIdentifier: 4242))),
            strategy: .actionFirst,
            prepare: { ranSteps.append("prepare") },
            action: .init {
                ranSteps.append("action")
                return UIInputExecutionResult.Action(outcome: .confirmedNoChange())
            },
            synthesis: .init {
                ranSteps.append("synthesis")
                return .confirmedNoChange()
            })

        do {
            _ = try await executor.execute(plan)
            Issue.record("Expected a pre-dispatch refusal")
        } catch let failure as DesktopActionFailure {
            #expect(failure.outcome.state == .refused)
            #expect(!failure.outcome.dispatchState.mutationDispatched)
            #expect(failure.message.contains("remote desktop"))
            #expect(failure.hint?.contains("foreground=true") == true)
        }
        #expect(ranSteps.isEmpty)
    }
}
