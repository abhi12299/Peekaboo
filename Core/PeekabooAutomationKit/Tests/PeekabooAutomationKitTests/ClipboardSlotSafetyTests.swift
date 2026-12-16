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
extension ClipboardSlotSafetyTests {
    /// AppKit adds plain-text companions when rich text is written to a board, so the slot reads back more types
    /// than were saved. That is still a good save.
    @Test
    func `rich text that reads back with added companion types still saves`() throws {
        try withOwnedClipboardBoards { board, slot in
            let service = ClipboardService(pasteboard: board)
            let rtf = try NSAttributedString(string: "styled").data(
                from: NSRange(location: 0, length: 6),
                documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
            board.clearContents()
            let item = NSPasteboardItem()
            #expect(item.setData(rtf, forType: .rtf))
            #expect(board.writeObjects([item]))

            let report = try service.saveReport(slot: "proof")

            #expect(report.types.contains(NSPasteboard.PasteboardType.rtf.rawValue))
            #expect(slot.data(forType: .rtf) == rtf)
        }
    }
}

extension ClipboardSlotSafetyTests {
    @Test
    func `a save that does not read back keeps the previous slot`() throws {
        try withOwnedClipboardBoards { board, slot in
            let service = ClipboardService(pasteboard: board)
            _ = try service.set(ClipboardPayloadBuilder.textRequest(text: "previous"))
            try service.save(slot: "proof")
            _ = try service.set(ClipboardPayloadBuilder.textRequest(text: "new"))
            service.slotReadbackMatches = { _, _ in false }

            #expect(throws: ClipboardServiceError.self) {
                try service.save(slot: "proof")
            }

            #expect(slot.string(forType: .string) == "previous")
        }
    }

    /// Restore refuses a slot over the size limit, so save must refuse it too, before touching the slot;
    /// otherwise a save reports success whose restore then fails.
    @Test
    func `a save over the size limit fails and keeps the previous slot`() throws {
        try withOwnedClipboardBoards { board, slot in
            let service = ClipboardService(pasteboard: board, sizeLimit: 8)
            board.clearContents()
            board.setString("small", forType: .string)
            try service.save(slot: "proof")
            board.clearContents()
            board.setString("a screenshot-sized clipboard", forType: .string)

            #expect {
                try service.save(slot: "proof")
            } throws: { error in
                guard case ClipboardServiceError.sizeExceeded = error else { return false }
                return true
            }

            #expect(slot.string(forType: .string) == "small")
        }
    }

    @Test
    func `clear after keeps the slot when the restore cannot be confirmed`() throws {
        try withOwnedClipboardBoards { board, slot in
            let service = ClipboardService(pasteboard: board)
            _ = try service.set(ClipboardPayloadBuilder.textRequest(text: "saved"))
            try service.save(slot: "proof")
            service.afterRestoreWrite = {
                board.clearContents()
                board.setString("someone else", forType: .string)
            }

            #expect(throws: ClipboardServiceError.self) {
                _ = try service.restore(slot: "proof", clearAfter: true)
            }

            #expect(slot.string(forType: .string) == "saved")
        }
    }

    @Test
    func `clear after keeps a slot that was saved again during the restore`() throws {
        try withOwnedClipboardBoards { board, slot in
            let service = ClipboardService(pasteboard: board)
            _ = try service.set(ClipboardPayloadBuilder.textRequest(text: "saved"))
            try service.save(slot: "proof")
            service.afterRestoreWrite = {
                slot.clearContents()
                slot.setString("newer backup", forType: .string)
            }

            #expect(throws: ClipboardServiceError.self) {
                _ = try service.restore(slot: "proof", clearAfter: true)
            }

            #expect(slot.string(forType: .string) == "newer backup")
        }
    }
}

extension ClipboardSlotSafetyTests {
    /// Another process saved to the slot after our write; rolling back would erase its newer backup.
    @Test
    func `a failed save does not roll back over a newer save`() throws {
        try withOwnedClipboardBoards { board, slot in
            let service = ClipboardService(pasteboard: board)
            _ = try service.set(ClipboardPayloadBuilder.textRequest(text: "previous"))
            try service.save(slot: "proof")
            _ = try service.set(ClipboardPayloadBuilder.textRequest(text: "ours"))
            service.slotReadbackMatches = { _, _ in
                slot.clearContents()
                slot.setString("newer from another process", forType: .string)
                return false
            }

            #expect(throws: ClipboardServiceError.self) {
                try service.save(slot: "proof")
            }

            #expect(slot.string(forType: .string) == "newer from another process")
        }
    }
}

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
