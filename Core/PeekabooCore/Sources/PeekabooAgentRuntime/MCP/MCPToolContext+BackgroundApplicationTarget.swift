import CoreGraphics
import Foundation
import PeekabooAutomationKit
import PeekabooFoundation
import TachikomaMCP

extension MCPToolContext {
    private enum BackgroundSnapshotTargetRequirement {
        case processIdentity
        case exactWindow

        init(toolName: String) {
            self = switch toolName {
            case "action", "set_value": .processIdentity
            default: .exactWindow
            }
        }
    }

    private struct BackgroundExactWindowSelectorKeys {
        let application: String
        let pid: String?
        let title: String
        let index: String
    }

    private struct BackgroundExactWindowSelector {
        let keys: BackgroundExactWindowSelectorKeys
        let selector: InteractionTargetSelector
    }

    @MainActor
    func backgroundTargetRevalidation(
        _ authorization: BackgroundTargetAuthorization,
        toolName: String) async throws -> ToolResponse?
    {
        guard let plan = authorization.targetPlan else { return nil }
        let planner = DesktopTargetPlanning.MutationAuthorityPlanner(
            applications: self.applications,
            windows: self.windows)
        do {
            let current = try await planner.revalidate(plan.mutationAuthority)
            let application = current.authority.application.application
            return self.executionPolicy.systemSurfaceRejection(
                toolName: toolName,
                applicationBundleIdentifier: application.bundleIdentifier,
                applicationName: application.name)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            let detail = plan.targetIdentity.exactWindow == nil
                ? "the selected application changed process generation before dispatch"
                : "the selected window changed identity or bounds before dispatch"
            return self.executionPolicy.unresolvedTargetRejection(
                toolName: toolName,
                detail: detail)
        }
    }

    @MainActor
    func backgroundSnapshotTargetPlan(
        toolName: String,
        snapshotID: String,
        mirroredSnapshot: UISnapshot,
        detectionResult: ElementDetectionResult,
        acceptsWindowSpaceShift: Bool = false) async throws -> AuthorizedDesktopTargetPlan
    {
        let mirroredReceipt = try mirroredSnapshot.targetReceipt()
        let mirroredIdentity = try mirroredReceipt.requireIdentity()
        if let mirroredName = Self.nonEmpty(mirroredReceipt.applicationName),
           let detectionName = Self.nonEmpty(detectionResult.metadata.windowContext?.applicationName),
           mirroredName.caseInsensitiveCompare(detectionName) != .orderedSame
        {
            throw DesktopTargetIdentityError.snapshotSourceMismatch
        }
        let identity: DesktopTargetIdentity
        switch BackgroundSnapshotTargetRequirement(toolName: toolName) {
        case .processIdentity where mirroredIdentity.exactWindow == nil:
            identity = try SnapshotTargetReceiptPlanner.assembleProcessIdentity(
                snapshotID: snapshotID,
                detectionResult: detectionResult,
                additionalEvidence: [.init(target: mirroredIdentity)],
                applicationName: mirroredReceipt.applicationName).receipt.requireIdentity()
        case .processIdentity, .exactWindow:
            guard mirroredIdentity.exactWindow != nil else {
                throw DesktopTargetIdentityError.incompleteExactWindow
            }
            identity = try SnapshotTargetReceiptPlanner.assemble(
                snapshotID: snapshotID,
                detectionResult: detectionResult,
                additionalEvidence: [.init(target: mirroredIdentity)],
                applicationName: mirroredReceipt.applicationName).receipt.requireIdentity()
        }
        let authority: DesktopTargetPlanning.ReceiptBoundMutationAuthorityPlan
        do {
            authority = try await self.receiptBoundMutationAuthority(for: identity)
        } catch DesktopTargetIdentityError.contradictoryWindowBounds {
            // Window ID, PID and process generation already agree (they are checked before bounds), so only the
            // live frame differs, e.g. while a just-launched app settles its window. Read it once more before
            // refusing; a frame that still differs is refused as before.
            try await Task.sleep(for: Self.windowFrameSettleDelay)
            authority = try await self.rebindingSettledWindowFrame(
                identity,
                snapshotID: snapshotID,
                acceptsWindowSpaceShift: acceptsWindowSpaceShift)
        }
        return AuthorizedDesktopTargetPlan(mutationAuthority: authority)
    }

