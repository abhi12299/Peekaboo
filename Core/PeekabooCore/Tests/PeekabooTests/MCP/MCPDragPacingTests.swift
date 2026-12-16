import Foundation
import PeekabooAutomationKit
import PeekabooFoundation
import TachikomaMCP
import Testing
@testable import PeekabooAgentRuntime

@MainActor
@Suite(.serialized)
struct MCPDragPacingTests {
    @Test
    func `foreground drag passes hold and settle to the drag request`() async throws {
        let automation = MockAutomationService(accessibilityGranted: true)
        let context = await MCPToolTestHelpers.makeContext(automation: automation)

        let response = try await DragTool(context: context).execute(arguments: ToolArguments(raw: [
            "from_coords": "100,100",
            "to_coords": "300,100",
            "foreground": true,
            "hold_ms": 80,
            "settle_ms": 400,
        ]))

        #expect(!response.isError)
        let request = try #require(automation.dragRequests.first)
        #expect(request.holdMilliseconds == 80)
        #expect(request.settleMilliseconds == 400)
    }
}
