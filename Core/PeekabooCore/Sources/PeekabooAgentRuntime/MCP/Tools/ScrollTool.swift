import Foundation
import MCP
import os.log
import PeekabooAutomation
import PeekabooAutomationKit
import PeekabooFoundation
import TachikomaMCP

private typealias ToolScrollDirection = PeekabooFoundation.ScrollDirection

/// MCP tool for scrolling UI elements or at current mouse position
public struct ScrollTool: MCPTool, MCPWindowObservingTool {
    private let logger = os.Logger(subsystem: "boo.peekaboo.mcp", category: "ScrollTool")
    private let context: MCPToolContext
    var actionObservation = MCPActionObservation()

    public let name = "scroll"

    public var description: String {
        """
        Scrolls a fresh UI target in the background without interrupting the user. Peekaboo prefers
        Accessibility, then may use exact-window PID-routed wheel events for an opaque visible WebKit target.
        Set foreground=true to focus the target and allow global wheel events at the pointer.
        \(PeekabooMCPVersion.banner) using openai/gpt-5.6
        and anthropic/claude-opus-5
        """
    }

    public var inputSchema: Value {
        SchemaBuilder.object(
            properties: [
                "direction": SchemaBuilder.string(
                    description: "Scroll direction: up (content moves up), down (content moves down), left, or right.",
                    enum: ["up", "down", "left", "right"]),
                "on": SchemaBuilder.string(
                    description: "Element ID from see or inspect_ui; mutually exclusive with coords."),
                "coords": SchemaBuilder.string(
                    description: "Point x,y; global display points by default. Mutually exclusive with on. With " +
                        "foreground=true the real cursor moves there for the scroll and is then put back."),
                "coordinate_space": SchemaBuilder.string(
                    description: "Coordinate basis, matching click. Image/normalized points need coordinate_reference.",
                    enum: CaptureCoordinateSpace.allCases.map(\.rawValue)),
                "coordinate_reference": SchemaBuilder.string(
                    description: "Capture-owned reference from see; must match snapshot when both are supplied."),
                "snapshot": SchemaBuilder.string(
                    description: "Snapshot ID from see or inspect_ui. Element scroll defaults to latest; " +
                        "coords requires an explicit pixel-backed snapshot or coordinate_reference."),
                "amount": SchemaBuilder.integer(
                    description: "Optional. Number of scroll ticks/lines. Default: 3.",
                    default: 3),
                "delay": SchemaBuilder.integer(
                    description: "Optional. Foreground-only delay between scroll ticks in milliseconds. Default: 0.",
                    default: 0),
                "smooth": SchemaBuilder.boolean(
                    description: "Optional. Use smooth synthetic scrolling; requires foreground=true.",
                    default: false),
                "method": SchemaBuilder.string(
                    description: "Optional. wheel (default) or keys. keys presses Page Up/Page Down (arrows for " +
                        "left/right) amount times (one page each) in the focused window; requires foreground=true; " +
                        "focus the window first (no on, coords or snapshot). Use it for remote-desktop windows, " +
                        "where wheel events may not reach the remote page.",
                    enum: ["wheel", "keys"]),
                MCPActionObservation.argumentName: MCPActionObservation.schemaProperty,
                "foreground": SchemaBuilder.boolean(
                    description: "Optional. Focus the target and allow global wheel events. Default: false.",
                    default: false),
            ],
            required: ["direction"])
    }

    public init(context: MCPToolContext = .shared) {
        self.context = context
    }

    @MainActor
    public func execute(arguments: ToolArguments) async throws -> ToolResponse {
        do {
            if let method = arguments.getString("method"), method != "wheel" {
                guard method == "keys" else {
                    throw ScrollToolValidationError("Invalid method '\(method)'. Use wheel or keys.")
                }
                return try await self.performKeyScroll(arguments: arguments)
            }
            let request = try self.parseRequest(arguments: arguments)
            return try await self.performScroll(request: request)
        } catch let error as ScrollToolValidationError {
            return MCPToolResponseMetadataProjector.preDispatchRefusalResponse(
                message: error.message,
                reason: error.refusalReason)
        } catch {
            self.logger.error("Scroll execution failed: \(error)")
            guard !(error is CancellationError) else {
                return ToolResponse.error("Failed to perform scroll: \(error.localizedDescription)")
            }
            return MCPToolResponseMetadataProjector.unknownCompletionResponse(action: "Scroll", error: error)
        }
    }

