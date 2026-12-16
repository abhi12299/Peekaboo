import CoreGraphics
import Foundation
import PeekabooFoundation

@MainActor
extension ScreenCaptureService {
    /// Test seam: replaces the renderer suppression used by the classic engine.
    @TaskLocal nonisolated static var overlaySuppressorOverride: (any OverlaySuppressing)?

    /// While an overlay is on screen, auto mode tries ScreenCaptureKit (which excludes it) before the classic
    /// engine, which would have to suppress it; an explicit engine keeps its order.
    nonisolated static func overlayAwareOrder(_ apis: [ScreenCaptureAPI]) -> [ScreenCaptureAPI] {
        guard apis.first == .legacy, apis.contains(.modern), !self.classicCaptureCanExcludeOverlays else { return apis }
        return [.modern] + apis.filter { $0 != .modern }
    }

    /// True while nothing of Peekaboo's overlays is on screen (and that is known).
    nonisolated static var classicCaptureCanExcludeOverlays: Bool {
        let onScreen = PhantomCursorEndpoint.liveOverlayOwnerPIDs()
            .flatMap { PhantomCursorEndpoint.onScreenOverlayWindowIDs(renderers: $0) }
        return PhantomCursorEndpoint.classicCaptureAllowed(onScreenOverlays: onScreen)
    }

    /// Runs a classic (`screencapture`) capture so no Peekaboo overlay is in it. Under the overlay capture lock no
    /// pill can appear; an overlay already on screen is suppressed (every renderer hides it for a short lease and
    /// confirms) and released after the image is taken. A renderer that does not confirm, an overlay still on
    /// screen, or an unknown state refuses the capture.
    nonisolated static func withClassicOverlayGuard<T: Sendable>(
        _ body: () async throws -> T) async throws -> T
    {
        let refused = OperationError.captureFailed(
            reason: "Peekaboo's overlay (the activity pill) could not be kept out of a classic screencapture " +
                "capture. Use the ScreenCaptureKit engine, or set PEEKABOO_ACTIVITY_INDICATOR=0.")
        return try await self.withOverlayCaptureLock {
            guard let renderers = PhantomCursorEndpoint.liveOverlayOwnerPIDs(),
                  let onScreen = PhantomCursorEndpoint.onScreenOverlayWindowIDs(renderers: renderers)
            else { throw refused }
            guard !onScreen.isEmpty else { return try await body() }
            let suppressor = self.overlaySuppressorOverride ?? RendererOverlaySuppressor()
            guard let suppressed = await suppressor.suppress(lease: 5) else { throw refused }
            do {
                guard try await self.overlaysLeaveScreen(renderers: renderers) else { throw refused }
                try Task.checkCancellation()
                let result = try await body()
                await suppressor.release(suppressed)
                return result
            } catch {
                await suppressor.release(suppressed)
                throw error
            }
        }
    }

    /// How long a confirmed hide may take to reach the window list.
    nonisolated static let overlayLeaveTimeout: Duration = .milliseconds(250)

