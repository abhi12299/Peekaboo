import Foundation
import PeekabooAutomationKit
import TachikomaMCP
import Testing
@testable import PeekabooAgentRuntime

/// The activity pill shows while a tool reads or drives the desktop, and names the target app.
@MainActor
@Suite(.serialized)
struct MCPActivityIndicatorTests {
    @Test
    func `a desktop tool shows the pill for its whole run and names the app`() async throws {
        let sink = RecordingActivitySink()
        let automation = MockAutomationService(accessibilityGranted: true)
        let context = await MCPToolTestHelpers.makeContext(automation: automation)

        _ = try await MCPActivityIndicator.$sink.withValue(sink) {
            try await context.execute(tool: ClickTool(context: context), arguments: ToolArguments(raw: [
                "coords": "10,10",
                "foreground": true,
                "app": "Windows App",
            ]))
        }

        #expect(sink.events == ["begin Windows App", "end"])
    }

    @Test
    func `a tool that does not touch the desktop shows nothing`() async throws {
        let sink = RecordingActivitySink()
        let context = await MCPToolTestHelpers.makeContext()

        _ = try await MCPActivityIndicator.$sink.withValue(sink) {
            try await context.execute(tool: SleepTool(), arguments: ToolArguments(raw: ["duration": 1]))
        }

        #expect(sink.events.isEmpty)
    }

    @Test
    func `the pill ends even when the tool throws`() async {
        let sink = RecordingActivitySink()
        struct Boom: Error {}

        await #expect(throws: Boom.self) {
            try await MCPActivityIndicator.$sink.withValue(sink) {
                try await MCPActivityIndicator.around(toolName: "type", arguments: ToolArguments(raw: [:])) {
                    throw Boom()
                }
            }
        }

        #expect(sink.events == ["begin -", "end"])
    }
}

final class RecordingActivitySink: MCPActivitySink, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var events: [String] {
        self.lock.withLock { self.recorded }
    }

    func begin(label: String?) async {
        self.lock.withLock { self.recorded.append("begin \(label ?? "-")") }
    }

    func end() async {
        self.lock.withLock { self.recorded.append("end") }
    }
}
