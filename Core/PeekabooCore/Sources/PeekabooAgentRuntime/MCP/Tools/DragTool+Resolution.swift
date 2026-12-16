import AppKit
import Foundation
import PeekabooAutomation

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

    /// A coordinate drag that starts on the captured window's frame or title bar moves or resizes the window
    /// instead of dragging its content. Returns the refusal message, or nil when the start is safe.
    @MainActor
    func windowChromeRefusal(for request: DragRequest, from start: CGPoint) async -> String? {
        guard !request.allowWindowResize, case .coordinates = request.fromTarget,
              let snapshot = await self.getSnapshot(id: request.coordinateReference),
              let coordinateContext = await snapshot.screenshotCoordinateContext,
              coordinateContext.window != nil,
              let bounds = coordinateContext.viewport?.sourceLogicalBounds ?? coordinateContext.logicalBounds,
              DragWindowChrome.contains(start, windowBounds: bounds, screens: DragWindowChrome.screenFrames())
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

    /// True when `point` is within `edge` pt of the window frame or on its title bar. A window that fills a
    /// screen has neither, so it is never chrome.
    static func contains(_ point: CGPoint, windowBounds: CGRect, screens: [CGRect]) -> Bool {
        guard windowBounds.contains(point), !screens.contains(windowBounds) else { return false }
        let inner = windowBounds.insetBy(dx: Self.edge, dy: Self.edge)
        return !inner.contains(point) || point.y < windowBounds.minY + Self.titleBar
    }

    /// Screen frames in global display points with a top-left origin, the space window bounds use.
    @MainActor
    static func screenFrames() -> [CGRect] {
        guard let primaryHeight = NSScreen.screens.first?.frame.height else { return [] }
        return NSScreen.screens.map { screen in
            CGRect(
                x: screen.frame.minX,
                y: primaryHeight - screen.frame.maxY,
                width: screen.frame.width,
                height: screen.frame.height)
        }
    }
}