    /// Same as `receiptBoundMutationAuthority(for:)`, but keeps the live window it read so a frame that still
    /// differs is refused with both frames. When `acceptsWindowSpaceShift` is set, a window that macOS now lists
    /// shifted to a Space that is not visible (`DesktopTargetPlanning.WindowSpaceShift`) is authorized as it is
    /// now: same window ID, owner process generation and size, with the snapshot's editor moved along with it.
    @MainActor
    private func rebindingSettledWindowFrame(
        _ identity: DesktopTargetIdentity,
        snapshotID: String,
        acceptsWindowSpaceShift: Bool) async throws -> DesktopTargetPlanning.ReceiptBoundMutationAuthorityPlan
    {
        let planner = DesktopTargetPlanning.MutationAuthorityPlanner(
            applications: self.applications,
            windows: self.windows)
        let live = try await planner.plan(
            selector: InteractionTargetSelector(
                processIdentifier: Int(identity.processIdentity.processIdentifier),
                windowID: identity.exactWindow?.identity.windowID),
            expectedProcessIdentity: identity.processIdentity)
        do {
            return try planner.bind(identity: identity, authority: live)
        } catch DesktopTargetIdentityError.contradictoryWindowBounds {
            if acceptsWindowSpaceShift,
               let snapshotWindow = identity.exactWindow,
               let liveWindow = live.window,
               let rebased = try DesktopTargetPlanning.WindowSpaceShift.rebasing(
                   snapshotWindow,
                   onto: liveWindow.identity,
                   liveIsOnScreen: liveWindow.selectionWindow.isOnScreen)
            {
                return try planner.bind(identity: DesktopTargetIdentity(exactWindow: rebased), authority: live)
            }
            throw SnapshotWindowFrameChanged(
                windowID: identity.exactWindow?.identity.windowID,
                snapshotID: snapshotID,
                capturedBounds: identity.exactWindow?.bounds,
                liveBounds: live.window?.identity.capturedBounds,
                liveIsOnScreen: live.window?.selectionWindow.isOnScreen,
                spacePlacement: Self.spacePlacementForFrameChange(
                    windowID: identity.exactWindow?.identity.windowID,
                    liveIsOnScreen: live.window?.selectionWindow.isOnScreen))
        }
    }

    /// The snapshot's window is still the same window of the same process, but its live frame no longer matches.
    struct SnapshotWindowFrameChanged: Error, CustomStringConvertible {
        let windowID: Int?
        let snapshotID: String
        var capturedBounds: CGRect?
        var liveBounds: CGRect?
        var liveIsOnScreen: Bool?
        /// Where the live window is when it is not on screen; a window on a hidden Space is listed at a shifted
        /// frame without having moved.
        var spacePlacement: WindowSpacePlacement?

        var description: String {
            var frames = "captured \(WindowIdentityDiagnostics.bounds(self.capturedBounds)), " +
                "now \(WindowIdentityDiagnostics.bounds(self.liveBounds))"
            if let placement = self.spacePlacement, placement.isOtherSpace {
                return "window \(self.windowID.map(String.init) ?? "?") is now on \(placement.spaceDescription), " +
                    "which no display shows, and macOS lists it there at another frame (\(frames)); it did not " +
                    "necessarily move. Snapshot '\(self.snapshotID)' no longer matches it: run `see` on the window " +
                    "again (it works on another Space) and use the new snapshot. Element clicks, `press` and " +
                    "`type` reach the window there."
            }
            if self.liveIsOnScreen == false {
                frames += ", not on screen"
            }
            return "window \(self.windowID.map(String.init) ?? "?") moved or resized after snapshot " +
                "'\(self.snapshotID)' was taken (\(frames)); run `see` again and use the new snapshot"
        }
    }

    /// The Space of a window whose frame no longer matches its snapshot, read only when it is not on screen.
    @MainActor
    static func spacePlacementForFrameChange(windowID: Int?, liveIsOnScreen: Bool?) -> WindowSpacePlacement? {
        guard liveIsOnScreen == false, let windowID, let id = CGWindowID(exactly: windowID) else { return nil }
        return WindowSpacePlacement.live(windowID: id)
    }

