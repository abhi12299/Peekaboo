import CoreGraphics
import Foundation
import ImageIO
import MCP
import PeekabooAutomation
import PeekabooFoundation
import TachikomaMCP
import UniformTypeIdentifiers

/// A screen region named by an MCP argument, in global display points: `x,y,width,height`.
enum MCPRegionArgument {
    static func parse(_ raw: String?, name: String = "roi") throws -> CGRect? {
        guard let raw else { return nil }
        let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
            .map { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        guard parts.count == 4, let x = parts[0], let y = parts[1], let width = parts[2], let height = parts[3],
              [x, y, width, height].allSatisfy(\.isFinite), width > 0, height > 0, width * height <= 4_000_000,
              // Display coordinates stay well inside this; it also keeps every later Int conversion safe.
              [x, y, x + width, y + height].allSatisfy({ abs($0) <= 100_000 })
        else {
            throw MCPRegionArgumentError(
                message: "\(name) must be x,y,width,height in global display points with a positive size.")
        }
        return CGRect(x: x, y: y, width: width, height: height)
    }
}

struct MCPRegionArgumentError: Swift.Error, LocalizedError {
    let message: String
    var errorDescription: String? {
        self.message
    }
}

/// Captures small screen regions for cheap visible-change checks and OCR. Never sends input.
@MainActor
struct MCPScreenRegionProbe {
    /// Test seam: replaces the system OCR for one task.
    @TaskLocal static var ocrRecognizer: (any OCRRecognizing)?

    /// Test seam: the display frames (global points, top-left origin) for one task.
    @TaskLocal nonisolated static var displayFramesOverride: [CGRect]?

    /// Active display frames in global display points with a top-left origin, the space captures use.
    nonisolated static func displayFrames() -> [CGRect] {
        if let displayFramesOverride { return displayFramesOverride }
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return [] }
        return displays.prefix(Int(count)).map(CGDisplayBounds)
    }

    /// The part of `rect` on the display that holds most of it. A capture must lie on one display, so a check
    /// near a display edge reads what is visible instead of failing. nil when no part is on a display; `rect`
    /// unchanged when no display is known.
    nonisolated static func clippedToDisplay(_ rect: CGRect) -> CGRect? {
        let displays = Self.displayFrames()
        guard !displays.isEmpty else { return rect }
        return displays.map { rect.intersection($0) }
            .filter { !$0.isNull && !$0.isEmpty }
            .max { $0.width * $0.height < $1.width * $1.height }
    }

    let screenCapture: any ScreenCaptureServiceProtocol
    /// Time for the receiver to redraw after an action, before the "after" capture.
    var settle: Duration = .milliseconds(250)

    func capture(_ rect: CGRect) async throws -> Data {
        try await self.screenCapture.captureArea(rect, visualizerMode: .none, scale: .native).imageData
    }

    /// OCR lines of the region in reading order (top to bottom, then left to right).
    func lines(_ rect: CGRect) async throws -> [String] {
        let data = try await self.capture(rect)
        let recognizer = Self.ocrRecognizer ?? OCRService()
        let result = try await recognizer.recognizeText(in: data, timeoutSeconds: OCRService.defaultTimeoutSeconds)
        return Self.readingOrder(result.observations)
    }

    /// OCR text of the region, lines joined by newlines in reading order.
    func text(_ rect: CGRect) async throws -> String {
        try await self.lines(rect).joined(separator: "\n")
    }

    /// Vision boxes are normalized with the origin at the bottom left. Boxes are grouped into rows (a box whose
    /// middle lies within half a line height of the row's first box joins it), rows go top to bottom, and each
    /// row reads left to right. Both sorts use plain keys, so the order is well defined.
    nonisolated static func readingOrder(_ observations: [OCRTextObservation]) -> [String] {
        let byHeight = observations.sorted { $0.boundingBox.midY > $1.boundingBox.midY }
        var rows: [[OCRTextObservation]] = []
        for observation in byHeight {
            if let first = rows.last?.first,
               abs(first.boundingBox.midY - observation.boundingBox.midY) <=
               max(first.boundingBox.height, observation.boundingBox.height) / 2
            {
                rows[rows.count - 1].append(observation)
            } else {
                rows.append([observation])
            }
        }
        return rows.flatMap { row in row.sorted { $0.boundingBox.minX < $1.boundingBox.minX }.map(\.text) }
    }

    /// A capture of the exact window (never what covers it), decoded.
    func windowImage(_ windowID: CGWindowID, scale: CaptureScalePreference = .native) async throws -> CGImage {
        try await self.windowCapture(windowID, scale: scale).image
    }

