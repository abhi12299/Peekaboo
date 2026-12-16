import AppKit
import CryptoKit
import Foundation
import PeekabooFoundation
import UniformTypeIdentifiers

/// Representation of a single pasteboard payload.
public struct ClipboardRepresentation: Sendable {
    public let utiIdentifier: String
    public let data: Data

    public init(utiIdentifier: String, data: Data) {
        self.utiIdentifier = utiIdentifier
        self.data = data
    }
}

/// Request to write multiple representations to the clipboard.
public struct ClipboardWriteRequest: Sendable {
    public var representations: [ClipboardRepresentation]
    public var alsoText: String?
    public var allowLarge: Bool

    public init(
        representations: [ClipboardRepresentation],
        alsoText: String? = nil,
        allowLarge: Bool = false)
    {
        self.representations = representations
        self.alsoText = alsoText
        self.allowLarge = allowLarge
    }
}

extension ClipboardWriteRequest {
    public static func textRepresentations(from data: Data) -> [ClipboardRepresentation] {
        [
            ClipboardRepresentation(utiIdentifier: UTType.plainText.identifier, data: data),
            ClipboardRepresentation(utiIdentifier: NSPasteboard.PasteboardType.string.rawValue, data: data),
        ]
    }
}

/// Result returned after reading the clipboard.
public struct ClipboardReadResult: Sendable {
    public let utiIdentifier: String
    public let data: Data
    public let textPreview: String?

    public init(utiIdentifier: String, data: Data, textPreview: String?) {
        self.utiIdentifier = utiIdentifier
        self.data = data
        self.textPreview = textPreview
    }
}

/// What a slot save captured, read back from the slot after the write.
public struct ClipboardSlotSaveReport: Sendable, Equatable {
    public let slot: String
    public let itemCount: Int
    /// Distinct types saved, in first-seen order.
    public let types: [String]
    public let byteCount: Int
    /// Types the clipboard declared but returned no data for. They were not saved.
    public let unreadableTypes: [String]

    public init(slot: String, itemCount: Int, types: [String], byteCount: Int, unreadableTypes: [String]) {
        self.slot = slot
        self.itemCount = itemCount
        self.types = types
        self.byteCount = byteCount
        self.unreadableTypes = unreadableTypes
    }
}

/// Possible errors thrown by the clipboard service.
public enum ClipboardServiceError: LocalizedError, Sendable {
    case empty
    case sizeExceeded(current: Int, limit: Int)
    case slotNotFound(String)
    case writeFailed(String)
    case unreadableTypes([String])

    public var errorDescription: String? {
        switch self {
        case .empty:
            "Clipboard is empty."
        case let .sizeExceeded(current, limit):
            "Clipboard write blocked: size \(current) bytes exceeds \(limit) bytes. Use allowLarge to override."
        case let .slotNotFound(slot):
            "Clipboard slot '\(slot)' not found."
        case let .writeFailed(reason):
            "Failed to write to clipboard: \(reason)"
        case let .unreadableTypes(types):
            "Clipboard types could not be read: \(types.joined(separator: ", ")). Nothing was saved."
        }
    }
}

/// Protocol describing clipboard operations.
@MainActor
public protocol ClipboardServiceProtocol: Sendable {
    func get(prefer uti: UTType?) throws -> ClipboardReadResult?
    func set(_ request: ClipboardWriteRequest) throws -> ClipboardReadResult
    func clear()
    func save(slot: String) throws
    func restore(slot: String) throws -> ClipboardReadResult
}

/// Additive capability for clipboard mutations that retain canonical action semantics.
@MainActor
public protocol ClipboardServiceActionResultProviding: ClipboardServiceProtocol {
    func setActionResult(_ request: ClipboardWriteRequest) throws -> DesktopActionResult<ClipboardReadResult>
    func clearActionResult() throws -> DesktopActionResult<Void>
    func restoreActionResult(slot: String) throws -> DesktopActionResult<ClipboardReadResult>
}

/// Additive capability: slot saves that report what they captured, and restores that can keep the slot.
@MainActor
public protocol ClipboardSlotReporting: ClipboardServiceProtocol {
    func saveReport(slot: String, allowPrompt: Bool) throws -> ClipboardSlotSaveReport
    func restoreActionResult(slot: String, clearAfter: Bool) throws -> DesktopActionResult<ClipboardReadResult>
}

/// Shared clipboard mutation policy used by services and result consumers.
public enum ClipboardMutationResultSemantics {
    public static let delivery = DesktopActionOutcome.Delivery(
        mechanism: .clipboardTransaction,
        mode: .foreground)