    /// Whether a background snapshot mutation may run on a window that only moved to another Space. Keyboard input
    /// and Accessibility element actions do not use window coordinates. Coordinate input (pixel-focus typing,
    /// clicks, scrolls, drags) is computed from the captured frame and is refused; `click` also stays refused
    /// because its leaf chooses between an Accessibility press and a coordinate click only at dispatch.
    static func acceptsWindowSpaceShift(toolName: String, arguments: ToolArguments) -> Bool {
        guard ["press", "type", "paste", "set_value", "action", "select_text"].contains(toolName) else {
            return false
        }
        return arguments.getValue(for: "coords") == nil && arguments.getValue(for: "coordinate_reference") == nil
    }

    /// Pause before re-reading a live window frame that disagreed with its snapshot.
    static let windowFrameSettleDelay: Duration = .milliseconds(250)

    @MainActor
    func receiptBoundMutationAuthority(
        for identity: DesktopTargetIdentity) async throws
        -> DesktopTargetPlanning.ReceiptBoundMutationAuthorityPlan
    {
        let planner = DesktopTargetPlanning.MutationAuthorityPlanner(
            applications: self.applications,
            windows: self.windows)
        return try await planner.bind(identity: identity)
    }

    struct BackgroundApplicationTargetSchema {
        let stringKeys: [String]
        let pidKeys: [String]
        let windowIDKeys: [String]
    }

    struct BackgroundTargetResolutionError: Error {
        let detail: String
        let code: StandardErrorCode?

        init(_ detail: String) {
            self.detail = detail
            self.code = nil
        }

        init(_ error: any Error) {
            self.detail = error.localizedDescription
            self.code = (error as? DesktopTargetPlanningError)?.desktopActionFailure.standardErrorCode
        }
    }

    static func backgroundApplicationTargetSchema(toolName: String) -> BackgroundApplicationTargetSchema? {
        // MCP window/space selectors encode a PID as app="PID:<n>"; unlike their CLI adapters they expose no pid key.
        switch toolName {
        case "app":
            BackgroundApplicationTargetSchema(stringKeys: ["name", "bundleId"], pidKeys: [], windowIDKeys: [])
        case "dialog", "paste", "type":
            BackgroundApplicationTargetSchema(
                stringKeys: ["app"],
                pidKeys: ["pid"],
                windowIDKeys: ["window_id"])
        case "window":
            BackgroundApplicationTargetSchema(stringKeys: ["app"], pidKeys: [], windowIDKeys: ["window_id"])
        case "menu":
            BackgroundApplicationTargetSchema(stringKeys: ["app"], pidKeys: [], windowIDKeys: [])
        case "space":
            BackgroundApplicationTargetSchema(stringKeys: ["app"], pidKeys: [], windowIDKeys: ["window_id"])
        default:
            nil
        }
    }

    /// A background `app launch` of an application that is not running has no process to pin. It is admitted
    /// without a target plan so the application service can cold-launch it without activation; the service
    /// re-checks the running state and falls back to the exact no-op if the app started in the meantime.
    /// The same holds for a launch that delivers documents (`open`) to an app that is not running.
    @MainActor
    func backgroundColdApplicationLaunchAuthorization(
        toolName: String,
        arguments: ToolArguments,
        schema: BackgroundApplicationTargetSchema) async throws -> BackgroundTargetAuthorization?
    {
        guard toolName == "app",
              MCPToolRequestSemantics.isSafeBackgroundApplicationLaunchNoOp(arguments) ||
              MCPToolRequestSemantics.isBackgroundApplicationDocumentOpen(arguments)
        else { return nil }
        let identifiers = try Self.applicationIdentifiers(arguments: arguments, schema: schema)
        guard identifiers.count == 1,
              let identifier = identifiers.first,
              !identifier.uppercased().hasPrefix("PID:"),
              try await !self.isApplicationRunningForLaunch(identifier)
        else { return nil }
        if let rejection = self.executionPolicy.systemSurfaceRejection(
            toolName: toolName,
            applicationBundleIdentifier: Self.nonEmpty(arguments.getString("bundleId")),
            applicationName: Self.nonEmpty(arguments.getString("name")))
        {
            return BackgroundTargetAuthorization(arguments: arguments, rejection: rejection, targetPlan: nil)
        }
        return BackgroundTargetAuthorization(arguments: arguments, rejection: nil, targetPlan: nil)
    }

