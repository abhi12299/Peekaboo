import Foundation
import PeekabooAutomationKit
import PeekabooAutomationKitTestSupport
import PeekabooFoundation
import TachikomaMCP
import Testing
@testable import PeekabooAgentRuntime

@MainActor
@Suite(.serialized)
struct MCPTypeTypingPacingTests {
    @Test
    func `type passes chunk and key delay arguments to the typing service`() async throws {
        let automation = PacingRecordingTypeAutomation(accessibilityGranted: true)
        let context = await MCPToolTestHelpers.makeContext(automation: automation)

        let response = try await TypeTool(context: context).execute(arguments: ToolArguments(raw: [
            "text": "hello",
            "foreground": true,
            "chunk_size": 32,
            "chunk_pause_ms": 250,
            "min_key_delay_ms": 45,
        ]))

        #expect(response.isError == false)
        #expect(automation.pacingSeenByTypeActions == TypingPacing.Request(
            chunkSize: 32,
            chunkPauseMilliseconds: 250,
            minimumKeyDelayMilliseconds: 45))
    }

    /// A Bridge host types in another process: a task-local pacing request cannot reach it. Refuse explicit
    /// pacing there instead of dropping it; the host still applies its own remote-desktop defaults.
    @Test
    func `type refuses explicit pacing on a remote host instead of dropping it`() async throws {
        let automation = PacingRecordingTypeAutomation(accessibilityGranted: true)
        let context = await MCPToolTestHelpers.makeContext(automation: automation, executionHost: .remote)

        let response = try await TypeTool(context: context).execute(arguments: ToolArguments(raw: [
            "text": "hello",
            "foreground": true,
            "chunk_size": 32,
        ]))

        #expect(response.isError)
        let text = response.content.compactMap { content -> String? in
            if case let .text(text, _, _) = content { return text }
            return nil
        }.joined()
        #expect(text.contains("chunk_size"))
        #expect(automation.typeActionsCallCount == 0)
    }

    @Test
    func `type without pacing arguments leaves the target default`() async throws {
        let automation = PacingRecordingTypeAutomation(accessibilityGranted: true)
        let context = await MCPToolTestHelpers.makeContext(automation: automation)

        _ = try await TypeTool(context: context).execute(arguments: ToolArguments(raw: [
            "text": "hello",
            "foreground": true,
        ]))

        #expect(automation.typeActionsCallCount == 1)
        #expect(automation.pacingSeenByTypeActions == nil)
    }
}

@MainActor
final class PacingRecordingTypeAutomation: MockAutomationService, ScriptedUIAutomationActionOutcomeProviding {
    let uiAutomationOutcomeScript = UIAutomationOutcomeScript(defaultResponse: .outcome(.confirmedChange(
        delivery: .init(mechanism: .globalEvents, mode: .foreground))))
    private(set) var pacingSeenByTypeActions: TypingPacing.Request?
    private(set) var typeActionsCallCount = 0

    override func typeActions(
        _ actions: [TypeAction],
        cadence: TypingCadence,
        snapshotId: String?) async throws -> TypeResult
    {
        self.typeActionsCallCount += 1
        self.pacingSeenByTypeActions = TypingPacing.requested
        return try await super.typeActions(actions, cadence: cadence, snapshotId: snapshotId)
    }
}
