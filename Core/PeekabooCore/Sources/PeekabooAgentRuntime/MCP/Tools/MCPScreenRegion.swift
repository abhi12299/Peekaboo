import CoreGraphics
import Foundation
import MCP
import PeekabooAutomation
import PeekabooFoundation
import TachikomaMCP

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

    let screenCapture: any ScreenCaptureServiceProtocol
    /// Time for the receiver to redraw after an action, before the "after" capture.
    var settle: Duration = .milliseconds(250)

    func capture(_ rect: CGRect) async throws -> Data {
        try await self.screenCapture.captureArea(rect, visualizerMode: .none, scale: .native).imageData
    }

    /// OCR text of the region, lines joined by newlines.
    func text(_ rect: CGRect) async throws -> String {
        let data = try await self.capture(rect)
        let recognizer = Self.ocrRecognizer ?? OCRService()
        let result = try await recognizer.recognizeText(in: data, timeoutSeconds: OCRService.defaultTimeoutSeconds)
        return result.observations.map(\.text).joined(separator: "\n")
    }

    func fingerprint(_ rect: CGRect) async throws -> PixelFingerprint {
        let data = try await self.capture(rect)
        guard let fingerprint = PixelFingerprint(imageData: data) else {
            throw PeekabooError.operationError(message: "The captured region could not be decoded.")
        }
        return fingerprint
    }

    /// Captures the region before and after `action` and adds `visible_change` to a successful response.
    /// The check is evidence only: it never upgrades the action's outcome to verified.
    func reportingVisibleChange(
        in region: CGRect?,
        action: () async throws -> ToolResponse) async throws -> ToolResponse
    {
        guard let region else { return try await action() }
        let before = try await self.fingerprint(region)
        let response = try await action()
        guard !response.isError else { return response }
        try await Task.sleep(for: self.settle)
        let after = try await self.fingerprint(region)
        let changed = before.isChanged(comparedTo: after)
        var meta = response.meta?.objectValue ?? [:]
        meta["visible_change"] = .string(changed ? "changed" : "unchanged")
        meta["visible_change_region"] = .string(
            "\(Int(region.minX)),\(Int(region.minY)),\(Int(region.width)),\(Int(region.height))")
        return ToolResponse(content: response.content, isError: response.isError, meta: .object(meta))
    }
}
