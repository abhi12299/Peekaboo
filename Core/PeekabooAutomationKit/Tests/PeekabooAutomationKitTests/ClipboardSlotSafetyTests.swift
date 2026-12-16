import AppKit
import Foundation
import PeekabooFoundation
import Testing
@testable import PeekabooAutomationKit

/// A slot save must never report success for a capture that lost data, and a saved slot must survive restore.
/// All boards here are uniquely named; the user's general clipboard is never touched.
@MainActor
struct ClipboardSlotSafetyTests {
    @Test
    func `saving types that cannot be read fails and keeps the previous slot`() throws {
        try withOwnedClipboardBoards { board, slot in
            let service = ClipboardService(pasteboard: board)
            _ = try service.set(ClipboardPayloadBuilder.textRequest(text: "previous"))
            try service.save(slot: "proof")
            let provider = SilentPasteboardDataProvider()
            let lazyType = NSPasteboard.PasteboardType("com.example.remote-desktop.lazy")
            board.clearContents()
            let item = NSPasteboardItem()
            #expect(item.setDataProvider(provider, forTypes: [lazyType]))
            #expect(board.writeObjects([item]))
            #expect(board.pasteboardItems?.first?.types.contains(lazyType) == true)

            #expect {
                try service.save(slot: "proof")
            } throws: { error in
                guard case let ClipboardServiceError.unreadableTypes(types) = error else { return false }
                return types == [lazyType.rawValue]
            }

            #expect(slot.string(forType: .string) == "previous")
            withExtendedLifetime(provider) {}
        }
    }
}

extension ClipboardSlotSafetyTests {
    @Test
    func `saving an empty clipboard reports empty and keeps the previous slot`() throws {
        try withOwnedClipboardBoards { board, slot in
            let service = ClipboardService(pasteboard: board)
            _ = try service.set(ClipboardPayloadBuilder.textRequest(text: "previous"))
            try service.save(slot: "proof")
            board.clearContents()

            #expect {
                try service.save(slot: "proof")
            } throws: { error in
                guard case ClipboardServiceError.empty = error else { return false }
                return true
            }

            #expect(slot.string(forType: .string) == "previous")
        }
    }

    @Test
    func `a slot can be restored more than once`() throws {
        try withOwnedClipboardBoards { board, slot in
            let service = ClipboardService(pasteboard: board)
            _ = try service.set(ClipboardPayloadBuilder.textRequest(text: "saved"))
            try service.save(slot: "proof")
            _ = try service.set(ClipboardPayloadBuilder.textRequest(text: "temporary"))

            _ = try service.restore(slot: "proof")
            _ = try service.set(ClipboardPayloadBuilder.textRequest(text: "temporary again"))
            _ = try service.restore(slot: "proof")

            #expect(board.string(forType: .string) == "saved")
            #expect(slot.string(forType: .string) == "saved")
        }
    }

    @Test
    func `restore with clear after empties the slot`() throws {
        try withOwnedClipboardBoards { board, slot in
            let service = ClipboardService(pasteboard: board)
            _ = try service.set(ClipboardPayloadBuilder.textRequest(text: "saved"))
            try service.save(slot: "proof")

            _ = try service.restore(slot: "proof", clearAfter: true)

            #expect(slot.types?.isEmpty != false)
            #expect(throws: ClipboardServiceError.self) { try service.restore(slot: "proof") }
        }
    }

    @Test
    func `save reports what the slot now holds, including types it could not read`() throws {
        try withOwnedClipboardBoards { board, _ in
            let provider = SilentPasteboardDataProvider()
            let binary = NSPasteboard.PasteboardType("com.example.binary")
            let lazyType = NSPasteboard.PasteboardType("com.example.lazy")
            let first = NSPasteboardItem()
            #expect(first.setString("hello", forType: .string))
            #expect(first.setDataProvider(provider, forTypes: [lazyType]))
            let second = NSPasteboardItem()
            #expect(second.setData(Data([1, 2, 3]), forType: binary))
            #expect(board.writeObjects([first, second]))

            let report = try ClipboardService(pasteboard: board).saveReport(slot: "proof")

            #expect(report.slot == "proof")
            #expect(report.itemCount == 2)
            #expect(report.types == [NSPasteboard.PasteboardType.string.rawValue, binary.rawValue])
            #expect(report.byteCount == 8)
            #expect(report.unreadableTypes == [lazyType.rawValue])
            withExtendedLifetime(provider) {}
        }
    }

    @Test
    func `a temporary paste write refuses before touching a clipboard it cannot fully read`() throws {
        try withOwnedClipboardBoards { board, _ in
            let provider = SilentPasteboardDataProvider()
            let lazyType = NSPasteboard.PasteboardType("com.example.lazy")
            let item = NSPasteboardItem()
            #expect(item.setString("visible", forType: .string))
            #expect(item.setDataProvider(provider, forTypes: [lazyType]))
            #expect(board.writeObjects([item]))
            let generation = board.changeCount

            #expect(throws: ClipboardTemporaryWriteError.self) {
                _ = try ClipboardService(pasteboard: board).prepareTemporaryWrite()
            }

            #expect(board.changeCount == generation)
            #expect(board.string(forType: .string) == "visible")
            withExtendedLifetime(provider) {}
        }
    }
}

/// Promises data for its types but never provides it, like a remote-desktop client that owns the clipboard.
final class SilentPasteboardDataProvider: NSObject, NSPasteboardItemDataProvider {
    func pasteboard(
        _ pasteboard: NSPasteboard?,
        item: NSPasteboardItem,
        provideDataForType type: NSPasteboard.PasteboardType) {}
}

@MainActor
func withOwnedClipboardBoards(
    slotName: String = "proof",
    _ operation: (NSPasteboard, NSPasteboard) throws -> Void) throws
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
    try operation(board, slot)
}