    /// Scrolls with Page Up/Page Down (or arrow keys sideways) sent to the focused window. Remote-desktop clients
    /// forward keys when wheel events do not reach the remote page.
    @MainActor
    private func performKeyScroll(arguments: ToolArguments) async throws -> ToolResponse {
        guard arguments.getBool("foreground") == true else {
            throw ScrollToolValidationError("method=keys sends key presses to the focused window; set foreground=true.")
        }
        // Keys go to the frontmost window; a selector for another window cannot be honoured, so refuse it.
        for key in ["on", "coords", "smooth", "snapshot", "coordinate_reference", "coordinate_space"]
            where arguments.getValue(for: key) != nil
        {
            throw ScrollToolValidationError("method=keys cannot be combined with \(key); focus the window first.")
        }
        guard let rawDirection = arguments.getString("direction"),
              let direction = self.parseScrollDirection(rawDirection)
        else { throw ScrollToolValidationError("Direction is required: up, down, left or right.") }
        let amount = try arguments.validatedInt("amount") ?? 3
        guard (1...50).contains(amount) else {
            throw ScrollToolValidationError("Amount must be between 1 and 50 for method=keys.")
        }
        let key = switch direction {
        case .up: "pageup"
        case .down: "pagedown"
        case .left: "left"
        case .right: "right"
        }
        // The press tool owns the key-sequence outcome contract: a refused or partial key stops the sequence and
        // keeps its dispatch evidence. Page keys cannot be confirmed, so a dispatched key counts as done.
        let pressArguments: [String: Value] = try [
            "keys": .array([.string(key)]),
            "count": .int(amount),
            "delay": .int(arguments.validatedInt("delay") ?? 0),
            "accept_dispatched": .bool(true),
            "foreground": .bool(true),
        ]
        let response = try await PressTool(context: self.context)
            .execute(arguments: ToolArguments(value: .object(pressArguments)))
        var meta = response.meta?.objectValue ?? [:]
        meta["method"] = .string("keys")
        meta["key"] = .string(key)
        return ToolResponse(content: response.content, isError: response.isError, meta: .object(meta))
    }

    // MARK: - Private Helpers

    private func parseScrollDirection(_ direction: String) -> ToolScrollDirection? {
        switch direction.lowercased() {
        case "up":
            .up
        case "down":
            .down
        case "left":
            .left
        case "right":
            .right
        default:
            nil
        }
    }

    private func getSnapshot(id: String?) async -> UISnapshot? {
        await self.context.uiSnapshots.getSnapshot(id: id)
    }

    private func parseRequest(arguments: ToolArguments) throws -> ScrollToolRequest {
        guard let directionString = arguments.getString("direction") else {
            throw ScrollToolValidationError("Direction is required")
        }

        guard let direction = self.parseScrollDirection(directionString) else {
            throw ScrollToolValidationError("Invalid direction. Must be one of: up, down, left, right")
        }

        let amount = try arguments.validatedInt("amount") ?? 3
        guard amount > 0 else {
            throw ScrollToolValidationError("Amount must be greater than 0")
        }
        guard amount <= 50 else {
            throw ScrollToolValidationError("Amount must be 50 or less to prevent excessive scrolling")
        }

        let foreground = arguments.getBool("foreground") ?? false
        let elementId = arguments.getString("on")
        let point: CGPoint?
        let coordinateSpace: CaptureCoordinateSpace
        let snapshotID: String?
        if let rawCoordinates = arguments.getValue(for: "coords") {
            for key in ["coordinate_space", "coordinate_reference", "snapshot"] {
                if arguments.getValue(for: key) != nil,
                   arguments.getString(key)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
                {
                    throw ScrollToolValidationError("\(key) must be a nonempty string when supplied with coords.")
                }
            }
            guard let raw = rawCoordinates.stringValue,
                  arguments.getValue(for: "on") == nil
            else {
                throw ScrollToolValidationError("coords must be a string and cannot be combined with on.")
            }
            let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
            guard parts.count == 2,
                  let x = Double(parts[0].trimmingCharacters(in: .whitespacesAndNewlines)),
                  let y = Double(parts[1].trimmingCharacters(in: .whitespacesAndNewlines)),
                  x.isFinite, y.isFinite
            else { throw ScrollToolValidationError("Invalid coords; use two finite numbers: x,y.") }
            point = CGPoint(x: x, y: y)
            guard let space = CaptureCoordinateSpace(rawValue: arguments
                .getString("coordinate_space") ?? "global_display_points")
            else {
                throw ScrollToolValidationError(
                    "Invalid coordinate_space. Use global_display_points, image_pixels, or normalized.")
            }
            coordinateSpace = space
            let reference = arguments.getString("coordinate_reference")
            if space.requiresReference, reference?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                throw ScrollToolValidationError("\(space.rawValue) coordinates require coordinate_reference from see.")
            }
            if let reference, let snapshot = arguments.getString("snapshot"), reference != snapshot {
                throw ScrollToolValidationError("snapshot and coordinate_reference must match when both are provided.")
            }
            snapshotID = reference ?? arguments.getString("snapshot")
            // Foreground global coordinates need no capture: the real cursor moves to the point.
            let needsSnapshot = !foreground || space.requiresReference || snapshotID != nil
            if needsSnapshot, snapshotID.flatMap({ SnapshotReference(rawValue: $0) }) == nil {
                throw ScrollToolValidationError(
                    "Coordinate scroll requires an explicit capture-owned snapshot or coordinate_reference from see.",
                    refusalReason: .targetUnavailable)
            }
        } else {
            guard arguments.getValue(for: "coordinate_space") == nil,
                  arguments.getValue(for: "coordinate_reference") == nil
            else { throw ScrollToolValidationError("coordinate_space and coordinate_reference require coords.") }
            point = nil
            coordinateSpace = .globalDisplayPoints
            snapshotID = arguments.getString("snapshot")
        }
        let delay = try arguments.validatedInt("delay") ?? 0
        let smooth = arguments.getBool("smooth") ?? false
        guard delay >= 0 else {
            throw ScrollToolValidationError("Delay must be zero or greater")
        }
        if point != nil, !foreground, smooth || delay != 0 {
            throw ScrollToolValidationError(
                "Background coordinate scroll supports neither smooth input nor a nonzero delay.")
        }
        guard foreground || elementId != nil || point != nil else {
            throw ScrollToolValidationError(
                "Background scroll requires 'on' or 'coords' from a fresh exact-window snapshot; " +
                    "set foreground=true to scroll at the physical pointer.")
        }
        guard foreground || (!smooth && delay == 0) else {
            throw ScrollToolValidationError(
                "smooth scrolling and a nonzero delay require foreground=true because they synthesize wheel events.")
        }

