import AppKit
import Foundation
import PeekabooAutomation
import PeekabooFoundation

extension DragTool {
    func resolveLocation(
        target: DragLocationInput,
        snapshotId: String?,
        parameterName: String,
        background: Bool = false,
        coordinateSpace: CaptureCoordinateSpace = .globalDisplayPoints,
        coordinateReference: String? = nil) async throws -> DragPointDescription
    {
        switch target {
        case let .coordinates(raw):
            let parsed = try self.parseCoordinates(raw, parameterName: parameterName, background: background)
            let point: CGPoint
            do {
                point = try await MCPPixelCoordinateMapper(context: self.context)
                    .globalPoint(parsed, in: coordinateSpace, referenceID: coordinateReference)
            } catch let failure as MCPPixelCoordinateMapper.Failure {
                throw CoordinateParseError(message: failure.message)
            }
            return DragPointDescription(point: point, description: "(\(point.x), \(point.y))")
        case let .element(query):
            guard let snapshot = await self.getSnapshot(id: snapshotId) else {
                throw CoordinateParseError(
                    message: "No active snapshot. Run 'see' or 'inspect_ui' first to capture UI state.")
            }
            let screenshotMetadata = await snapshot.screenshotMetadata
            let windowID = screenshotMetadata?.windowInfo?.windowID
            if let element = await snapshot.getElement(byId: query) {
                guard !element.isOCRSemanticEvidence else {
                    throw CoordinateParseError(message: OCRSemanticEvidencePolicy.interactionRefusalMessage)
                }
                return DragPointDescription(
                    point: element.dragCenterPoint,
                    description: "element \(query) (\(element.dragHumanDescription))",
                    targetApp: snapshot.applicationName,
                    windowTitle: snapshot.windowTitle,
                    windowID: windowID,
                    elementRole: element.summaryRole,
                    elementLabel: element.summaryLabel)
            }

            let elements = await snapshot.uiElements
            let matches = elements.filter { element in
                let searchText = query.lowercased()
                return element.title?.lowercased().contains(searchText) ?? false ||
                    element.label?.lowercased().contains(searchText) ?? false ||
                    element.value?.lowercased().contains(searchText) ?? false
            }

            guard !matches.isEmpty else {
                throw CoordinateParseError(message: "No elements found matching '\(query)' for \(parameterName)")
            }

            guard let element = SnapshotElementQuerySelector.preferred(in: matches) else {
                throw CoordinateParseError(message: OCRSemanticEvidencePolicy.interactionRefusalMessage)
            }
            return DragPointDescription(
                point: element.dragCenterPoint,
                description: element.dragHumanDescription,
                targetApp: snapshot.applicationName,
                windowTitle: snapshot.windowTitle,
                windowID: windowID,
                elementRole: element.summaryRole,
                elementLabel: element.summaryLabel)
        }
    }

    func parseCoordinates(_ coordString: String, parameterName: String, background: Bool = false) throws -> CGPoint {
        let parts = coordString.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }

        guard parts.count == 2 else {
            throw CoordinateParseError(
                message: "Invalid \(parameterName) coordinates format. Use 'x,y' (e.g., '100,200')")
        }

        guard let x = Double(parts[0]), let y = Double(parts[1]), x.isFinite, y.isFinite else {
            throw CoordinateParseError(
                message: "Invalid \(parameterName) coordinates. Both x and y must be valid numbers")
        }

        // Displays left of or above the primary display have negative global coordinates.
        guard background || ((-20000...20000).contains(x) && (-20000...20000).contains(y)) else {
            throw CoordinateParseError(
                message: "Invalid \(parameterName) coordinates. Both x and y must be between -20000 and 20000")
        }