    public static func requireSuccessfulOutcome(
        _ outcome: DesktopActionOutcome?,
        operation: String) throws -> DesktopActionOutcome
    {
        guard let outcome else {
            throw DesktopActionFailure.indeterminate(
                delivery: self.delivery,
                evidence: .completionUnknown,
                message: "\(operation) returned without a canonical clipboard outcome.",
                hint: "Inspect the clipboard before retrying; replaying may overwrite newer contents.")
        }
        return try UIAutomationActionResultSemantics.requireAcceptedOutcome(
            outcome,
            policy: .confirmedOrDispatched(requiring: self.delivery.mode),
            operation: operation,
            missingOutcomeMessage: "\(operation) returned without a canonical clipboard outcome.",
            rejectedOutcomeMessage: "\(operation) did not return a successful clipboard outcome.",
            missingOutcomeHint: "Inspect the clipboard before retrying; replaying may overwrite newer contents.")
    }

    public static func postWriteFailure(_ error: any Error, operation: String) -> DesktopActionFailure {
        .indeterminate(
            delivery: self.delivery,
            evidence: .completionUnknown,
            message: "\(operation) may have changed the clipboard, but post-write processing failed.",
            hint: "Inspect the clipboard before retrying; replaying may overwrite newer contents.",
            causeDescription: error.localizedDescription)
    }
}

extension ClipboardServiceProtocol {
    public func setResult(_ request: ClipboardWriteRequest) throws -> DesktopActionResult<ClipboardReadResult> {
        if let provider = self as? any ClipboardServiceActionResultProviding {
            return try provider.setActionResult(request)
        }
        guard !request.representations.isEmpty else {
            throw ClipboardMutationResultOwner.preDispatchFailure(
                ClipboardServiceError.writeFailed("No representations provided."),
                operation: "Clipboard set")
        }
        return try ClipboardMutationResultOwner.performLegacy(
            operation: "Clipboard set",
            mutation: { try self.set(request) })
    }

    public func clearResult() throws -> DesktopActionResult<Void> {
        if let provider = self as? any ClipboardServiceActionResultProviding {
            return try provider.clearActionResult()
        }
        self.clear()
        return DesktopActionResult(
            outcome: .dispatchedUnverified(
                delivery: ClipboardMutationResultSemantics.delivery,
                evidence: .deliveryAccepted))
    }

    public func restoreResult(slot: String) throws -> DesktopActionResult<ClipboardReadResult> {
        if let provider = self as? any ClipboardServiceActionResultProviding {
            return try provider.restoreActionResult(slot: slot)
        }
        guard !slot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ClipboardMutationResultOwner.preDispatchFailure(
                ClipboardServiceError.slotNotFound(slot),
                operation: "Clipboard restore")
        }
        return try ClipboardMutationResultOwner.performLegacy(
            operation: "Clipboard restore",
            mutation: { try self.restore(slot: slot) })
    }
}

private enum ClipboardMutationResultOwner {
    static func perform<Payload: Sendable>(
        operation: String,
        mutation: (inout Bool) throws -> Payload,
        verify: (Payload) throws -> Bool) throws -> DesktopActionResult<Payload>
    {
        var didDispatch = false
        do {
            let payload = try mutation(&didDispatch)
            guard didDispatch else {
                throw DesktopActionFailure.indeterminate(
                    delivery: ClipboardMutationResultSemantics.delivery,
                    evidence: .completionUnknown,
                    message: "\(operation) completed without recording clipboard dispatch.",
                    hint: "Inspect the clipboard before retrying; replaying may overwrite newer contents.")
            }
            let outcome: DesktopActionOutcome = try verify(payload)
                ? .confirmedChange(
                    delivery: ClipboardMutationResultSemantics.delivery)
                : .dispatchedUnverified(
                    delivery: ClipboardMutationResultSemantics.delivery,
                    evidence: .deliveryAccepted)
            return DesktopActionResult(payload: payload, outcome: outcome)
        } catch let failure as DesktopActionFailure {
            throw failure
        } catch {
            if didDispatch {
                throw ClipboardMutationResultSemantics.postWriteFailure(error, operation: operation)
            }
            throw self.preDispatchFailure(error, operation: operation)
        }
    }

