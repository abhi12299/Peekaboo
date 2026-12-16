import CoreGraphics
import Foundation
import MCP
import PeekabooAutomationKit
import PeekabooFoundation
import TachikomaMCP

/// Region predicates for pixel-only windows: OCR text in a region, or a region that stops changing.
/// `roi` is in window points from the window's top-left, which equal the image pixels of a 1x window capture.
struct VerifyRegionRequest {
    enum Predicate {
        case text(roi: CGRect, contains: String)
        case pattern(roi: CGRect, regex: NSRegularExpression, source: String)
        case stable(roi: CGRect)

        var roi: CGRect {
            switch self {
            case let .text(roi, _), let .pattern(roi, _, _), let .stable(roi): roi
            }
        }
    }

    static let regionKinds: Set<String> = ["region_text", "region_stable"]
    static let maximumTimeoutMilliseconds = 120_000
    static let pollInterval: Duration = .milliseconds(250)

    enum Owner: Equatable {
        case pid(pid_t)
        case app(String)
    }

    let owner: Owner
    let windowID: CGWindowID
    let predicates: [Predicate]
    let timeoutMilliseconds: Int
    let stableSamples: Int

    /// nil when the request has no region predicate; throws when region and accessibility predicates are mixed.
    static func parse(arguments: ToolArguments) throws -> VerifyRegionRequest? {
        guard case let .array(values)? = arguments.getValue(for: "predicates") else { return nil }
        let objects = values.compactMap(\.objectValue)
        let kinds = objects.map { $0["kind"]?.stringValue ?? "" }
        let regionCount = kinds.count(where: { Self.regionKinds.contains($0) })
        guard regionCount > 0 else { return nil }
        guard regionCount == values.count else {
            throw VerifyStateInputError(
                "region_text and region_stable cannot be mixed with accessibility predicates; call verify_state " +
                    "once for each kind")
        }
        guard (1...8).contains(values.count) else {
            throw VerifyStateInputError("predicates must contain between 1 and 8 AND predicates")
        }
        guard let rawWindowID = arguments.getValue(for: "window_id")?.intValue, rawWindowID > 0,
              let windowID = CGWindowID(exactly: rawWindowID)
        else {
            throw VerifyStateInputError("region predicates need window_id: the exact window the roi is inside")
        }
        let app = arguments.getString("app")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawPID = arguments.getValue(for: "pid")
        let owner: Owner
        switch (app?.isEmpty == false ? app : nil, rawPID) {
        case let (app?, nil):
            owner = .app(app)
        case let (nil, value?):
            guard let pid = value.intValue.flatMap({ Int32(exactly: $0) }), pid > 0 else {
                throw VerifyStateInputError("pid must be a positive process identifier")
            }
            owner = .pid(pid)
        default:
            throw VerifyStateInputError("exactly one of app or pid is required")
        }
        for name in ["window_title", "window_index"] where arguments.getValue(for: name) != nil {
            throw VerifyStateInputError("region predicates take window_id only; \(name) cannot be combined with it")
        }
        if arguments.getBool("final_screenshot") == true {
            throw VerifyStateInputError(
                "final_screenshot is not supported with region predicates; call see or image afterwards")
        }
        let timeout = arguments.getValue(for: "timeout_ms")?.intValue ?? 5000
        guard (100...Self.maximumTimeoutMilliseconds).contains(timeout) else {
            throw VerifyStateInputError("timeout_ms must be between 100 and 120000 for region predicates")
        }
        let stableSamples = arguments.getValue(for: "stable_samples")?.intValue ?? 2
        guard (1...10).contains(stableSamples) else {
            throw VerifyStateInputError("stable_samples must be between 1 and 10")
        }
        if kinds.contains("region_stable"), stableSamples < 2 {
            throw VerifyStateInputError("region_stable needs stable_samples of at least 2: one frame proves nothing")
        }
        return try VerifyRegionRequest(
            owner: owner,
            windowID: windowID,
            predicates: objects.map(Self.predicate),
            timeoutMilliseconds: timeout,
            stableSamples: stableSamples)
    }

