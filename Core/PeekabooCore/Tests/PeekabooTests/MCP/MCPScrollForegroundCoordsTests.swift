import Foundation
import PeekabooAutomationKit
import PeekabooFoundation
import TachikomaMCP
import Testing
@testable import PeekabooAgentRuntime

@MainActor
@Suite(.serialized)
struct MCPScrollForegroundCoordsTests {
    @Test
    func `foreground scroll accepts global coords without a snapshot`() async throws {
        let automation = MockAutomationService(accessibilityGranted: true)
        let context = await MCPToolTestHelpers.makeContext(automation: automation)

        let response = try await ScrollTool(context: context).execute(arguments: ToolArguments(raw: [
            "direction": "down",
            "amount": 2,
            "coords": "400,300",
            "foreground": true,
        ]))

        #expect(!response.isError)
        let request = try #require(automation.scrollRequests.first)
        #expect(request.point == CGPoint(x: 400, y: 300))
        #expect(request.foreground)
        #expect(request.expectedWindow == nil)
    }

    @Test
    func `keys method scrolls with page keys in the foreground`() async throws {
        let automation = HotkeyCountingAutomation(accessibilityGranted: true)
        let context = await MCPToolTestHelpers.makeContext(automation: automation)

        let response = try await ScrollTool(context: context).execute(arguments: ToolArguments(raw: [
            "direction": "down",
            "amount": 3,
            "method": "keys",
            "foreground": true,
        ]))

        #expect(!response.isError)
        #expect(automation.hotkeys == ["pagedown", "pagedown", "pagedown"])
        #expect(automation.scrollRequests.isEmpty)
    }

    /// Key scrolling keeps the press outcome contract: a refused key is an error and stops the sequence.
    @Test
    func `keys method stops and reports a refused key`() async throws {
        let automation = StubAutomationService()
        automation.uiAutomationOutcomeScript.append(.refused(reason: .permissionDenied), for: .hotkey)
        let context = await MCPToolTestHelpers.makeContext(automation: automation)

        let response = try await ScrollTool(context: context).execute(arguments: ToolArguments(raw: [
            "direction": "down",
            "amount": 3,
            "method": "keys",
            "foreground": true,
        ]))

        #expect(response.isError)
        #expect(response.meta?.objectValue?["state"] == .string("refused"))
        #expect(automation.uiAutomationOutcomeScript.callCount(for: .hotkey) == 1)
    }

    @Test
    func `keys method refuses a negative delay`() async throws {
        let automation = StubAutomationService()
        let context = await MCPToolTestHelpers.makeContext(automation: automation)

        let response = try await ScrollTool(context: context).execute(arguments: ToolArguments(raw: [
            "direction": "down",
            "amount": 2,
            "method": "keys",
            "foreground": true,
            "delay": -5,
        ]))

        #expect(response.isError)
        #expect(automation.uiAutomationOutcomeScript.callCount(for: .hotkey) == 0)
    }

    /// Keys go to the frontmost window, so a selector naming another window must be refused, not dropped.
    @Test(arguments: ["snapshot", "coordinate_reference", "coordinate_space"])
    func `keys method refuses window selectors it cannot honour`(selector: String) async throws {
        let automation = StubAutomationService()
        let context = await MCPToolTestHelpers.makeContext(automation: automation)

        let response = try await ScrollTool(context: context).execute(arguments: ToolArguments(raw: [
            "direction": "down",
            "amount": 1,
            "method": "keys",
            "foreground": true,
            selector: "ps1_0123456789abcdef0123456789abcdef",
        ]))

        #expect(response.isError)
        #expect(automation.uiAutomationOutcomeScript.callCount(for: .hotkey) == 0)
    }

    @Test
    func `keys method requires foreground`() async throws {
        let automation = HotkeyCountingAutomation(accessibilityGranted: true)
        let context = await MCPToolTestHelpers.makeContext(automation: automation)

        let response = try await ScrollTool(context: context).execute(arguments: ToolArguments(raw: [
            "direction": "down",
            "amount": 1,
            "method": "keys",
            "on": "S1",
        ]))

        #expect(response.isError)
        let text = response.content.compactMap { content -> String? in
            if case let .text(text, _, _) = content { return text }
            return nil
        }.joined()
        #expect(text.contains("method=keys"))
        #expect(automation.hotkeys.isEmpty)
    }
}

@MainActor
final class HotkeyCountingAutomation: MockAutomationService {
    private(set) var hotkeys: [String] = []

    override func hotkey(keys: String, holdDuration: Int) async throws {
        self.hotkeys.append(keys)
        try await super.hotkey(keys: keys, holdDuration: holdDuration)
    }
}