    /// A capture of the exact window with the bounds its own metadata reports, when it reports them.
    func windowCapture(
        _ windowID: CGWindowID,
        scale: CaptureScalePreference = .native) async throws -> (image: CGImage, bounds: CGRect?)
    {
        let result = try await self.screenCapture.captureWindow(windowID: windowID, visualizerMode: .none, scale: scale)
        guard let source = CGImageSourceCreateWithData(result.imageData as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { throw PeekabooError.operationError(message: "The window capture could not be decoded.") }
        return (image, result.metadata.windowInfo?.bounds)
    }

    /// The largest alpha (0...255) in a 3x3 pt area around `point` (window points from the top-left) of a window
    /// capture; nil when the area is outside the image.
    nonisolated static func largestAlpha(in image: CGImage, windowSize: CGSize, around point: CGPoint) -> Int? {
        let area = CGRect(x: point.x - 1.5, y: point.y - 1.5, width: 3, height: 3)
        guard let cropped = Self.crop(image, windowSize: windowSize, roi: area) else { return nil }
        let width = cropped.width
        let height = cropped.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        return stride(from: 3, to: pixels.count, by: 4).map { Int(pixels[$0]) }.max()
    }

    /// True when the image has the proportions of a window of `size` (within 2%), so a crop maps the roi right.
    nonisolated static func image(_ image: CGImage, fits size: CGSize) -> Bool {
        guard size.width > 0, size.height > 0, image.width > 0, image.height > 0 else { return false }
        let scaleX = CGFloat(image.width) / size.width
        let scaleY = CGFloat(image.height) / size.height
        return abs(scaleX - scaleY) <= 0.02 * max(scaleX, scaleY)
    }

    /// The part of a window capture under `roi` (window points from the top-left), at the capture's scale.
    nonisolated static func crop(_ image: CGImage, windowSize: CGSize, roi: CGRect) -> CGImage? {
        guard windowSize.width > 0, windowSize.height > 0 else { return nil }
        let scaleX = CGFloat(image.width) / windowSize.width
        let scaleY = CGFloat(image.height) / windowSize.height
        let pixels = CGRect(
            x: roi.minX * scaleX,
            y: roi.minY * scaleY,
            width: roi.width * scaleX,
            height: roi.height * scaleY).integral
        return image.cropping(to: pixels)
    }

    /// OCR text of an image, lines in reading order, joined by newlines.
    func text(of image: CGImage, timeoutSeconds: TimeInterval) async throws -> String {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { throw PeekabooError.operationError(message: "The region could not be encoded.") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw PeekabooError.operationError(message: "The region could not be encoded.")
        }
        let recognizer = Self.ocrRecognizer ?? OCRService()
        let result = try await recognizer.recognizeText(in: data as Data, timeoutSeconds: timeoutSeconds)
        return Self.readingOrder(result.observations).joined(separator: "\n")
    }

    func fingerprint(_ rect: CGRect) async throws -> PixelFingerprint {
        let data = try await self.capture(rect)
        guard let fingerprint = PixelFingerprint(imageData: data) else {
            throw PeekabooError.operationError(message: "The captured region could not be decoded.")
        }
        return fingerprint
    }

    /// A capture that fails for a reason other than cancellation gives no evidence; it never fails the action.
    private func bestEffortFingerprint(_ rect: CGRect) async throws -> PixelFingerprint? {
        do {
            return try await self.fingerprint(rect)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    /// Captures the region before and after `action` and adds `visible_change` to a successful response.
    /// The check is evidence only: it never upgrades the action's outcome to verified, and a failed capture
    /// never stops the action or changes its response (visible_change is then "unavailable").
    func reportingVisibleChange(
        in region: CGRect?,
        action: () async throws -> ToolResponse) async throws -> ToolResponse
    {
        guard let region else { return try await action() }
        let before = try await self.bestEffortFingerprint(region)
        let response = try await action()
        guard !response.isError else { return response }
        var after: PixelFingerprint?
        if before != nil {
            // Cancellation stops here: an after capture on a screen that has not redrawn proves nothing.
            try await Task.sleep(for: self.settle)
            after = try await self.bestEffortFingerprint(region)
        }
        var meta = response.meta?.objectValue ?? [:]
        if let before, let after {
            meta["visible_change"] = .string(before.isChanged(comparedTo: after) ? "changed" : "unchanged")
        } else {
            meta["visible_change"] = .string("unavailable")
        }
        meta["visible_change_region"] = .string(
            "\(Int(region.minX)),\(Int(region.minY)),\(Int(region.width)),\(Int(region.height))")
        return ToolResponse(content: response.content, isError: response.isError, meta: .object(meta))
    }

    /// After a successful `action`, OCRs the region and checks that the current line ends with `expected`.
    /// A mismatch turns the response into an error that keeps the action's metadata, so the agent stops before
    /// pressing Enter. A failed read-back is also an error, which says the text was dispatched.
    func verifyingTypedText(
        _ expected: String,
        in region: CGRect,
        cleared: Bool,
        action: () async throws -> ToolResponse) async throws -> ToolResponse
    {
        // The line before typing is the prefix the typed text must follow; nothing is guessed about prompts.
        // When it cannot be read, only the typed text alone on the line counts.
        var beforeLines: [String]?
        var beforeError: String?
        do {
            beforeLines = try await self.lines(region)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            beforeError = error.localizedDescription
        }
        let response = try await action()
        guard !response.isError else { return response }
        try await Task.sleep(for: self.settle)
        var meta = response.meta?.objectValue ?? [:]
        if let beforeError { meta["ocr_before_error"] = .string(beforeError) }
        let observedLines: [String]
        do {
            observedLines = try await self.lines(region)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            meta["ocr_match"] = .null
            meta["ocr_error"] = .string(error.localizedDescription)
            let message = "Typed text was dispatched, but the region could not be read back " +
                "(\(error.localizedDescription)). Check the line before pressing Enter."
            return ToolResponse(
                content: [.text(text: message, annotations: nil, _meta: nil)],
                isError: true,
                meta: .object(meta))
        }
        let observed = observedLines.joined(separator: "\n")
        let matches = Self.typedLineMatches(expected, before: beforeLines, after: observedLines, cleared: cleared)
        meta["ocr_match"] = .bool(matches)
        meta["ocr_text"] = .string(String(observed.prefix(2000)))
        guard !matches else {
            return ToolResponse(content: response.content, isError: false, meta: .object(meta))
        }
        let message = "Typed text was dispatched, but OCR of the region does not show the line read before " +
            "typing followed by exactly the typed text. Expected: \"\(expected)\". " +
            "Observed: \"\(observed.prefix(500))\". Check the line before pressing Enter; slower typing " +
            "(min_key_delay_ms, chunk_size) may help."
        return ToolResponse(
            content: [.text(text: message, annotations: nil, _meta: nil)],
            isError: true,
            meta: .object(meta))
    }

    /// Characters a console draws as its caret, which OCR may read after the text.
    nonisolated static let caretGlyphs: Set<Character> = ["_", "|", "▌", "█", "▏"]

    /// True when the current line after typing is the last line read before typing followed by exactly the typed
    /// text, or the typed text alone (an emptied field; the only form when `cleared` or when nothing was read
    /// before). Whitespace runs collapse to one space, so word boundaries count; the join between the earlier
    /// line and the text may hold one space (OCR drops a prompt's trailing space). A line the terminal wrapped is
    /// joined from the last lines with or without a space at each break, the one place OCR cannot tell. A trailing
    /// caret glyph is ignored only when the line before typing ended with the same glyph.
    nonisolated static func typedLineMatches(
        _ expected: String,
        before: [String]?,
        after: [String],
        cleared: Bool) -> Bool
    {
        let text = Self.collapsedWhitespace(expected)
        guard !text.isEmpty else { return false }
        var accepted: Set<String> = [text]
        let previous = before?.map(Self.collapsedWhitespace).last(where: { !$0.isEmpty })
        // A trailing glyph counts as the caret only when the line before typing ended with it too; otherwise it
        // may be a real character (an underscore in an argument, a pipe).
        let caret = previous?.last.flatMap { Self.caretGlyphs.contains($0) ? $0 : nil }
        if !cleared, let previous {
            let prefix = Self.withoutCaret(previous)
            accepted.insert(Self.collapsedWhitespace(prefix + expected))
            accepted.insert(Self.collapsedWhitespace(prefix + " " + expected))
        }
        let lines = after.map(Self.collapsedWhitespace).filter { !$0.isEmpty }
        for count in 1...max(1, min(4, lines.count)) where count <= lines.count {
            for joined in Self.joins(Array(lines.suffix(count))) {
                if accepted.contains(joined) { return true }
                if let caret, joined.last == caret, accepted.contains(Self.withoutCaret(joined)) { return true }
            }
        }
        return false
    }

    /// Every way to join `lines` with "" or " " at each break.
    nonisolated static func joins(_ lines: [String]) -> [String] {
        guard var results = lines.first.map({ [$0] }) else { return [] }
        for line in lines.dropFirst() {
            results = results.flatMap { [$0 + line, $0 + " " + line] }
        }
        return results
    }

    nonisolated static func withoutCaret(_ line: String) -> String {
        guard let last = line.last, caretGlyphs.contains(last) else { return line }
        return Self.collapsedWhitespace(String(line.dropLast()))
    }

    nonisolated static func collapsedWhitespace(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    nonisolated static func withoutWhitespace(_ text: String) -> String {
        String(text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.map(Character.init))
    }

    /// Collapses whitespace so OCR spacing differences do not count as a mismatch.
    nonisolated static func normalized(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