    /// True once no overlay of `renderers` is on screen. A renderer confirms a hide before the window server applies
    /// it, so the window list is read again for a short time; false when it stays or the list cannot be read.
    /// Throws CancellationError when the capture is cancelled while it waits.
    nonisolated static func overlaysLeaveScreen(renderers: Set<pid_t>) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: self.overlayLeaveTimeout)
        while true {
            try Task.checkCancellation()
            guard let onScreen = PhantomCursorEndpoint.onScreenOverlayWindowIDs(renderers: renderers) else {
                return false
            }
            if onScreen.isEmpty { return true }
            guard clock.now < deadline else { return false }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Runs `body` holding the overlay capture lock shared, so no pill appears until the image is taken.
    nonisolated static func withOverlayCaptureLock<T: Sendable>(
        _ body: () async throws -> T) async throws -> T
    {
        let lock = await Task.detached { OverlayCaptureLock.beginCapture(timeout: 2) }.value
        guard let lock else {
            throw OperationError.captureFailed(reason: "A Peekaboo overlay was being shown; try the capture again.")
        }
        defer { OverlayCaptureLock.end(lock) }
        return try await body()
    }

    func captureScreenImpl(
        displayIndex: Int?,
        visualizerMode: CaptureVisualizerMode,
        scale: CaptureScalePreference) async throws -> CaptureResult
    {
        let metadata: Metadata = ["displayIndex": displayIndex ?? "main"]
        let apis = Self.overlayAwareOrder(self.fallbackRunner.apis(for: Self.captureEnginePreference))
        return try await self.performOperation(.screen, metadata: metadata) { correlationId in
            try await self.fallbackRunner.runCapture(
                operationName: CaptureOperation.screen.metricName,
                logger: self.logger,
                correlationId: correlationId,
                apis: apis)
            { api in
                switch api {
                case .modern:
                    try await self.modernOperator.captureScreen(
                        displayIndex: displayIndex,
                        correlationId: correlationId,
                        visualizerMode: visualizerMode,
                        scale: scale)
                case .legacy:
                    try await Self.withClassicOverlayGuard {
                        try await self.legacyOperator.captureScreen(
                            displayIndex: displayIndex,
                            correlationId: correlationId,
                            visualizerMode: visualizerMode,
                            scale: scale)
                    }
                }
            }
        }
    }

    func captureWindowImpl(
        appIdentifier: String,
        windowIndex: Int?,
        visualizerMode: CaptureVisualizerMode,
        scale: CaptureScalePreference) async throws -> CaptureResult
    {
        let metadata: Metadata = [
            "appIdentifier": appIdentifier,
            "windowIndex": windowIndex ?? "frontmost",
        ]

        return try await self.performOperation(.window, metadata: metadata) { correlationId in
            self.logger.debug(
                "Finding application",
                metadata: ["identifier": appIdentifier],
                correlationId: correlationId)
            let app = try await self.findApplication(matching: appIdentifier)
            self.logger.debug(
                "Found application",
                metadata: [
                    "name": app.name,
                    "pid": app.processIdentifier,
                    "bundleId": app.bundleIdentifier ?? "unknown",
                ],
                correlationId: correlationId)

            return try await self.captureWindow(
                app: app,
                windowIndex: windowIndex,
                options: WindowCaptureOptions(visualizerMode: visualizerMode, scale: scale),
                context: CaptureInvocationContext(operation: .window, correlationId: correlationId))
        }
    }

    func captureWindowImpl(
        windowID: CGWindowID,
        visualizerMode: CaptureVisualizerMode,
        scale: CaptureScalePreference) async throws -> CaptureResult
    {
        let metadata: Metadata = [
            "windowID": Int(windowID),
        ]

        return try await self.performOperation(.window, metadata: metadata) { correlationId in
            try await self.captureWindow(
                windowID: windowID,
                options: WindowCaptureOptions(visualizerMode: visualizerMode, scale: scale),
                context: CaptureInvocationContext(operation: .window, correlationId: correlationId))
        }
    }

    func captureFrontmostImpl(
        visualizerMode: CaptureVisualizerMode,
        scale: CaptureScalePreference) async throws -> CaptureResult
    {
        try await self.performOperation(.frontmost) { correlationId in
            let serviceApp = try await self.frontmostApplication()
            guard let expectedIdentity = serviceApp.processIdentity else {
                throw PeekabooError.commandFailed(
                    "Frontmost application did not provide a stable process-generation identity")
            }

            self.logger.debug(
                "Found frontmost application",
                metadata: [
                    "name": serviceApp.name,
                    "bundleId": serviceApp.bundleIdentifier ?? "none",
                    "pid": serviceApp.processIdentifier,
                ],
                correlationId: correlationId)

            let capture = try await self.captureWindow(
                app: serviceApp,
                windowIndex: nil,
                options: WindowCaptureOptions(visualizerMode: visualizerMode, scale: scale),
                context: CaptureInvocationContext(operation: .frontmost, correlationId: correlationId))
            let currentFrontmost = try await self.frontmostApplication()
            guard currentFrontmost.processIdentity == expectedIdentity,
                  capture.metadata.applicationInfo?.processIdentity == expectedIdentity
            else {
                throw PeekabooError.commandFailed(
                    "Frontmost application changed while its window was being captured")
            }
            return capture.withMode(.frontmost)
        }
    }

    func captureAreaImpl(_ rect: CGRect, scale: CaptureScalePreference) async throws -> CaptureResult {
        let metadata: Metadata = [
            "rect": "\(rect.origin.x),\(rect.origin.y) \(rect.width)x\(rect.height)",
        ]
        let apis = Self.overlayAwareOrder(self.fallbackRunner.apis(for: Self.captureEnginePreference))

        return try await self.performOperation(.area, metadata: metadata) { correlationId in
            try await self.fallbackRunner.runCapture(
                operationName: CaptureOperation.area.metricName,
                logger: self.logger,
                correlationId: correlationId,
                apis: apis)
            { api in
                switch api {
                case .modern:
                    try await self.modernOperator.captureArea(
                        rect,
                        correlationId: correlationId,
                        scale: scale)
                case .legacy:
                    try await Self.withClassicOverlayGuard {
                        try await self.legacyOperator.captureArea(
                            rect,
                            correlationId: correlationId,
                            scale: scale)
                    }
                }
            }
        }
    }

    private func captureWindow(
        app: ServiceApplicationInfo,
        windowIndex: Int?,
        options: WindowCaptureOptions,
        context: CaptureInvocationContext) async throws -> CaptureResult
    {
        try await self.fallbackRunner.runCapture(
            operationName: context.operation.metricName,
            logger: self.logger,
            correlationId: context.correlationId,
            apis: self.fallbackRunner.apis(for: Self.captureEnginePreference))
        { api in
            switch api {
            case .modern:
                self.logger.debug(
                    "Using ScreenCaptureKit window capture path",
                    correlationId: context.correlationId)
                return try await self.modernOperator.captureWindow(
                    app: app,
                    windowIndex: windowIndex,
                    correlationId: context.correlationId,
                    visualizerMode: options.visualizerMode,
                    scale: options.scale)
            case .legacy:
                self.logger.debug("Using legacy CGWindowList API", correlationId: context.correlationId)
                return try await self.legacyOperator.captureWindow(
                    app: app,
                    windowIndex: windowIndex,
                    correlationId: context.correlationId,
                    visualizerMode: options.visualizerMode,
                    scale: options.scale)
            }
        }
    }

    private func captureWindow(
        windowID: CGWindowID,
        options: WindowCaptureOptions,
        context: CaptureInvocationContext) async throws -> CaptureResult
    {
        try await self.fallbackRunner.runCapture(
            operationName: context.operation.metricName,
            logger: self.logger,
            correlationId: context.correlationId,
            apis: self.fallbackRunner.apis(for: Self.captureEnginePreference))
        { api in
            switch api {
            case .modern:
                self.logger.debug(
                    "Using ScreenCaptureKit window-id capture path",
                    correlationId: context.correlationId)
                return try await self.modernOperator.captureWindow(
                    windowID: windowID,
                    correlationId: context.correlationId,
                    visualizerMode: options.visualizerMode,
                    scale: options.scale)
            case .legacy:
                self.logger.debug(
                    "Using legacy CGWindowList API window-id capture path",
                    correlationId: context.correlationId)
                return try await self.legacyOperator.captureWindow(
                    windowID: windowID,
                    correlationId: context.correlationId,
                    visualizerMode: options.visualizerMode,
                    scale: options.scale)
            }
        }
    }
}