    static func performLegacy<Payload: Sendable>(
        operation: String,
        mutation: () throws -> Payload) throws -> DesktopActionResult<Payload>
    {
        do {
            let payload = try mutation()
            return DesktopActionResult(
                payload: payload,
                outcome: .dispatchedUnverified(
                    delivery: ClipboardMutationResultSemantics.delivery,
                    evidence: .deliveryAccepted))
        } catch let failure as DesktopActionFailure {
            throw failure
        } catch let error as ClipboardServiceError {
            switch error {
            case .empty, .sizeExceeded, .slotNotFound, .unreadableTypes:
                throw self.preDispatchFailure(error, operation: operation)
            case .writeFailed:
                throw ClipboardMutationResultSemantics.postWriteFailure(error, operation: operation)
            }
        } catch {
            throw ClipboardMutationResultSemantics.postWriteFailure(error, operation: operation)
        }
    }

    static func preDispatchFailure(_ error: any Error, operation: String) -> DesktopActionFailure {
        .preDispatchRefusal(
            reason: .invalidRequest,
            message: "\(operation) was refused before dispatch.",
            hint: "Correct the clipboard request before retrying.",
            causeDescription: error.localizedDescription)
    }
}

/// Default implementation backed by NSPasteboard.
@MainActor
public final class ClipboardService: ClipboardServiceActionResultProviding, ClipboardTemporaryWriteProviding,
                                     ClipboardReadAccessProviding, ClipboardSlotReporting
{
    private let pasteboard: NSPasteboard
    private let sizeLimit: Int
    /// Test seams: how a slot's readback is compared, and a hook after a restore writes the clipboard.
    var slotReadbackMatches: ([[ClipboardRepresentation]], [[ClipboardRepresentation]]) -> Bool =
        ClipboardService.containsAllItems
    var afterRestoreWrite: (() -> Void)?
    private let readAccessStatusReader: @MainActor (NSPasteboard) -> ClipboardReadAccessStatus

    public convenience init(
        pasteboard: NSPasteboard = .general,
        sizeLimit: Int = ClipboardPayloadBuilder.defaultSizeLimit)
    {
        self.init(pasteboard: pasteboard, sizeLimit: sizeLimit, readAccessStatusReader: Self.nativeReadAccessStatus)
    }

    init(
        pasteboard: NSPasteboard,
        sizeLimit: Int = ClipboardPayloadBuilder.defaultSizeLimit,
        readAccessStatusReader: @escaping @MainActor (NSPasteboard) -> ClipboardReadAccessStatus)
    {
        self.pasteboard = pasteboard
        self.sizeLimit = sizeLimit
        self.readAccessStatusReader = readAccessStatusReader
    }

    public func readAccessStatus() -> ClipboardReadAccessStatus {
        self.readAccessStatusReader(self.pasteboard)
    }

    private static func nativeReadAccessStatus(_ pasteboard: NSPasteboard) -> ClipboardReadAccessStatus {
        guard pasteboard.name == .general else { return .init(policy: .notRequired) }
        guard #available(macOS 15.4, *) else { return .init(policy: .unavailableOnOS) }
        return self.readAccessStatus(pasteboardName: pasteboard.name, accessBehavior: pasteboard.accessBehavior)
    }

    @available(macOS 15.4, *)
    static func readAccessStatus(
        pasteboardName: NSPasteboard.Name,
        accessBehavior: NSPasteboard.AccessBehavior) -> ClipboardReadAccessStatus
    {
        guard pasteboardName == .general else { return .init(policy: .notRequired) }
        let policy: ClipboardReadAccessStatus.Policy = switch accessBehavior {
        case .default: .systemDefault
        case .ask: .ask
        case .alwaysAllow: .alwaysAllow
        case .alwaysDeny: .alwaysDeny
        @unknown default: .unknown
        }
        return .init(policy: policy)
    }

    public func prepareTemporaryWrite() throws -> any ClipboardTemporaryWriteTransaction {
        try Self.requireSilentReadAccess(self.readAccessStatus())
        let originalChangeCount = self.pasteboard.changeCount
        let items = try self.temporarySnapshotItems()
        guard self.pasteboard.changeCount == originalChangeCount else {
            throw ClipboardTemporaryWriteError.snapshotChanged
        }
        return OwnedClipboardTemporaryWriteTransaction(
            priorClipboardPresent: !items.isEmpty,
            originalChangeCount: originalChangeCount,
            isGeneralPasteboard: self.pasteboard.name == .general,
            access: ClipboardTemporaryWriteAccess(
                changeCount: { self.pasteboard.changeCount },
                write: { request, expectedChangeCount, didClaim in
                    var didDispatch = false
                    return try self.set(
                        request,
                        didDispatch: &didDispatch,
                        expectedChangeCount: expectedChangeCount,
                        didClaim: didClaim)
                },
                restore: { expectedChangeCount in
                    try self.restoreTemporaryItems(
                        items,
                        expectedChangeCount: expectedChangeCount)
                }))
    }

    static func requireSilentReadAccess(_ access: ClipboardReadAccessStatus) throws {
        guard access.readAdmitted else {
            throw DesktopActionFailure.preDispatchRefusal(
                reason: .permissionDenied,
                message: "Programmatic clipboard reads require silently allowed access.",
                hint: "No clipboard contents were read. Check clipboard status and arrange permission outside " +
                    "automation. The manual CLI --allow-prompt option requires intentional human consent.")
        }
    }

    private func temporarySnapshotItems() throws -> [[ClipboardRepresentation]] {
        guard let items = self.pasteboard.pasteboardItems else {
            throw ClipboardTemporaryWriteError.snapshotUnavailable
        }
        guard !items.isEmpty else {
            guard let types = self.pasteboard.types, types.isEmpty else {
                throw ClipboardTemporaryWriteError.snapshotUnavailable
            }
            return []
        }
        return try items.map { item in
            guard !item.types.isEmpty else {
                throw ClipboardTemporaryWriteError.snapshotUnavailable
            }
            return try item.types.map { type in
                guard let data = item.data(forType: type) else {
                    throw ClipboardTemporaryWriteError.snapshotUnavailable
                }
                return ClipboardRepresentation(utiIdentifier: type.rawValue, data: data)
            }
        }
    }

    private func restoreTemporaryItems(
        _ snapshot: [[ClipboardRepresentation]],
        expectedChangeCount: Int) throws -> ClipboardReadResult?
    {
        let items = try snapshot.map { representations in
            let item = NSPasteboardItem()
            for representation in representations {
                guard item.setData(
                    representation.data,
                    forType: NSPasteboard.PasteboardType(representation.utiIdentifier))
                else {
                    throw ClipboardServiceError.writeFailed("Unable to prepare a prior clipboard representation")
                }
            }
            return item
        }
        try self.requireTemporaryOwnership(expectedChangeCount)
        let restoredChangeCount = self.pasteboard.clearContents()
        try self.requireTemporaryOwnership(restoredChangeCount)
        guard !items.isEmpty else { return nil }
        guard self.pasteboard.writeObjects(items) else {
            try self.requireTemporaryOwnership(restoredChangeCount)
            throw ClipboardServiceError.writeFailed("Unable to restore the prior clipboard items")
        }
        try self.requireTemporaryOwnership(restoredChangeCount)
        return Self.writeResult(for: ClipboardWriteRequest(representations: snapshot[0]))
    }

    private func requireTemporaryOwnership(_ expectedChangeCount: Int?) throws {
        if let expectedChangeCount, self.pasteboard.changeCount != expectedChangeCount {
            throw ClipboardTemporaryWriteError.ownershipChanged
        }
    }

    // MARK: - Slot storage (cross-process)

    private func slotPasteboardName(for slot: String) -> NSPasteboard.Name {
        let sanitizedSlot = slot
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .unicodeScalars
            .map { scalar -> String in
                let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
                return allowed.contains(scalar) ? String(Character(scalar)) : "_"
            }
            .joined()

        return NSPasteboard.Name("\(self.pasteboard.name.rawValue).boo.peekaboo.clipboard.slot.\(sanitizedSlot)")
    }

    // MARK: - Public API

    public func get(prefer uti: UTType?) throws -> ClipboardReadResult? {
        try self.get(prefer: uti, allowPrompt: false)
    }

    public func get(prefer uti: UTType?, allowPrompt: Bool) throws -> ClipboardReadResult? {
        if !allowPrompt {
            try Self.requireSilentReadAccess(self.readAccessStatus())
        }
        guard let types = self.pasteboard.types, !types.isEmpty else { return nil }

        let targetType: NSPasteboard.PasteboardType = if let uti,
                                                         let preferred = types
                                                            .first(where: { $0.rawValue == uti.identifier })
        {
            preferred
        } else if let stringType = types.first(where: { $0 == .string || $0 == .init("public.utf8-plain-text") }) {
            stringType
        } else {
            types[0]
        }

        let data: Data?
        var textPreview: String?

        if targetType == .string, let string = self.pasteboard.string(forType: .string) {
            let normalized = string.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(
                of: "\r",
                with: "\n")
            data = normalized.data(using: .utf8)
            textPreview = Self.makePreview(normalized)
        } else {
            data = self.pasteboard.data(forType: targetType)
            if let data, let string = String(data: data, encoding: .utf8) {
                textPreview = Self.makePreview(string)
            }
        }

        guard let data else { return nil }

        return ClipboardReadResult(
            utiIdentifier: targetType.rawValue,
            data: data,
            textPreview: textPreview)
    }

    public func set(_ request: ClipboardWriteRequest) throws -> ClipboardReadResult {
        var didDispatch = false
        return try self.set(request, didDispatch: &didDispatch)
    }

    public func setActionResult(_ request: ClipboardWriteRequest) throws -> DesktopActionResult<ClipboardReadResult> {
        try ClipboardMutationResultOwner.perform(
            operation: "Clipboard set",
            mutation: { didDispatch in
                try self.set(request, didDispatch: &didDispatch)
            },
            verify: { _ in self.matches(request: request) })
    }

    private func set(
        _ request: ClipboardWriteRequest,
        didDispatch: inout Bool,
        expectedChangeCount: Int? = nil,
        didClaim: (Int) -> Void = { _ in }) throws -> ClipboardReadResult
    {
        guard !request.representations.isEmpty else {
            throw ClipboardServiceError.writeFailed("No representations provided.")
        }

        let totalSize = request.representations.reduce(0) { $0 + $1.data.count } +
            (request.alsoText?.utf8.count ?? 0)
        if !request.allowLarge, totalSize > self.sizeLimit {
            throw ClipboardServiceError.sizeExceeded(current: totalSize, limit: self.sizeLimit)
        }

        var types = request.representations.map { NSPasteboard.PasteboardType($0.utiIdentifier) }
        let includesTextType = request.representations.contains(where: Self.isPlainTextRepresentation)
        if request.alsoText != nil || includesTextType {
            if !types.contains(.string) {
                types.append(.string)
            }
        }
        try self.requireTemporaryOwnership(expectedChangeCount)
        let declaredChangeCount = self.pasteboard.declareTypes(types, owner: nil)
        didDispatch = true
        didClaim(declaredChangeCount)
        let ownedChangeCount = expectedChangeCount == nil ? nil : declaredChangeCount

        for representation in request.representations {
            try self.requireTemporaryOwnership(ownedChangeCount)
            let pbType = NSPasteboard.PasteboardType(representation.utiIdentifier)
            guard self.pasteboard.setData(representation.data, forType: pbType) else {
                try self.requireTemporaryOwnership(ownedChangeCount)
                throw ClipboardServiceError.writeFailed("Unable to set type \(representation.utiIdentifier)")
            }
        }

        try self.requireTemporaryOwnership(ownedChangeCount)
        if let alsoText = request.alsoText {
            let written = self.pasteboard.setString(alsoText, forType: .string)
            if ownedChangeCount != nil, !written {
                try self.requireTemporaryOwnership(ownedChangeCount)
                throw ClipboardServiceError.writeFailed("Unable to set the text companion")
            }
        } else if let representation = request.representations.first(where: Self.isPlainTextRepresentation),
                  let fallbackText = String(data: representation.data, encoding: .utf8)
        {
            let written = self.pasteboard.setString(fallbackText, forType: .string)
            if ownedChangeCount != nil, !written {
                try self.requireTemporaryOwnership(ownedChangeCount)
                throw ClipboardServiceError.writeFailed("Unable to set the plain-text companion")
            }
        }
        try self.requireTemporaryOwnership(ownedChangeCount)

        return Self.writeResult(for: request)
    }

    private static func writeResult(for request: ClipboardWriteRequest) -> ClipboardReadResult {
        let primary = request.representations.first!
        let preview: String? = if let text = request.alsoText {
            Self.makePreview(text)
        } else if Self.isPlainTextRepresentation(primary),
                  let string = String(data: primary.data, encoding: .utf8)
        {
            Self.makePreview(string)
        } else {
            nil
        }

        return ClipboardReadResult(
            utiIdentifier: primary.utiIdentifier,
            data: primary.data,
            textPreview: preview)
    }

    public func clear() {
        self.pasteboard.clearContents()
    }

    public func clearActionResult() throws -> DesktopActionResult<Void> {
        try ClipboardMutationResultOwner.perform(
            operation: "Clipboard clear",
            mutation: { didDispatch in
                self.pasteboard.clearContents()
                didDispatch = true
            },
            verify: { _ in self.readAccessStatus().readAdmitted && self.pasteboard.types?.isEmpty != false })
    }

    public func save(slot: String) throws {
        try self.save(slot: slot, allowPrompt: false)
    }

    public func save(slot: String, allowPrompt: Bool) throws {
        _ = try self.saveReport(slot: slot, allowPrompt: allowPrompt)
    }

    /// Saves the clipboard to a named slot, reads the slot back, and reports what it holds.
    ///
    /// Throws, and leaves the slot as it was, when the clipboard is empty or when it declares types but none
    /// of them can be read. Types that could not be read next to readable ones are listed in the report.
    public func saveReport(slot: String, allowPrompt: Bool = false) throws -> ClipboardSlotSaveReport {
        let trimmedSlot = slot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSlot.isEmpty else {
            throw ClipboardServiceError.writeFailed("Slot name must not be empty.")
        }

        if !allowPrompt {
            try Self.requireSilentReadAccess(self.readAccessStatus())
        }
        let capture = self.capture(from: self.pasteboard)
        let items = capture.items
        if items.isEmpty, !capture.unreadableTypes.isEmpty {
            // The clipboard holds data that cannot be read (for example promised by a remote-desktop client).
            // Saving nothing would lose it silently, so leave the slot as it was.
            throw ClipboardServiceError.unreadableTypes(capture.unreadableTypes)
        }
        guard !items.isEmpty else {
            // Nothing to save; keep whatever the slot already holds.
            throw ClipboardServiceError.empty
        }
        // Restore refuses a slot over the size limit, so a save that restore could not undo fails here, before
        // the slot is touched.
        let totalSize = items.flatMap(\.self).reduce(0) { $0 + $1.data.count }
        guard totalSize <= self.sizeLimit else {
            throw ClipboardServiceError.sizeExceeded(current: totalSize, limit: self.sizeLimit)
        }
        let objects = try Self.pasteboardItems(from: items)
        let slotName = self.slotPasteboardName(for: trimmedSlot)
        let slotPasteboard = NSPasteboard(name: slotName)
        let saved = try ClipboardSlotLock.withLock(slotName.rawValue) {
            let previous = self.capture(from: slotPasteboard).items
            // The generation clearContents returns is this save's claim on the slot; any later change is
            // another writer's.
            let ownGeneration = slotPasteboard.clearContents()
            let written = slotPasteboard.writeObjects(objects)
            let saved = written ? self.capture(from: slotPasteboard).items : []
            guard written, self.slotReadbackMatches(saved, items) else {
                throw self.rollBack(
                    slotPasteboard,
                    to: previous,
                    ifStillAt: ownGeneration,
                    slot: trimmedSlot)
            }
            return saved
        }
        var types: [String] = []
        for representation in saved.flatMap(\.self) where !types.contains(representation.utiIdentifier) {
            types.append(representation.utiIdentifier)
        }
        return ClipboardSlotSaveReport(
            slot: trimmedSlot,
            itemCount: saved.count,
            types: types,
            byteCount: saved.flatMap(\.self).reduce(0) { $0 + $1.data.count },
            unreadableTypes: capture.unreadableTypes)
    }

    /// Puts the previous backup back after a failed save, so it never costs the user the slot they had. Only
    /// while the slot still holds this save's write: a newer save from another process is left alone.
    private func rollBack(
        _ slotPasteboard: NSPasteboard,
        to previous: [[ClipboardRepresentation]],
        ifStillAt ownGeneration: Int,
        slot: String) -> ClipboardServiceError
    {
        guard slotPasteboard.changeCount == ownGeneration else {
            return .writeFailed("Slot \(slot) did not read back what was saved, and another save replaced it since.")
        }
        slotPasteboard.clearContents()
        var restored = previous.isEmpty
        if !previous.isEmpty, let objects = try? Self.pasteboardItems(from: previous),
           slotPasteboard.writeObjects(objects)
        {
            restored = Self.containsAllItems(self.capture(from: slotPasteboard).items, previous)
        }
        return .writeFailed(restored
            ? "Slot \(slot) did not read back what was saved; its previous contents were kept."
            : "Slot \(slot) did not read back what was saved, and its previous contents could not be put back.")
    }

    /// Every saved representation reads back with the same data. AppKit may add companion types (plain text
    /// next to rich text), so extra types on the slot are fine.
    nonisolated static func containsAllItems(
        _ lhs: [[ClipboardRepresentation]],
        _ rhs: [[ClipboardRepresentation]]) -> Bool
    {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { left, right in
            right.allSatisfy { expected in
                left.contains { $0.utiIdentifier == expected.utiIdentifier && $0.data == expected.data }
            }
        }
    }

    /// Restores a saved slot. The slot is kept, so it can be restored again, unless `clearAfter` is true.
    public func restore(slot: String) throws -> ClipboardReadResult {
        try self.restore(slot: slot, clearAfter: false)
    }

    public func restore(slot: String, clearAfter: Bool) throws -> ClipboardReadResult {
        var didDispatch = false
        var restoredItems: [[ClipboardRepresentation]] = []
        return try self.restore(
            slot: slot,
            clearAfter: clearAfter,
            didDispatch: &didDispatch,
            restoredItems: &restoredItems)
    }

    public func restoreActionResult(slot: String) throws -> DesktopActionResult<ClipboardReadResult> {
        try self.restoreActionResult(slot: slot, clearAfter: false)
    }

    public func restoreActionResult(
        slot: String,
        clearAfter: Bool) throws -> DesktopActionResult<ClipboardReadResult>
    {
        var restoredItems: [[ClipboardRepresentation]] = []
        return try ClipboardMutationResultOwner.perform(
            operation: "Clipboard restore",
            mutation: { didDispatch in
                try self.restore(
                    slot: slot,
                    clearAfter: clearAfter,
                    didDispatch: &didDispatch,
                    restoredItems: &restoredItems)
            },
            verify: { _ in self.matches(items: restoredItems) })
    }

    private func restore(
        slot: String,
        clearAfter: Bool,
        didDispatch: inout Bool,
        restoredItems: inout [[ClipboardRepresentation]]) throws -> ClipboardReadResult
    {
        let trimmedSlot = slot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSlot.isEmpty else {
            throw ClipboardServiceError.slotNotFound(slot)
        }

        let slotPasteboard = NSPasteboard(name: self.slotPasteboardName(for: trimmedSlot))
        let slotGeneration = slotPasteboard.changeCount
        // Slot boards are named, not General; native clipboard read admission is not required.
        let items = self.snapshotItems(from: slotPasteboard)
        guard !items.isEmpty else { throw ClipboardServiceError.slotNotFound(trimmedSlot) }
        let totalSize = items.flatMap(\.self).reduce(0) { $0 + $1.data.count }
        guard totalSize <= self.sizeLimit else {
            throw ClipboardServiceError.sizeExceeded(current: totalSize, limit: self.sizeLimit)
        }
        restoredItems = items.map(Self.withPlainTextCompanion)
        let objects = try Self.pasteboardItems(from: restoredItems)
        self.pasteboard.clearContents()
        didDispatch = true
        guard self.pasteboard.writeObjects(objects) else {
            throw ClipboardServiceError.writeFailed("Unable to restore saved clipboard items")
        }
        self.afterRestoreWrite?()
        if clearAfter {
            // Clear only when the clipboard now holds the slot's contents and nobody saved to the slot since it
            // was read; otherwise keep the backup. The generation is checked last, under the slot lock that
            // save also takes, so a save during the clipboard read-back is never erased.
            let confirmed = self.matches(items: restoredItems)
            let cleared = try confirmed && ClipboardSlotLock.withLock(slotPasteboard.name.rawValue) {
                guard slotPasteboard.changeCount == slotGeneration else { return false }
                slotPasteboard.clearContents()
                return true
            }
            guard cleared else {
                throw ClipboardServiceError.writeFailed(
                    "The clipboard was restored but could not be confirmed, so slot \(trimmedSlot) was kept.")
            }
        }
        return Self.writeResult(for: ClipboardWriteRequest(representations: items[0]))
    }

    // MARK: - Helpers

    private static func withPlainTextCompanion(_ representations: [ClipboardRepresentation])
    -> [ClipboardRepresentation] {
        guard !representations.contains(where: { $0.utiIdentifier == NSPasteboard.PasteboardType.string.rawValue }),
              let plain = representations.first(where: isPlainTextRepresentation),
              let text = String(data: plain.data, encoding: .utf8)
        else { return representations }
        return representations + [ClipboardRepresentation(
            utiIdentifier: NSPasteboard.PasteboardType.string.rawValue,
            data: Data(text.utf8))]
    }

    struct ClipboardCapture {
        var items: [[ClipboardRepresentation]]
        /// Types the board declared but returned no data for, in first-seen order.
        var unreadableTypes: [String]
    }

    func capture(from pasteboard: NSPasteboard) -> ClipboardCapture {
        var unreadable: [String] = []
        func note(_ type: NSPasteboard.PasteboardType) {
            if !unreadable.contains(type.rawValue) { unreadable.append(type.rawValue) }
        }
        let items = (pasteboard.pasteboardItems ?? []).compactMap { item -> [ClipboardRepresentation]? in
            let representations = item.types.compactMap { type -> ClipboardRepresentation? in
                guard let data = item.data(forType: type) else {
                    note(type)
                    return nil
                }
                return ClipboardRepresentation(utiIdentifier: type.rawValue, data: data)
            }
            return representations.isEmpty ? nil : representations
        }
        if !items.isEmpty {
            return ClipboardCapture(items: items, unreadableTypes: unreadable)
        }
        // The item-level read found nothing; report only what the board-level read below cannot read either.
        unreadable.removeAll()
        let representations = (pasteboard.types ?? []).compactMap { type -> ClipboardRepresentation? in
            guard let data = pasteboard.data(forType: type) else {
                note(type)
                return nil
            }
            return ClipboardRepresentation(utiIdentifier: type.rawValue, data: data)
        }
        return ClipboardCapture(items: representations.isEmpty ? [] : [representations], unreadableTypes: unreadable)
    }

    private func snapshotItems(from pasteboard: NSPasteboard) -> [[ClipboardRepresentation]] {
        self.capture(from: pasteboard).items
    }

    private static func pasteboardItems(from items: [[ClipboardRepresentation]]) throws -> [NSPasteboardItem] {
        try items.map { representations in
            let item = NSPasteboardItem()
            for representation in representations {
                guard item.setData(representation.data, forType: .init(representation.utiIdentifier)) else {
                    throw ClipboardServiceError.writeFailed("Unable to prepare a saved clipboard representation")
                }
            }
            return item
        }
    }

    private func matches(items: [[ClipboardRepresentation]]) -> Bool {
        guard self.readAccessStatus().readAdmitted else { return false }
        let current = self.snapshotItems(from: self.pasteboard)
        guard current.count == items.count else { return false }
        return zip(current, items).allSatisfy { actual, expected in
            actual.count == expected.count && expected.allSatisfy { representation in
                actual.contains { candidate in
                    candidate.utiIdentifier == representation.utiIdentifier &&
                        Self.normalizedData(candidate.data, for: candidate.utiIdentifier) ==
                        Self.normalizedData(representation.data, for: representation.utiIdentifier)
                }
            }
        }
    }

    private static func isPlainTextRepresentation(_ representation: ClipboardRepresentation) -> Bool {
        representation.utiIdentifier == UTType.plainText.identifier ||
            representation.utiIdentifier == UTType.utf8PlainText.identifier
    }

    private func matches(request: ClipboardWriteRequest) -> Bool {
        self.matches(representations: request.representations, alsoText: request.alsoText)
    }

    private func matches(representations: [ClipboardRepresentation], alsoText: String?) -> Bool {
        // A completed write is still dispatched when optional readback would require a prompt.
        guard self.readAccessStatus().readAdmitted else { return false }
        for representation in representations {
            let type = NSPasteboard.PasteboardType(representation.utiIdentifier)
            guard let actual = self.pasteboard.data(forType: type),
                  Self.normalizedData(actual, for: representation.utiIdentifier) ==
                  Self.normalizedData(representation.data, for: representation.utiIdentifier)
            else {
                return false
            }
        }
        if let alsoText {
            guard let actual = self.pasteboard.string(forType: .string),
                  Self.normalizedText(actual) == Self.normalizedText(alsoText)
            else {
                return false
            }
        }
        return true
    }

    private static func normalizedData(_ data: Data, for utiIdentifier: String) -> Data {
        guard [UTType.plainText.identifier, UTType.utf8PlainText.identifier].contains(utiIdentifier),
              let text = String(data: data, encoding: .utf8)
        else {
            return data
        }
        return Data(self.normalizedText(text).utf8)
    }

    private static func normalizedText(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private static func makePreview(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let max = 80
        guard trimmed.count > max else { return trimmed }
        let head = trimmed.prefix(max)
        return "\(head)…"
    }
}

/// Serializes changes to one clipboard slot across Peekaboo processes (several MCP servers can share a slot).
/// A change never runs unlocked: if the lock cannot be taken, the change is refused.
enum ClipboardSlotLock {
    /// A bounded ASCII file name: a SHA-256 digest of the full slot board name.
    static func lockPath(for slotName: String) -> String {
        let digest = SHA256.hash(data: Data(slotName.utf8)).map { String(format: "%02x", $0) }.joined()
        let directory = NSTemporaryDirectory()
        return (directory.hasSuffix("/") ? directory : directory + "/") + "peekaboo-clipboard-slot-\(digest).lock"
    }

    static func withLock<T>(_ slotName: String, path: String? = nil, _ body: () throws -> T) throws -> T {
        let fd = open(path ?? self.lockPath(for: slotName), O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw ClipboardServiceError.writeFailed("Could not lock clipboard slot storage; the slot was not changed.")
        }
        defer { close(fd) }
        var locked = flock(fd, LOCK_EX)
        while locked != 0, errno == EINTR {
            locked = flock(fd, LOCK_EX)
        }
        guard locked == 0 else {
            throw ClipboardServiceError.writeFailed("Could not lock clipboard slot storage; the slot was not changed.")
        }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }
}