    private static func predicate(_ object: [String: Value]) throws -> Predicate {
        guard let roiObject = object["roi"]?.objectValue,
              let x = roiObject["x"]?.doubleValue, let y = roiObject["y"]?.doubleValue,
              let width = roiObject["width"]?.doubleValue, let height = roiObject["height"]?.doubleValue,
              [x, y, width, height].allSatisfy(\.isFinite), width > 0, height > 0, x >= 0, y >= 0
        else {
            throw VerifyStateInputError("region predicates need roi {x,y,width,height} in window points")
        }
        let roi = CGRect(x: x, y: y, width: width, height: height)
        if object["kind"]?.stringValue == "region_stable" {
            return .stable(roi: roi)
        }
        if let pattern = object["pattern"]?.stringValue {
            guard object["text"] == nil else {
                throw VerifyStateInputError("region_text takes text or pattern, not both")
            }
            guard !pattern.isEmpty else {
                throw VerifyStateInputError("pattern must not be empty")
            }
            do {
                return try .pattern(roi: roi, regex: NSRegularExpression(pattern: pattern), source: pattern)
            } catch {
                throw VerifyStateInputError("pattern is not a valid regular expression")
            }
        }
        guard let text = object["text"]?.stringValue, !text.isEmpty else {
            throw VerifyStateInputError("region_text needs text (substring) or pattern (regular expression)")
        }
        return .text(roi: roi, contains: text)
    }
}

extension Value {
    fileprivate var doubleValue: Double? {
        switch self {
        case let .int(value): Double(value)
        case let .double(value): value
        default: nil
        }
    }
}

@MainActor
extension VerifyStateTool {
    /// Samples capture the exact window and crop the roi from it, so a window on top cannot supply the text or
    /// the stable pixels, and a window partly off the display still works. The owner process is pinned across
    /// samples, and a sample that ends after the deadline does not count.
    func verifyRegions(_ request: VerifyRegionRequest) async throws -> ToolResponse {
        let progress = RegionPollProgress()
        let startedAt = ContinuousClock.now
        do {
            // timeout_ms bounds the whole call, including a capture, OCR or app lookup that stalls.
            // The runner works in a detached task, which does not inherit task-local values.
            let recognizer = MCPScreenRegionProbe.ocrRecognizer
            return try await VerifyStateDeadlineRunner.run(seconds: Double(request.timeoutMilliseconds) / 1000) {
                try await MCPScreenRegionProbe.$ocrRecognizer.withValue(recognizer) {
                    try await self.verifyRegionsWithinDeadline(request, progress: progress)
                }
            }
        } catch VerifyStateDeadlineError.timedOut {
            let samples = await progress.sampleCount
            let elapsed = startedAt.duration(to: .now).components
            return ToolResponse.text(
                "Region predicates not satisfied within \(request.timeoutMilliseconds) ms (\(samples) samples).",
                meta: .object([
                    "status": .string(VerifyStateStatus.unsatisfied.rawValue),
                    "sample_count": .int(samples),
                    "elapsed_ms": .int(Int(elapsed.seconds) * 1000 +
                        Int(elapsed.attoseconds / 1_000_000_000_000_000)),
                    "window_id": .int(Int(request.windowID)),
                ]))
        }
    }