    /// `app launch` by a name that a regular app shares with accessory or background helpers (Chrome's
    /// alert-notification helper is also called "Google Chrome") is pinned to the one regular app by PID before
    /// authorization. Mutation planning stays fail-closed for such ties; this applies to launch only, where the
    /// request names the app the user sees. Several regular matches are left alone and refused with their PIDs.
    func launchArgumentsPinningSharedName(toolName: String, arguments: ToolArguments) async -> ToolArguments {
        guard toolName == "app",
              MCPToolRequestSemantics.isSafeBackgroundApplicationLaunchNoOp(arguments) ||
              MCPToolRequestSemantics.isBackgroundApplicationDocumentOpen(arguments),
              Self.nonEmpty(arguments.getString("bundleId")) == nil,
              let name = Self.nonEmpty(arguments.getString("name")),
              !name.uppercased().hasPrefix("PID:"),
              let applications = try? await self.applications.listApplications().data.applications
        else { return arguments }
        let candidates = applications.map(ApplicationIdentifierMatcher.Candidate.init)
        guard let resolution = try? ApplicationIdentifierMatcher.resolution(for: name, in: candidates),
              resolution.hasWinningTie,
              resolution.matchKind != .fuzzyNameOrExecutable
        else { return arguments }
        let winners = candidates.filter {
            ApplicationIdentifierMatcher.matchKind(for: $0, identifier: name) == resolution.matchKind
        }
        let regular = winners.filter(\.isRegularApplication)
        guard regular.count == 1, let app = regular.first, winners.count > 1 else { return arguments }
        var pinned = arguments.rawDictionary
        pinned["name"] = "PID:\(app.processIdentifier)"
        return ToolArguments(raw: pinned)
    }

    /// A name shared by several running instances must reach the caller as that ambiguity, with the PIDs to
    /// choose from, instead of the generic "could not be validated" refusal.
    @MainActor
    private func isApplicationRunningForLaunch(_ identifier: String) async throws -> Bool {
        do {
            return try await self.applications.isApplicationRunning(identifier: identifier)
        } catch let error as PeekabooError {
            guard case .ambiguousAppIdentifier = error else { throw error }
            throw BackgroundTargetResolutionError(
                "\(error.localizedDescription). Pass name as PID:<n> to pick one running instance.")
        }
    }

    @MainActor
    func backgroundExactWindowTargetAuthorization(
        toolName: String,
        arguments: ToolArguments) async throws -> BackgroundTargetAuthorization?
    {
        guard let selector = try Self.backgroundExactWindowSelector(
            toolName: toolName,
            arguments: arguments)
        else { return nil }

        let planner = DesktopTargetPlanning.MutationAuthorityPlanner(
            applications: self.applications,
            windows: self.windows)
        let authority: DesktopTargetPlanning.MutationAuthorityPlan
        do {
            let automaticSelection: DesktopTargetPlanning.WindowSelectionPolicy =
                toolName == "window" && arguments.getString("action")?.lowercased() == "restore"
                    ? .preferredMutationWindow(.restore)
                    : .preferredMutationWindow(.general)
            authority = try await planner.plan(
                selector: selector.selector,
                requirement: .exactWindow(automaticSelection: automaticSelection))
        } catch {
            throw BackgroundTargetResolutionError(error)
        }
        guard let windowPlan = authority.window else {
            throw BackgroundTargetResolutionError(
                "background \(toolName) did not resolve one exact window authority")
        }
        let application = authority.application.application
        if let rejection = self.executionPolicy.systemSurfaceRejection(
            toolName: toolName,
            applicationBundleIdentifier: application.bundleIdentifier,
            applicationName: application.name)
        {
            return BackgroundTargetAuthorization(arguments: arguments, rejection: rejection, targetPlan: nil)
        }

        var pinned = Self.argumentsPinnedToProcess(
            arguments,
            toolName: toolName,
            processIdentifier: authority.application.processIdentity.processIdentifier).rawDictionary
        pinned["window_id"] = windowPlan.identity.windowID
        pinned.removeValue(forKey: selector.keys.title)
        pinned.removeValue(forKey: selector.keys.index)
        let boundAuthority = try planner.bind(authority: authority)
        return BackgroundTargetAuthorization(
            arguments: ToolArguments(raw: pinned),
            rejection: nil,
            targetPlan: AuthorizedDesktopTargetPlan(mutationAuthority: boundAuthority))
    }