extension CaptureResult {
    fileprivate func withMode(_ mode: CaptureMode) -> CaptureResult {
        CaptureResult(
            imageData: self.imageData,
            savedPath: self.savedPath,
            metadata: CaptureMetadata(
                size: self.metadata.size,
                mode: mode,
                videoTimestampMs: self.metadata.videoTimestampMs,
                applicationInfo: self.metadata.applicationInfo,
                windowInfo: self.metadata.windowInfo,
                displayInfo: self.metadata.displayInfo,
                timestamp: self.metadata.timestamp,
                diagnostics: self.metadata.diagnostics,
                viewport: self.metadata.viewport,
                selectorResolutionProofs: self.metadata.selectorResolutionProofs),
            warning: self.warning)
    }
}

/// Hides every renderer's overlays for a capture that cannot exclude windows, and lets them back after.
protocol OverlaySuppressing: Sendable {
    /// The owners whose renderers confirmed, or nil when one did not.
    func suppress(lease: TimeInterval) async -> [pid_t]?
    func release(_ owners: [pid_t]) async
}

struct RendererOverlaySuppressor: OverlaySuppressing {
    func suppress(lease: TimeInterval) async -> [pid_t]? {
        await PhantomCursorClient.suppressRenderers(lease: lease)
    }

    func release(_ owners: [pid_t]) async {
        await PhantomCursorClient.releaseRenderers(owners)
    }
}
