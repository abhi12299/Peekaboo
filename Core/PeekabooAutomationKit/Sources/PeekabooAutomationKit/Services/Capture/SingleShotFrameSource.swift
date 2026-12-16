import CoreGraphics
import Foundation
import PeekabooFoundation
@preconcurrency import ScreenCaptureKit

@MainActor
final class SingleShotFrameSource: CaptureFrameSource {
    private let logger: CategoryLogger
    private var currentRequest: CaptureFrameRequest?

    init(logger: CategoryLogger) {
        self.logger = logger
    }

    func start(request: CaptureFrameRequest) async throws {
        self.currentRequest = request
    }

    func stop() async {
        self.currentRequest = nil
    }

    func nextFrame() async throws -> (cgImage: CGImage?, metadata: CaptureMetadata)? {
        try await self.nextFrame(maxAge: nil)
    }

    func nextFrame(maxAge _: TimeInterval?) async throws -> (cgImage: CGImage?, metadata: CaptureMetadata)? {
        guard let request = self.currentRequest else {
            throw OperationError.captureFailed(reason: "Single-shot capture request missing")
        }

        let display = request.display
        let sourceRect = request.sourceRect
        let scalePlan = Self.scalePlan(for: display, preference: request.scale)
        let scaleFactor = scalePlan.outputScale

        // Peekaboo overlays (any agent's pill or phantom cursor) must never appear in the agent's own captures:
        // the lock keeps a hidden pill from appearing until the image is taken, the filter excludes the rest.
        let lock = await Task.detached { OverlayCaptureLock.beginCapture(timeout: 2) }.value
        guard let lock else {
            throw OperationError.captureFailed(reason: "A Peekaboo overlay was being shown; try the capture again.")
        }
        defer { OverlayCaptureLock.end(lock) }
        let filter = try await Self.overlayExcludingFilter(display: display)
        let config = SCStreamConfiguration()
        config.sourceRect = sourceRect
        config.width = Int(sourceRect.width * scaleFactor)
        config.height = Int(sourceRect.height * scaleFactor)
        config.captureResolution = .best
        config.showsCursor = false

        let start = Date()
        let image = try await RetryHandler.withRetry(policy: .standard) {
            try await ScreenCaptureKitCaptureGate.captureImage(
                contentFilter: filter,
                configuration: config)
        }
        let duration = Date().timeIntervalSince(start)
        self.logger.debug(
            "Single-shot capture complete",
            metadata: [
                "durationMs": Int(duration * 1000),
                "displayID": display.displayID,
                "scaleSource": scalePlan.source.rawValue,
            ],
            correlationId: request.correlationId)

        let metadata = CaptureMetadata(
            size: CGSize(width: image.width, height: image.height),
            mode: request.mode,
            displayInfo: DisplayInfo(
                index: request.displayIndex,
                name: request.displayName ?? display.displayID.description,
                bounds: request.displayBounds,
                scaleFactor: scaleFactor),
            timestamp: Date(),
            diagnostics: ScreenCaptureScaleResolver.diagnostics(
                plan: scalePlan,
                finalPixelSize: CGSize(width: image.width, height: image.height)))

        return (cgImage: image, metadata: metadata)
    }

    private nonisolated static func scalePlan(
        for display: SCDisplay,
        preference: CaptureScalePreference) -> ScreenCaptureScaleResolver.Plan
    {
        ScreenCaptureScaleResolver.plan(
            preference: preference,
            displayID: display.displayID,
            fallbackPixelWidth: display.width,
            frameWidth: display.frame.width)
    }

    /// A display filter that excludes every overlay renderer process ScreenCaptureKit lists (its windows on
    /// screen now and any it orders in later). Refuses when the renderers are unknown or one with an overlay on
    /// screen cannot be excluded. Cancellation and transient ScreenCaptureKit errors propagate, so the fallback
    /// runner can retry them.
    static func overlayExcludingFilter(display: SCDisplay) async throws -> SCContentFilter {
        let renderers = PhantomCursorEndpoint.liveOverlayOwnerPIDs()
        if renderers?.isEmpty == true { return SCContentFilter(display: display, excludingWindows: []) }
        var content: SCShareableContent?
        do {
            content = try await ScreenCaptureKitCaptureGate.shareableContent(
                excludingDesktopWindows: true,
                onScreenWindowsOnly: false)
        } catch is CancellationError {
            throw CancellationError()
        } catch where ScreenCaptureKitTransientError.retryDelayNanoseconds(after: error) != nil {
            throw error
        } catch {
            content = nil
        }
        let onScreenOwners = renderers.flatMap { PhantomCursorEndpoint.onScreenOverlayOwnerPIDs(renderers: $0) }
        guard let onScreenOwners,
              let excluded = PhantomCursorEndpoint.applicationsToExclude(
                  renderers: renderers,
                  onScreenOwners: onScreenOwners,
                  listedApplications: content.map { Set($0.applications.map(\.processID)) })
        else {
            throw OperationError.captureFailed(
                reason: "Peekaboo's overlay (the activity pill) could not be excluded from the capture; try again.")
        }
        guard let content, !excluded.isEmpty else { return SCContentFilter(display: display, excludingWindows: []) }
        return SCContentFilter(
            display: display,
            excludingApplications: content.applications.filter { excluded.contains($0.processID) },
            exceptingWindows: [])
    }
}