    private static func backgroundExactWindowSelector(
        toolName: String,
        arguments: ToolArguments) throws -> BackgroundExactWindowSelector?
    {
        guard let keys = self.backgroundExactWindowSelectorKeys(toolName: toolName, arguments: arguments) else {
            return nil
        }
        let applicationSelector = self.strictString(arguments, key: keys.application)
        let titleSelector = self.strictString(arguments, key: keys.title)
        guard !applicationSelector.isInvalid else {
            throw BackgroundTargetResolutionError("app must be a nonempty application identifier")
        }
        guard !titleSelector.isInvalid else {
            throw BackgroundTargetResolutionError("\(keys.title) must be a nonempty window title")
        }

        let pid = try keys.pid.flatMap { try arguments.validatedInt($0) }
        let windowID = try arguments.validatedInt("window_id")
        let windowIndex = try arguments.validatedInt(keys.index)
        let selector = InteractionTargetSelector(
            applicationIdentifier: applicationSelector.value,
            processIdentifier: pid,
            windowID: windowID,
            windowTitle: titleSelector.value,
            windowIndex: windowIndex)
        try self.validateBackgroundInteractionSelector(selector, keys: keys)
        if toolName == "paste", !selector.hasWindowInput {
            return nil
        }
        guard windowID != nil || applicationSelector.value != nil || pid != nil else {
            throw BackgroundTargetResolutionError(
                "background window mutation requires an application or exact window_id owner")
        }
        return BackgroundExactWindowSelector(
            keys: keys,
            selector: selector)
    }

    private static func validateBackgroundInteractionSelector(
        _ selector: InteractionTargetSelector,
        keys: BackgroundExactWindowSelectorKeys) throws
    {
        do {
            try selector.validate(policy: .interaction)
        } catch let error as InteractionTargetSelector.ValidationError {
            let detail = switch error {
            case .applicationAndProcessIdentifier:
                "app and pid are mutually exclusive"
            case .multipleWindowSelectors:
                "window_id, \(keys.title), and \(keys.index) are mutually exclusive"
            case .windowSelectorRequiresApplication:
                "background window mutation requires an application or exact window_id owner"
            case .invalidProcessIdentifier:
                "pid must be a valid positive process identifier"
            case .invalidWindowID:
                "window_id must be a valid positive WindowServer identifier"
            case .invalidWindowIndex:
                "\(keys.index) must be zero or greater"
            case .conflictingProcessIdentifiers,
                 .invalidApplicationProcessIdentifier,
                 .missingTarget,
                 .emptyApplication,
                 .emptyWindowTitle:
                preconditionFailure("Interaction policy does not emit \(error)")
            }
            throw BackgroundTargetResolutionError(detail)
        }
    }

    private static func backgroundExactWindowSelectorKeys(
        toolName: String,
        arguments: ToolArguments) -> BackgroundExactWindowSelectorKeys?
    {
        switch (toolName, arguments.getString("action")?.lowercased()) {
        case let ("window", action?) where action != "list":
            BackgroundExactWindowSelectorKeys(application: "app", pid: nil, title: "title", index: "index")
        case ("space", "move-window"):
            BackgroundExactWindowSelectorKeys(
                application: "app",
                pid: nil,
                title: "window_title",
                index: "window_index")
        case ("paste", _):
            BackgroundExactWindowSelectorKeys(
                application: "app",
                pid: "pid",
                title: "window_title",
                index: "window_index")
        default:
            nil
        }
    }

    static func applicationIdentifiers(
        arguments: ToolArguments,
        schema: BackgroundApplicationTargetSchema) throws -> [String]
    {
        var identifiers: [String] = []
        var stringSelectors: [String] = []
        for key in schema.stringKeys {
            let selector = Self.strictString(arguments, key: key)
            guard !selector.isInvalid else {
                throw BackgroundTargetResolutionError("\(key) must be a nonempty application identifier")
            }
            if let value = selector.value {
                identifiers.append(value)
                stringSelectors.append(value)
            }
        }
        var processIdentifiers: [Int] = []
        for key in schema.pidKeys {
            if let pid = try arguments.validatedInt(key) {
                identifiers.append("PID:\(pid)")
                processIdentifiers.append(pid)
            }
        }
        if schema.stringKeys.count == 1, schema.pidKeys.count == 1 {
            let selector = InteractionTargetSelector(
                applicationIdentifier: stringSelectors.first,
                processIdentifier: processIdentifiers.first)
            try self.validateBackgroundInteractionSelector(
                selector,
                keys: BackgroundExactWindowSelectorKeys(
                    application: schema.stringKeys[0],
                    pid: schema.pidKeys[0],
                    title: "window_title",
                    index: "window_index"))
        }
        return identifiers
    }

