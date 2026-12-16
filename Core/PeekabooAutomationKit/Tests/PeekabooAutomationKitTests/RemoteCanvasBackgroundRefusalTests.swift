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

    /// Events posted to the client process never reach the remote side, so the event route is refused.
    @Test
    func `a background event route on a remote canvas is refused before anything is posted`() async throws {
        let (executor, cleanup) = Self.executor()
        defer { cleanup() }
        var ranSteps: [String] = []
        let plan = try Self.plan(strategy: .synthOnly, steps: { ranSteps.append($0) })

        do {
            _ = try await executor.execute(plan)
            Issue.record("Expected a pre-dispatch refusal")
        } catch let failure as DesktopActionFailure {
            #expect(failure.outcome.state == .refused)
            #expect(!failure.outcome.dispatchState.mutationDispatched)
            #expect(failure.message.contains("remote desktop"))
            #expect(failure.hint?.contains("foreground=true") == true)
        }
        #expect(!ranSteps.contains("synthesis"))
    }

    /// Accessibility actions on the client's own controls (its device list, toolbar, connect dialog) worked
    /// before and need no events, so they still run.
    @Test
    func `a background accessibility action on a remote canvas still runs`() async throws {
        let (executor, cleanup) = Self.executor()
        defer { cleanup() }
        var ranSteps: [String] = []
        let plan = try Self.plan(strategy: .actionFirst, steps: { ranSteps.append($0) })

        _ = try await executor.execute(plan)

        #expect(ranSteps == ["prepare", "action"])
    }

    /// Background typing tries an AX edit first and falls back to key events posted to the process. On a
    /// remote canvas the AX edit is unsupported, and the fallback events never reach the remote side.
    @Test
    func `background typing falls back to no key event on a remote canvas`() async {
        var posted: [String] = []
        var driver = TargetedTypeInputDriver()
        driver.insertText = { _, _, _, _, _ in .unsupported }
        driver.typeCharacter = { character, _ in posted.append(String(character)) }
        driver.tapKey = { code, _, _ in posted.append("key \(code)") }
        let isRemote: @Sendable (pid_t) -> Bool = { $0 == 4242 }

        await RemoteCanvasApplications.$processOverride.withValue(isRemote) {
            do {
                _ = try await driver.character(
                    "a",
                    processIdentifier: 4242,
                    strategy: .actionFirst,
                    keyboardDelivery: .init(mechanism: .processTargetedEvents, mode: .background))
                Issue.record("Expected the character to be refused")
            } catch let failure as DesktopActionFailure {
                #expect(failure.message.contains("remote desktop"))
            } catch {
                Issue.record("Unexpected error: \(error)")
            }
            do {
                try driver.tapKeyboardKey(0, flags: .maskCommand, processIdentifier: 4242)
                Issue.record("Expected the key to be refused")
            } catch let failure as DesktopActionFailure {
                #expect(failure.message.contains("remote desktop"))
            } catch {
                Issue.record("Unexpected error: \(error)")
            }
        }
        #expect(posted.isEmpty)
    }

    static func executor() -> (DesktopOperationExecutor, () -> Void) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-canvas-refusal-\(UUID().uuidString)", isDirectory: true)
        let executor = DesktopOperationExecutor(
            laneCoordinator: DesktopOperationLaneCoordinator(coordinationRootURL: root),
            isRemoteCanvasProcess: { $0 == 4242 })
        return (executor, { try? FileManager.default.removeItem(at: root) })
    }

    static func plan(
        strategy: UIInputStrategy,
        steps: @escaping @MainActor (String) -> Void) throws -> DesktopOperationPlan
    {
        try DesktopOperationPlan(
            verb: .click,
            selector: .focused,
            captureReceipt: DesktopOperationPlan.CaptureReceipt(
                target: .process(UIAutomationTarget.Process(processIdentifier: 4242))),
            strategy: strategy,
            prepare: { steps("prepare") },
            action: .init {
                steps("action")
                return UIInputExecutionResult.Action(outcome: .confirmedNoChange())
            },
            synthesis: .init {
                steps("synthesis")
                return .confirmedNoChange()
            })
    }
}
