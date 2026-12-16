import CoreGraphics
import Foundation
import PeekabooAutomationKit

/// Maps a point given in a snapshot's image pixels (or normalized units) to global display points, the way
/// `click` does: the snapshot must own a capture coordinate context, and its window must still be where it was
/// captured, or the mapping would land somewhere else.
@MainActor
struct MCPPixelCoordinateMapper {
    let context: MCPToolContext

    struct Failure: Error {
        let message: String
    }

    func globalPoint(_ point: CGPoint, in space: CaptureCoordinateSpace, referenceID: String?) async throws
        -> CGPoint
    {
        guard space.requiresReference else { return point }
        guard let referenceID, let snapshot = await self.context.uiSnapshots.getSnapshot(id: referenceID) else {
            throw Failure(message: "coordinate_space \(space.rawValue) needs coordinate_reference (or snapshot): " +
                "the reference_id of the see capture the coordinates come from.")
        }
        guard let coordinateContext = await snapshot.screenshotCoordinateContext,
              coordinateContext.referenceID == referenceID
        else {
            throw Failure(message: "Snapshot '\(referenceID)' has no matching capture-owned coordinate context. " +
                "Run see and retry with its reference_id.")
        }
        if let window = coordinateContext.window,
           let bounds = coordinateContext.viewport?.sourceLogicalBounds ?? coordinateContext.logicalBounds
        {
            let identity = await snapshot.windowMutationIdentity
            let matches = try await self.context.windows.listWindows(target: .windowId(window.windowID))
                .filter { $0.windowID == window.windowID }
            guard !matches.isEmpty, matches.allSatisfy({ current in
                current.bounds == bounds && (identity == nil || current.mutationIdentity == identity)
            }) else {
                throw Failure(message: "Coordinate reference is stale because its captured window moved, " +
                    "disappeared, or changed owner.")
            }
        }
        do {
            return try CaptureCoordinateMapper.globalPoint(for: point, in: space, context: coordinateContext)
        } catch {
            throw Failure(message: error.localizedDescription)
        }
    }
}