    func windowTargetIdentities(
        arguments: ToolArguments,
        keys: [String]) async throws -> [DesktopTargetIdentity]
    {
        var identities: [DesktopTargetIdentity] = []
        for key in keys {
            guard let windowID = try arguments.validatedInt(key) else { continue }
            try Self.validateBackgroundInteractionSelector(
                InteractionTargetSelector(windowID: windowID),
                keys: BackgroundExactWindowSelectorKeys(
                    application: "app",
                    pid: "pid",
                    title: "window_title",
                    index: "window_index"))
            let windows: [ServiceWindowInfo]
            do {
                windows = try await self.windows.listWindows(target: .windowId(windowID))
            } catch {
                throw BackgroundTargetResolutionError("window_id owner could not be resolved before dispatch")
            }
            guard windows.count == 1, let window = windows.first else {
                throw BackgroundTargetResolutionError(
                    "window_id does not identify exactly one window")
            }
            do {
                try identities.append(DesktopTargetIdentity(
                    exactWindow: UIAutomationTarget.ExactWindow(window: window)))
            } catch {
                throw BackgroundTargetResolutionError(
                    "window_id does not identify one generation-pinned exact window with immutable bounds")
            }
        }
        return identities
    }

    @MainActor
    func resolveApplicationAuthorities(
        _ identifiers: [String]) async throws -> [DesktopTargetPlanning.ReceiptBoundMutationAuthorityPlan]
    {
        let planner = DesktopTargetPlanning.MutationAuthorityPlanner(
            applications: self.applications,
            windows: self.windows)
        do {
            var resolved: [DesktopTargetPlanning.ReceiptBoundMutationAuthorityPlan] = []
            var expectedIdentity: ApplicationProcessIdentity?
            for identifier in identifiers {
                let authority = try await planner.plan(
                    selector: InteractionTargetSelector(applicationIdentifier: identifier),
                    expectedProcessIdentity: expectedIdentity)
                expectedIdentity = authority.application.processIdentity
                try resolved.append(planner.bind(authority: authority))
            }
            return resolved
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw BackgroundTargetResolutionError(error)
        }
    }

    static func validatedProcessIdentity(
        applications: [ServiceApplicationInfo],
        windowProcessIdentities: [ApplicationProcessIdentity]) throws -> ApplicationProcessIdentity
    {
        guard Set(applications.map(\.processIdentifier)).count == 1 else {
            throw BackgroundTargetResolutionError(
                "the supplied application and window selectors identify different owners")
        }
        let identities = applications.compactMap { application -> ApplicationProcessIdentity? in
            guard let processStartIdentity = application.processStartIdentity else { return nil }
            return ApplicationProcessIdentity(
                processIdentifier: application.processIdentifier,
                processStartIdentity: processStartIdentity)
        }
        guard identities.count == applications.count,
              let identity = identities.first,
              identities.allSatisfy({ $0 == identity }),
              windowProcessIdentities.allSatisfy({ $0 == identity })
        else {
            throw BackgroundTargetResolutionError(
                "the selected owner has no stable process-generation receipt")
        }
        return identity
    }

    static func argumentsPinnedToProcess(
        _ arguments: ToolArguments,
        toolName: String,
        processIdentifier: Int32) -> ToolArguments
    {
        var pinned = arguments.rawDictionary
        switch toolName {
        case "app":
            pinned["name"] = "PID:\(processIdentifier)"
            pinned.removeValue(forKey: "bundleId")
        case "dialog", "paste", "type":
            pinned["pid"] = Int(processIdentifier)
            pinned.removeValue(forKey: "app")
        case "menu", "space", "window":
            pinned["app"] = "PID:\(processIdentifier)"
        default:
            break
        }
        return ToolArguments(raw: pinned)
    }
}