        return CGPoint(x: x, y: y)
    }

    /// A coordinate drag that starts on a window's frame or title bar moves or resizes the window instead of
    /// dragging its content. The window is the snapshot's window where it is now, or, without a snapshot, the
    /// live window under the start point. Returns the refusal message, or nil when the start is safe.
    @MainActor
    func windowChromeRefusal(for request: DragRequest, from start: CGPoint) async -> String? {
        guard !request.allowWindowResize, case .coordinates = request.fromTarget else { return nil }
        let liveWindows = DragWindowChrome.liveWindows()
        let screens = DragWindowChrome.screenFrames()
        var bounds: CGRect?
        // Only an explicit snapshot with a window: never the implicit latest one.
        if let reference = request.coordinateReference,
           let snapshot = await self.getSnapshot(id: reference),
           let coordinateContext = await snapshot.screenshotCoordinateContext,
           coordinateContext.window != nil,
           let captured = coordinateContext.viewport?.sourceLogicalBounds ?? coordinateContext.logicalBounds
        {
            let windowID = await snapshot.screenshotMetadata?.windowInfo?.windowID
            bounds = liveWindows.first { $0.windowID == windowID }?.frame ?? captured
        }
        if bounds == nil {
            // The front window under the start point; one that fills a display has no edge to grab and would
            // otherwise hide the real window under it.
            bounds = liveWindows.first {
                !screens.contains($0.frame) &&
                    $0.frame.insetBy(dx: -DragWindowChrome.edge, dy: -DragWindowChrome.edge).contains(start)
            }?.frame
        }
        guard let bounds,
              DragWindowChrome.contains(start, windowBounds: bounds, screens: screens)
        else { return nil }
        return "The drag starts on the window's frame or title bar at (\(Int(start.x)), \(Int(start.y))), which " +
            "would move or resize the window. Nothing was sent. Start at least \(Int(DragWindowChrome.edge)) pt " +
            "inside the frame and below the top \(Int(DragWindowChrome.titleBar)) pt, or pass " +
            "allow_window_resize: true to drag the window itself."
    }

    func getSnapshot(id: String?) async -> UISnapshot? {
        await self.context.uiSnapshots.getSnapshot(id: id)
    }
}

enum DragWindowChrome {
    static let edge: CGFloat = 6
    static let titleBar: CGFloat = 28

    struct LiveWindow: Sendable, Equatable {
        let windowID: Int
        let frame: CGRect
        var layer = 0
    }

    /// Test seam: the visible windows of every layer, front to back.
    @TaskLocal static var liveWindowsOverride: [LiveWindow]?
    /// Test seam: visible windows that can change while a call runs.
    @TaskLocal static var liveWindowsBox: LiveWindowBox?

    final class LiveWindowBox: @unchecked Sendable {
        private let lock = NSLock()
        private var windows: [LiveWindow]

        init(_ windows: [LiveWindow]) {
            self.windows = windows
        }

        func set(_ windows: [LiveWindow]) {
            self.lock.withLock { self.windows = windows }
        }

        func get() -> [LiveWindow] {
            self.lock.withLock { self.windows }
        }
    }

    /// Visible windows of every layer, front to back, in global display points with a top-left origin.
    @MainActor
    static func visibleWindows() -> [LiveWindow] {
        if let liveWindowsBox { return liveWindowsBox.get() }
        if let liveWindowsOverride { return liveWindowsOverride }
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return Self.visibleWindows(from: list)
    }

    /// On-screen normal (layer 0) windows, front to back.
    @MainActor
    static func liveWindows() -> [LiveWindow] {
        self.visibleWindows().filter { $0.layer == 0 }
    }

    static func liveWindows(from list: [[String: Any]]) -> [LiveWindow] {
        self.visibleWindows(from: list).filter { $0.layer == 0 }
    }

    /// Windows that can be seen: transparent and degenerate helper windows and Peekaboo's own click-through
    /// overlays (phantom cursor, activity pill) are skipped.
    static func visibleWindows(from list: [[String: Any]]) -> [LiveWindow] {
        let renderers = PhantomCursorEndpoint.registeredRendererPIDs()
        return list.compactMap { info in
            guard let layer = info[kCGWindowLayer as String] as? Int,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  !PhantomCursorEndpoint.isOverlayWindow(info, renderers: renderers),
                  let number = info[kCGWindowNumber as String] as? Int,
                  let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: boundsInfo as CFDictionary),
                  frame.width > 1, frame.height > 1
            else { return nil }
            return LiveWindow(windowID: number, frame: frame, layer: layer)
        }
    }

    /// True when `point` is within `edge` pt of the window frame (inside or just outside it, where macOS also
    /// starts a resize) or on its title bar. A window that fills a screen has neither, so it is never chrome.
    static func contains(_ point: CGPoint, windowBounds: CGRect, screens: [CGRect]) -> Bool {
        guard windowBounds.insetBy(dx: -self.edge, dy: -self.edge).contains(point),
              !screens.contains(windowBounds)
        else { return false }
        let inner = windowBounds.insetBy(dx: Self.edge, dy: Self.edge)
        return !inner.contains(point) || point.y < windowBounds.minY + Self.titleBar
    }

    /// Screen frames in global display points with a top-left origin, the space window bounds use.
    static func screenFrames() -> [CGRect] {
        MCPScreenRegionProbe.displayFrames()
    }
}
