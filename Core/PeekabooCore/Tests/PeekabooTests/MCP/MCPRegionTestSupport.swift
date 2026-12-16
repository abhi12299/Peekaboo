import CoreGraphics
import Foundation
import ImageIO
import PeekabooAutomationKit
import PeekabooFoundation
import UniformTypeIdentifiers

/// Serves queued images for area captures and records each requested rectangle. Never reads the real screen.
@MainActor
final class SequencedAreaCaptureService: ScreenCaptureServiceProtocol {
    private var queued: [Data]

    /// Adds an image to serve after the queued ones (the last image is served again once the queue runs out).
    func enqueue(_ image: Data) {
        self.queued.append(image)
    }

    private(set) var capturedAreas: [CGRect] = []
    private(set) var capturedWindowIDs: [CGWindowID] = []
    private(set) var capturedWindowScales: [CaptureScalePreference] = []
    /// Zero-based indices of area captures that throw, as a capture off the display does.
    var failingCaptures: Set<Int> = []
    /// Cancels the calling task during this zero-based capture, as a client that gives up would.
    var cancellingCapture: Int?
    /// Makes each window capture take this long, like a stalled capture.
    var windowCaptureDelay: Duration?
    /// The window bounds each window capture reports in its metadata, in order; nil reports none.
    var reportedWindowBounds: [CGRect] = []
    /// Runs during each window capture, e.g. to move another window over the target meanwhile.
    var onWindowCapture: (@Sendable () -> Void)?

    init(_ images: [Data]) {
        self.queued = images
    }

    func captureArea(
        _ rect: CGRect,
        visualizerMode _: CaptureVisualizerMode,
        scale _: CaptureScalePreference) async throws -> CaptureResult
    {
        self.capturedAreas.append(rect)
        if self.cancellingCapture == self.capturedAreas.count - 1 {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        if self.failingCaptures.contains(self.capturedAreas.count - 1) {
            throw PeekabooError.invalidInput("The capture area is not within any display bounds")
        }
        let image = self.queued.count > 1 ? self.queued.removeFirst() : self.queued.first ?? Data()
        return CaptureResult(imageData: image, metadata: CaptureMetadata(size: rect.size, mode: .area))
    }

    func captureScreen(
        displayIndex _: Int?,
        visualizerMode _: CaptureVisualizerMode,
        scale _: CaptureScalePreference) async throws -> CaptureResult
    {
        throw PeekabooError.operationError(message: "unexpected screen capture")
    }

    func captureWindow(
        appIdentifier _: String,
        windowIndex _: Int?,
        visualizerMode _: CaptureVisualizerMode,
        scale _: CaptureScalePreference) async throws -> CaptureResult
    {
        throw PeekabooError.operationError(message: "unexpected window capture")
    }

    /// Window captures come from the same queue, so a region read from a window image is never occluded.
    func captureWindow(
        windowID: CGWindowID,
        visualizerMode _: CaptureVisualizerMode,
        scale: CaptureScalePreference) async throws -> CaptureResult
    {
        self.capturedWindowIDs.append(windowID)
        self.capturedWindowScales.append(scale)
        self.onWindowCapture?()
        if let windowCaptureDelay { try await Task.sleep(for: windowCaptureDelay) }
        let image = self.queued.count > 1 ? self.queued.removeFirst() : self.queued.first ?? Data()
        let info = self.reportedWindowBounds.isEmpty ? nil : ServiceWindowInfo(
            windowID: Int(windowID), title: "", bounds: self.reportedWindowBounds.removeFirst())
        return CaptureResult(imageData: image, metadata: CaptureMetadata(size: .zero, mode: .window, windowInfo: info))
    }

    func captureFrontmost(
        visualizerMode _: CaptureVisualizerMode,
        scale _: CaptureScalePreference) async throws -> CaptureResult
    {
        throw PeekabooError.operationError(message: "unexpected frontmost capture")
    }

    func hasScreenRecordingPermission() async -> Bool {
        true
    }
}

/// White PNG images with an optional black block (top-left origin), for region checks.
enum RegionTestImages {
    static func png(width: Int = 300, height: Int = 40, block: CGRect? = nil) -> Data {
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if let block {
            context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(
                x: block.minX,
                y: CGFloat(height) - block.maxY,
                width: block.width,
                height: block.height))
        }
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    static let glyph = CGRect(x: 150, y: 14, width: 7, height: 12)

    /// A fully transparent image, as a click-through overlay panel draws nothing.
    static func transparentPNG(width: Int, height: Int) -> Data {
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }
}