    private func verifyRegionsWithinDeadline(
        _ request: VerifyRegionRequest,
        progress: RegionPollProgress) async throws -> ToolResponse
    {
        let clock = ContinuousClock()
        let startedAt = clock.now
        let deadline = startedAt.advanced(by: .milliseconds(request.timeoutMilliseconds))
        let probe = MCPScreenRegionProbe(screenCapture: self.context.screenCapture)
        var sampleCount = 0
        var previous: [Int: PixelFingerprint] = [:]
        var identicalRuns: [Int: Int] = [:]
        var observedText: [Int: String] = [:]

        func elapsedMilliseconds() -> Int {
            let elapsed = startedAt.duration(to: clock.now).components
            return Int(elapsed.seconds) * 1000 + Int(elapsed.attoseconds / 1_000_000_000_000_000)
        }

        func remainingSeconds() -> Double {
            let remaining = clock.now.duration(to: deadline).components
            return Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
        }

        func response(_ status: VerifyStateStatus, _ message: String) -> ToolResponse {
            var meta: [String: Value] = [
                "status": .string(status.rawValue),
                "sample_count": .int(sampleCount),
                "elapsed_ms": .int(elapsedMilliseconds()),
                "window_id": .int(Int(request.windowID)),
            ]
            if !observedText.isEmpty {
                meta["observed_text"] = .array(observedText.sorted { $0.key < $1.key }.map { .string($0.value) })
            }
            return ToolResponse.text(message, meta: .object(meta))
        }

        // OCR that fails at the deadline (it got only the time left) means time ran out, not unknown state.
        func unreadable() -> ToolResponse {
            if remainingSeconds() <= 0.25 {
                return response(
                    .unsatisfied,
                    "Region predicates not satisfied within \(request.timeoutMilliseconds) ms " +
                        "(\(sampleCount) samples).")
            }
            return response(.unknown, "The region could not be read.")
        }

        let pid: pid_t
        switch request.owner {
        case let .pid(value):
            pid = value
        case let .app(identifier):
            do {
                pid = try await self.context.applications.findApplication(identifier: identifier).processIdentifier
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return response(.unknown, "App \(identifier) is not running; region state is unknown.")
            }
        }
        guard let pinnedGeneration = self.processStartIdentityProvider(pid) else {
            return response(.unknown, "Process \(pid) has no readable generation; region state is unknown.")
        }

        while true {
            try Task.checkCancellation()
            guard remainingSeconds() > 0 else {
                return response(
                    .unsatisfied,
                    "Region predicates not satisfied within \(request.timeoutMilliseconds) ms " +
                        "(\(sampleCount) samples).")
            }
            guard let window = self.windowIdentityProvider(request.windowID) else {
                return response(.unknown, "Window \(request.windowID) is gone; region state is unknown.")
            }
            guard window.ownerProcessIdentifier == pid,
                  self.processStartIdentityProvider(pid) == pinnedGeneration
            else {
                return response(.unknown, "Window \(request.windowID) is not owned by PID \(pid).")
            }
            guard window.isOnScreen else {
                return response(.unknown, "Window \(request.windowID) is not on screen; region state is unknown.")
            }
            let windowSize = window.bounds.size
            if let outside = request.predicates.first(where: {
                !CGRect(origin: .zero, size: windowSize).contains($0.roi)
            }) {
                return ToolResponse.error(
                    "roi \(outside.roi) is outside window \(request.windowID) " +
                        "(\(Int(windowSize.width))x\(Int(windowSize.height)) pt).")
            }
            sampleCount += 1
            await progress.record(sampleCount)
            let image: CGImage
            let receiptBounds: CGRect?
            do {
                (image, receiptBounds) = try await probe.windowCapture(request.windowID)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return response(
                    .unknown,
                    "Window \(request.windowID) could not be captured: \(error.localizedDescription)")
            }
            // The roi is mapped with the size read before the capture: a window that moved, resized or changed
            // owner meanwhile gives a frame that does not count.
            // The capture's own bounds, when reported, and its proportions must fit the window too: it may have
            // changed and changed back while the frame was taken.
            guard let after = self.windowIdentityProvider(request.windowID),
                  after.bounds == window.bounds, after.ownerProcessIdentifier == pid,
                  receiptBounds.map({ $0.size == window.bounds.size }) ?? true,
                  MCPScreenRegionProbe.image(image, fits: window.bounds.size),
                  self.processStartIdentityProvider(pid) == pinnedGeneration
            else {
                previous.removeAll()
                identicalRuns.removeAll()
                continue
            }
            var allSatisfied = true
            for (index, predicate) in request.predicates.enumerated() {
                guard let region = MCPScreenRegionProbe.crop(image, windowSize: windowSize, roi: predicate.roi) else {
                    return response(.unknown, "The roi could not be cut from the window capture.")
                }
                switch predicate {
                case let .text(_, contains):
                    guard let text = try await self.regionText(region, probe: probe, seconds: remainingSeconds())
                    else { return unreadable() }
                    observedText[index] = String(text.prefix(500))
                    allSatisfied = allSatisfied && text.contains(contains)
                case let .pattern(_, regex, _):
                    guard let text = try await self.regionText(region, probe: probe, seconds: remainingSeconds())
                    else { return unreadable() }
                    observedText[index] = String(text.prefix(500))
                    let range = NSRange(text.startIndex..., in: text)
                    allSatisfied = allSatisfied && regex.firstMatch(in: text, range: range) != nil
                case .stable:
                    guard let current = PixelFingerprint(image: region) else {
                        return response(.unknown, "The region could not be decoded.")
                    }
                    if let last = previous[index], !last.isChanged(comparedTo: current) {
                        identicalRuns[index, default: 1] += 1
                    } else {
                        identicalRuns[index] = 1
                    }
                    previous[index] = current
                    allSatisfied = allSatisfied && identicalRuns[index, default: 1] >= request.stableSamples
                }
            }
            // A sample that ends after the deadline does not count.
            if allSatisfied, remainingSeconds() >= 0 {
                return response(.satisfied, "Region predicates satisfied after \(sampleCount) sample(s).")
            }
            let remaining = remainingSeconds()
            guard remaining > 0 else { continue }
            try await Task.sleep(for: min(VerifyRegionRequest.pollInterval, .seconds(remaining)))
        }
    }

    /// OCR with only the time left; nil when the read fails or runs out of time.
    private func regionText(_ region: CGImage, probe: MCPScreenRegionProbe, seconds: Double) async throws -> String? {
        guard seconds > 0 else { return nil }
        do {
            return try await probe.text(of: region, timeoutSeconds: min(OCRService.defaultTimeoutSeconds, seconds))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }
}

/// Samples taken so far, readable after the hard deadline ends the poll.
actor RegionPollProgress {
    private(set) var sampleCount = 0

    func record(_ count: Int) {
        self.sampleCount = count
    }
}