        return ScrollToolRequest(
            direction: direction,
            elementId: elementId,
            point: point,
            coordinateSpace: coordinateSpace,
            snapshotId: snapshotID,
            amount: amount,
            delay: delay,
            smooth: smooth,
            foreground: foreground)
    }

    @MainActor
    private func performScroll(request: ScrollToolRequest) async throws -> ToolResponse {
        let startTime = Date()
        if request.point != nil, !request.foreground,
           (self.context.automation as? any UIAutomationActionOutcomeProviding)?
            .supportsBackgroundCoordinateScroll != true
        {
            throw ScrollToolValidationError(
                "This execution host does not support background coordinate scroll; update and relaunch Peekaboo.",
                refusalReason: .runtimeIncompatible)
        }
        let target = try await self.resolveTargetDescription(request: request)
        let execution: ScrollExecution
        do {
            execution = try await self.context.snapshots.withSnapshotMutation(
                snapshotId: target.snapshotId,
                targetIdentity: target.expectedWindow.map { DesktopTargetIdentity(exactWindow: $0) },
                operation: { try await self.dispatchScroll(request: request, target: target) },
                outcome: { $0.resolution.outcome },
                fallbackRequiresFreshObservation: { $0.resolution.requiresFreshObservation })
        } catch let failure as DesktopActionFailure {
            return try await MCPDesktopActionFailureHandler.response(
                for: failure,
                uiSnapshots: self.context.uiSnapshots,
                snapshotID: target.snapshotId)
        }

        let resolution = execution.resolution
        let responseOutcome = resolution.outcome
        let invalidatedSnapshotId = await MCPDesktopActionSnapshotInvalidator.invalidate(
            uiSnapshots: self.context.uiSnapshots,
            snapshotID: target.snapshotId,
            mutationDispatched: resolution.mutationDispatched)
        let executionTime = Date().timeIntervalSince(startTime)
        let scrollDescription = request.smooth ? "smooth scroll" : "scroll"
        let duration = String(format: "%.2f", executionTime) + "s"
        let scrollRequest = "\(scrollDescription) \(request.direction) " +
            "(\(request.amount) ticks) \(target.description) in \(duration)"
        let message = if MCPDeliveredUnverifiedInput.matches(responseOutcome) {
            MCPDeliveredUnverifiedInput.message(dispatched: scrollRequest, verifying: "scroll")
        } else {
            ActionOutcomeHumanRenderer.statusLine(for: responseOutcome, operation: "Scroll") +
                "\nScroll request: \(scrollRequest)"
        }

        let summary = ToolEventSummary(
            targetApp: target.appName,
            actionDescription: request.smooth ? "Smooth scroll" : "Scroll",
            scrollDirection: request.direction.rawValue,
            scrollAmount: Double(request.amount),
            notes: target.description)
        var baseMeta: [String: Value] = [:]
        if execution.focusCompleted, responseOutcome == nil {
            baseMeta["effect"] = .string(DesktopActionOutcome.Effect.unverifiable.rawValue)
            baseMeta["mutation_dispatched"] = .bool(resolution.mutationDispatched)
            baseMeta["retry_safe"] = .bool(resolution.retrySafe)
            baseMeta["requires_fresh_observation"] = .bool(resolution.requiresFreshObservation)
        }
        if let invalidatedSnapshotId {
            baseMeta["invalidated_snapshot"] = .string(invalidatedSnapshotId)
        }
        let meta = try MCPToolResponseMetadataProjector.metadata(
            merging: baseMeta,
            outcome: responseOutcome)
        return ToolResponse.text(message, meta: ToolEventSummary.merge(summary: summary, into: meta))
    }

    @MainActor
    private func dispatchScroll(
        request: ScrollToolRequest,
        target: ScrollTargetDescription) async throws -> ScrollExecution
    {
        let automation = self.context.automation
        let setupFocusResult: MCPInteractionFocusResult? = if request.foreground {
            try await self.focusTargetIfNeeded(target)
        } else {
            nil
        }
        let serviceRequest = ScrollRequest(
            direction: request.direction,
            amount: request.amount,
            target: target.elementId,
            point: target.point,
            smooth: request.smooth,
            delay: request.delay,
            snapshotId: target.snapshotId,
            expectedWindow: target.expectedWindow,
            foreground: request.foreground)
        let actionResult: UIAutomationActionResult<Void>
        do {
            if let outcomeAutomation = automation as? any UIAutomationActionOutcomeProviding {
                actionResult = try await outcomeAutomation.scrollWithOutcome(serviceRequest)
            } else {
                actionResult = try await UIAutomationActionResult(
                    payload: automation.scroll(serviceRequest),
                    outcome: nil)
            }
            if let outcome = actionResult.outcome {
                _ = try UIAutomationActionResultSemantics.requireAcceptedOutcome(
                    outcome,
                    policy: MCPDeliveredUnverifiedInput.successPolicy(for: outcome),
                    operation: "Scroll",
                    targetReceipt: request.foreground ? nil : actionResult.actionTargetReceipt,
                    rejectedOutcomeMessage: "Scroll did not return a confirmed outcome.")
            }
        } catch let failure as DesktopActionFailure {
            throw setupFocusResult?.preservingFailure(failure, operation: "Scroll") ?? failure
        } catch {
            guard let setupFocusResult else { throw error }
            throw setupFocusResult.preservingFailure(error, operation: "Scroll")
        }

        var sequence = DesktopActionSequenceAccumulator()
        setupFocusResult?.record(into: &sequence)
        if let outcome = actionResult.outcome {
            sequence.record(.outcome(outcome))
        } else {
            sequence.record(.dispatched(
                route: nil,
                delivery: nil,
                unitCount: nil))
        }
        return ScrollExecution(
            focusCompleted: setupFocusResult != nil,
            resolution: sequence.successResolution())
    }

    @MainActor
    private func resolveTargetDescription(request: ScrollToolRequest) async throws -> ScrollTargetDescription {
        if let point = request.point, request.foreground, request.snapshotId == nil {
            return ScrollTargetDescription(
                elementId: nil,
                point: point,
                description: "at \(point.x),\(point.y) (cursor moved there, then restored)",
                appName: nil,
                snapshotId: nil,
                windowTitle: nil,
                windowID: nil,
                expectedWindow: nil)
        }
        if let point = request.point {
            guard let snapshot = await self.getSnapshot(id: request.snapshotId),
                  let path = await snapshot.screenshotPath,
                  !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                throw ScrollToolValidationError(
                    "Coordinate scroll requires a fresh pixel-backed exact-window snapshot from see.",
                    refusalReason: .targetUnavailable)
            }
            let authority: SnapshotTargetReceipt.CoordinateAuthority
            do {
                authority = try await snapshot.coordinateAuthority()
            } catch {
                throw ScrollToolValidationError(
                    "Coordinate reference lacks a complete exact-window receipt; capture the exact window again.",
                    refusalReason: .targetUnavailable)
            }
            let mapped: CGPoint
            do {
                mapped = try CaptureCoordinateMapper.globalPoint(
                    for: point, in: request.coordinateSpace, context: authority.context)
            } catch { throw ScrollToolValidationError(error.localizedDescription) }
            guard authority.target.bounds.contains(mapped) else {
                throw ScrollToolValidationError("Scroll coordinates are outside the captured target window.")
            }
            return ScrollTargetDescription(
                elementId: nil,
                point: mapped,
                description: "at \(mapped.x),\(mapped.y) in captured window \(authority.target.identity.windowID)",
                appName: snapshot.applicationName,
                snapshotId: snapshot.id,
                windowTitle: snapshot.windowTitle,
                windowID: authority.target.identity.windowID,
                expectedWindow: request.foreground ? nil : authority.target)
        }
        guard let elementId = request.elementId else {
            return ScrollTargetDescription(
                elementId: nil,
                point: nil,
                description: "at current mouse position",
                appName: nil,
                snapshotId: request.snapshotId,
                windowTitle: nil,
                windowID: nil,
                expectedWindow: nil)
        }

        guard let snapshot = await self.getSnapshot(id: request.snapshotId) else {
            throw ScrollToolValidationError(
                "No active snapshot. Run 'see' or 'inspect_ui' first to capture UI state.",
                refusalReason: .targetUnavailable)
        }

        guard let element = await snapshot.getElement(byId: elementId) else {
            throw ScrollToolValidationError(
                "Element '\(elementId)' not found in current snapshot. Run 'see' or 'inspect_ui' to update UI state.",
                refusalReason: .targetUnavailable)
        }
        guard !element.isOCRSemanticEvidence else {
            throw ScrollToolValidationError(OCRSemanticEvidencePolicy.interactionRefusalMessage)
        }

        let label = element.title ?? element.label ?? "untitled"
        let description = "on \(element.role): \(label)"
        let screenshotMetadata = await snapshot.screenshotMetadata
        let expectedWindow = try self.expectedBackgroundWindow(
            snapshot: snapshot,
            foreground: request.foreground)
        return ScrollTargetDescription(
            elementId: elementId,
            point: nil,
            description: description,
            appName: snapshot.applicationName,
            snapshotId: snapshot.id,
            windowTitle: snapshot.windowTitle,
            windowID: screenshotMetadata?.windowInfo?.windowID,
            expectedWindow: expectedWindow)
    }

    private func expectedBackgroundWindow(
        snapshot: UISnapshot,
        foreground: Bool) throws -> UIAutomationTarget.ExactWindow?
    {
        guard !foreground else { return nil }
        do {
            guard let exactWindow = try snapshot.targetReceipt().requireIdentity().exactWindow else {
                throw DesktopTargetIdentityError.incompleteExactWindow
            }
            return exactWindow
        } catch {
            throw ScrollToolValidationError(
                "Background scroll requires a complete capture-owned exact-window receipt. Run see and retry.",
                refusalReason: .targetUnavailable)
        }
    }

    @MainActor
    private func focusTargetIfNeeded(
        _ target: ScrollTargetDescription) async throws -> MCPInteractionFocusResult?
    {
        let interactionTarget: MCPInteractionTarget
        if let windowID = target.windowID {
            interactionTarget = try MCPInteractionTarget(
                app: nil,
                pid: nil,
                windowTitle: nil,
                windowIndex: nil,
                windowId: windowID)
        } else if let appName = target.appName {
            interactionTarget = try MCPInteractionTarget(
                app: appName,
                pid: nil,
                windowTitle: target.windowTitle,
                windowIndex: nil,
                windowId: nil)
        } else {
            return nil
        }
        return try await interactionTarget.focusResultIfRequested(windows: self.context.windows)
    }
}

private struct ScrollToolRequest {
    let direction: ToolScrollDirection
    let elementId: String?
    let point: CGPoint?
    let coordinateSpace: CaptureCoordinateSpace
    let snapshotId: String?
    let amount: Int
    let delay: Int
    let smooth: Bool
    let foreground: Bool
}

private struct ScrollTargetDescription {
    let elementId: String?
    let point: CGPoint?
    let description: String
    let appName: String?
    let snapshotId: String?
    let windowTitle: String?
    let windowID: Int?
    let expectedWindow: UIAutomationTarget.ExactWindow?
}

private struct ScrollExecution {
    let focusCompleted: Bool
    let resolution: DesktopActionSequenceAccumulator.Resolution
}

private typealias ScrollToolValidationError = ToolValidationError<ScrollTool>
