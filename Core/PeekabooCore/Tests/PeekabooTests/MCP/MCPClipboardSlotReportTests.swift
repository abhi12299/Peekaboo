import AppKit
import Foundation
import PeekabooAutomationKit
import PeekabooFoundation
import TachikomaMCP
import Testing
@testable import PeekabooAgentRuntime

/// Uses a real clipboard service on a uniquely named board; the user's clipboard is never touched.
@MainActor
@Suite(.serialized)
struct MCPClipboardSlotReportTests {
    @Test
    func `save reports the item count, types and size it saved`() async throws {
        try await withMCPClipboardBoard { board, _, tool in
            #expect(board.setString("hello", forType: .string))

            let response = try await tool.execute(arguments: ToolArguments(raw: ["action": "save", "slot": "vdi"]))

            #expect(!response.isError)
            let meta = try #require(response.meta?.objectValue)
            #expect(meta["slot"] == .string("vdi"))
            #expect(meta["item_count"] == .int(1))
            #expect(meta["types"] == .array([.string(NSPasteboard.PasteboardType.string.rawValue)]))
            #expect(meta["byte_count"] == .int(5))
            #expect(meta["unreadable_types"] == .array([]))
        }
    }

    @Test(arguments: [false, true])
    func `restore keeps the slot unless clear_after is set`(clearAfter: Bool) async throws {
        try await withMCPClipboardBoard { board, slot, tool in
            #expect(board.setString("saved", forType: .string))
            _ = try await tool.execute(arguments: ToolArguments(raw: ["action": "save", "slot": "vdi"]))
            board.clearContents()
            #expect(board.setString("temporary", forType: .string))

            var raw: [String: Any] = ["action": "restore", "slot": "vdi"]
            if clearAfter { raw["clear_after"] = true }
            let response = try await tool.execute(arguments: ToolArguments(raw: raw))

            #expect(!response.isError)
            #expect(board.string(forType: .string) == "saved")
            #expect((slot.string(forType: .string) == "saved") == !clearAfter)
        }
    }

    @Test
    func `saving an empty clipboard is an error that says nothing was saved`() async throws {
        try await withMCPClipboardBoard { board, slot, tool in
            #expect(board.setString("previous", forType: .string))
            _ = try await tool.execute(arguments: ToolArguments(raw: ["action": "save", "slot": "vdi"]))
            board.clearContents()

            let response = try await tool.execute(arguments: ToolArguments(raw: ["action": "save", "slot": "vdi"]))

            #expect(response.isError)
            let text = response.content.compactMap { content -> String? in
                if case let .text(text, _, _) = content { return text }
                return nil
            }.joined()
            #expect(text.contains("nothing was saved"))
            #expect(slot.string(forType: .string) == "previous")
        }
    }
}

extension MCPClipboardSlotReportTests {
    /// A partial save can keep a minor type and lose the real content, so it must not read as "Saved".
    @Test
    func `a partial save says partly saved`() async throws {
        try await withMCPClipboardBoard { board, _, tool in
            let provider = NeverProvidingPasteboardData()
            let item = NSPasteboardItem()
            #expect(item.setString("marker", forType: .string))
            #expect(item.setDataProvider(provider, forTypes: [.init("com.example.remote.payload")]))
            board.clearContents()
            #expect(board.writeObjects([item]))

            let response = try await tool.execute(arguments: ToolArguments(raw: ["action": "save", "slot": "vdi"]))

            let text = response.content.compactMap { content -> String? in
                if case let .text(text, _, _) = content { return text }
                return nil
            }.joined()
            #expect(text.hasPrefix("Partly saved"))
            #expect(response.meta?.objectValue?["partial"] == .bool(true))
            withExtendedLifetime(provider) {}
        }
    }
}

final class NeverProvidingPasteboardData: NSObject, NSPasteboardItemDataProvider {
    func pasteboard(_: NSPasteboard?, item _: NSPasteboardItem, provideDataForType _: NSPasteboard.PasteboardType) {}
}

@MainActor
func withMCPClipboardBoard(
    slotName: String = "vdi",
    _ operation: (NSPasteboard, NSPasteboard, ClipboardTool) async throws -> Void) async throws
{
    let board = NSPasteboard.withUniqueName()
    let slot = NSPasteboard(name: .init("\(board.name.rawValue).boo.peekaboo.clipboard.slot.\(slotName)"))
    precondition(board.name != .general)
    defer {
        board.clearContents()
        slot.clearContents()
        board.releaseGlobally()
        slot.releaseGlobally()
    }
    let context = await MCPToolTestHelpers.makeContext(clipboard: ClipboardService(pasteboard: board))
    try await operation(board, slot, ClipboardTool(context: context))
}
