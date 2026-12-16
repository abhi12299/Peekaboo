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
              [x, y, width, height].allSatisfy(\.isFinite), width > 0, height > 0, width * height <= 4_000_000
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

    /// Vision boxes are normalized with the origin at the bottom left.
    nonisolated static func readingOrder(_ observations: [OCRTextObservation]) -> [String] {
        observations.sorted { lhs, rhs in
            if abs(lhs.boundingBox.midY - rhs.boundingBox.midY) > min(lhs.boundingBox.height, rhs.boundingBox.height) /
                2
            {
                return lhs.boundingBox.midY > rhs.boundingBox.midY
            }
            return lhs.boundingBox.minX < rhs.boundingBox.minX
        }.map(\.text)
    }

    /// A capture of the exact window (never what covers it), decoded.
    func windowImage(_ windowID: CGWindowID) async throws -> CGImage {
        let data = try await self.screenCapture.captureWindow(windowID: windowID, visualizerMode: .none, scale: .native)
            .imageData
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { throw PeekabooError.operationError(message: "The window capture could not be decoded.") }
        return image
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
            try? await Task.sleep(for: self.settle)
            after = try? await self.fingerprint(region)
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
        action: () async throws -> ToolResponse) async throws -> ToolResponse
    {
        let response = try await action()
        guard !response.isError else { return response }
        try? await Task.sleep(for: self.settle)
        var meta = response.meta?.objectValue ?? [:]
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
        let matches = Self.currentLineEnds(with: expected, lines: observedLines)
        meta["ocr_match"] = .bool(matches)
        meta["ocr_text"] = .string(String(observed.prefix(2000)))
        guard !matches else {
            return ToolResponse(content: response.content, isError: false, meta: .object(meta))
        }
        let message = "Typed text was dispatched, but OCR of the region does not show it at the end of the " +
            "current line. Expected: \"\(expected)\". Observed: \"\(observed.prefix(500))\". Check the line " +
            "before pressing Enter; slower typing (min_key_delay_ms, chunk_size) may help."
        return ToolResponse(
            content: [.text(text: message, annotations: nil, _meta: nil)],
            isError: true,
            meta: .object(meta))
    }

    /// True when the last lines, joined (a terminal may wrap a long line), end with `expected`. Whitespace is
    /// ignored on both sides, because OCR spacing and wrapping differ; a prompt before the text is allowed, but
    /// nothing after it, and an older matching line above a different current line does not count.
    nonisolated static func currentLineEnds(with expected: String, lines: [String]) -> Bool {
        let target = Self.withoutWhitespace(expected)
        guard !target.isEmpty else { return false }
        var joined = ""
        for line in lines.reversed() {
            joined = Self.withoutWhitespace(line) + joined
            if joined.hasSuffix(target) { return true }
            if !target.hasSuffix(joined) { return false }
        }
        return false
    }

    nonisolated static func withoutWhitespace(_ text: String) -> String {
        String(text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.map(Character.init))
    }

    /// Collapses whitespace so OCR spacing differences do not count as a mismatch.
    nonisolated static func normalized(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
