import AppKit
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
    func `a desktop tool shows the pill for its whole run`() async throws {
        let sink = RecordingActivitySink()
        let automation = MockAutomationService(accessibilityGranted: true)
        let context = await MCPToolTestHelpers.makeContext(automation: automation)

        _ = try await MCPActivityIndicator.$sink.withValue(sink) {
            try await context.execute(tool: ClickTool(context: context), arguments: ToolArguments(raw: [
                "coords": "10,10",
                "foreground": true,
            ]))
        }

        #expect(sink.events == ["begin -", "end"])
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

    /// Each call is one action with its own ID, so an end only closes its own action in the pill.
    @Test
    func `begin and end of one call share an id that other calls do not`() async throws {
        let sink = RecordingActivitySink()

        try await MCPActivityIndicator.$sink.withValue(sink) {
            for _ in 0..<2 {
                try await MCPActivityIndicator.around(toolName: "type", arguments: ToolArguments(raw: [:])) {}
            }
        }

        let ids = sink.ids
        #expect(ids.count == 4)
        #expect(ids[0] == ids[1])
        #expect(ids[2] == ids[3])
        #expect(ids[0] != ids[2])
    }

    /// A call that runs longer than the refresh interval sends its begin again, so the pill's watchdog does not
    /// expire a legitimate long action (a long capture or batch).
    @Test
    func `a long call refreshes its action`() async throws {
        let sink = RecordingActivitySink()

        try await MCPActivityIndicator.$refreshInterval.withValue(.milliseconds(20)) {
            try await MCPActivityIndicator.$sink.withValue(sink) {
                try await MCPActivityIndicator.around(toolName: "capture", arguments: ToolArguments(raw: [:])) {
                    try await Task.sleep(for: .milliseconds(120))
                }
            }
        }

        #expect(sink.events.first == "begin -")
        #expect(sink.events.contains("refresh -"))
        #expect(Set(sink.ids).count == 1)
        #expect(sink.events.last == "end")
    }
}

extension MCPActivityIndicatorTests {
    /// batch runs its steps inside one action: each step's target names the pill as the step starts.
    @Test
    func `a batch step names its app on the running action`() async {
        let sink = RecordingActivitySink()

        await MCPActivityIndicator.$sink.withValue(sink) {
            await MCPActivityIndicator.around(toolName: "batch", arguments: ToolArguments(raw: [:])) {
                await MCPActivityIndicator.relabel(
                    toolName: "see",
                    arguments: ToolArguments(raw: ["app_target": "Safari"]))
            }
        }

        #expect(sink.events == ["begin -", "refresh Safari", "end"])
        #expect(Set(sink.ids).count == 1)
    }

    /// The pill names the app from the arguments each tool really takes: app, app_target (not a screen), the app
    /// tool's name and to, drag's to_app, a pid, or the app of the snapshot or window the call is routed through.
    @Test(arguments: LabelCase.allCases)
    func `the pill names the app the call targets`(_ item: LabelCase) async {
        let label = await MCPActivityIndicator.label(
            toolName: item.tool,
            arguments: ToolArguments(raw: item.arguments),
            snapshotApp: { $0 == "s1" ? "Windows App" : nil },
            windowOwner: { $0 == 77 ? "Windows App" : nil })

        #expect(label == item.expected)
    }

    /// A call that is already cancelled starts no pill (and so never waits for the renderer).
    @Test
    func `a cancelled call shows nothing`() async {
        let sink = RecordingActivitySink()

        let task = Task {
            await MCPActivityIndicator.$sink.withValue(sink) {
                withUnsafeCurrentTask { $0?.cancel() }
                await MCPActivityIndicator.around(toolName: "type", arguments: ToolArguments(raw: [:])) {}
            }
        }
        await task.value

        #expect(sink.events.isEmpty)
    }

    /// A refresh that is still being delivered when the call ends must not arrive after the end, or it would start
    /// the action again and keep the pill up until its watchdog.
    @Test
    func `the end comes after a refresh still in flight`() async throws {
        let sink = RecordingActivitySink(beginDelay: .milliseconds(60))

        try await MCPActivityIndicator.$refreshInterval.withValue(.milliseconds(10)) {
            try await MCPActivityIndicator.$sink.withValue(sink) {
                try await MCPActivityIndicator.around(toolName: "capture", arguments: ToolArguments(raw: [:])) {
                    try await Task.sleep(for: .milliseconds(30))
                }
            }
        }
        try await Task.sleep(for: .milliseconds(150))

        #expect(sink.events.last == "end")
    }
}

final class RecordingActivitySink: MCPActivitySink, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [(event: String, id: String)] = []
    private let beginDelay: Duration?

    init(beginDelay: Duration? = nil) {
        self.beginDelay = beginDelay
    }

    var events: [String] {
        self.lock.withLock { self.recorded.map(\.event) }
    }

    var ids: [String] {
        self.lock.withLock { self.recorded.map(\.id) }
    }

    func begin(id: String, label: String?) async {
        self.lock.withLock { self.recorded.append(("begin \(label ?? "-")", id)) }
    }

    func end(id: String) async {
        self.lock.withLock { self.recorded.append(("end", id)) }
    }

    func refresh(id: String, label: String?) async {
        if let beginDelay { try? await Task.sleep(for: beginDelay) }
        self.lock.withLock { self.recorded.append(("refresh \(label ?? "-")", id)) }
    }
}

enum LabelCase: CaseIterable, Sendable {
    case appTarget, appTargetIndex, appTargetScreen, appTargetFrontmost, appToolName, appToolSwitch, dragToApp
    case screenSharing
    case snapshot, coordinateReference, windowID, nothing

    var tool: String {
        switch self {
        case .appToolName, .appToolSwitch: "app"
        case .dragToApp: "drag"
        case .snapshot, .coordinateReference: "click"
        case .appTarget, .appTargetIndex, .appTargetScreen, .appTargetFrontmost, .screenSharing: "see"
        case .windowID, .nothing: "type"
        }
    }

    var arguments: [String: any Sendable] {
        switch self {
        case .appTarget: ["app_target": "Safari"]
        case .appTargetIndex: ["app_target": "Safari:2"]
        case .appTargetScreen: ["app_target": "screen:0"]
        case .appTargetFrontmost: ["app_target": "frontmost"]
        case .screenSharing: ["app_target": "Screen Sharing"]
        case .appToolName: ["action": "launch", "name": "Notes"]
        case .appToolSwitch: ["action": "switch", "to": "Finder"]
        case .dragToApp: ["to_app": "Trash"]
        case .snapshot: ["snapshot": "s1"]
        case .coordinateReference: ["coordinate_reference": "s1"]
        case .windowID: ["window_id": 77]
        case .nothing: [:]
        }
    }

    var expected: String? {
        switch self {
        case .appTarget, .appTargetIndex: "Safari"
        case .appTargetScreen, .nothing: nil
        case .appTargetFrontmost: NSWorkspace.shared.frontmostApplication?.localizedName
        case .screenSharing: "Screen Sharing"
        case .appToolName: "Notes"
        case .appToolSwitch: "Finder"
        case .dragToApp: "Trash"
        case .snapshot, .coordinateReference, .windowID: "Windows App"
        }
    }
}
