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

    let processIdentifier: pid_t?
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
        let pid = arguments.getValue(for: "pid")?.intValue
        guard pid != nil || arguments.getString("app")?.isEmpty == false else {
            throw VerifyStateInputError("exactly one of app or pid is required")
        }
        let timeout = arguments.getValue(for: "timeout_ms")?.intValue ?? 5000
        guard (100...Self.maximumTimeoutMilliseconds).contains(timeout) else {
            throw VerifyStateInputError("timeout_ms must be between 100 and 120000 for region predicates")
        }
        let stableSamples = arguments.getValue(for: "stable_samples")?.intValue ?? 2
        guard (1...10).contains(stableSamples) else {
            throw VerifyStateInputError("stable_samples must be between 1 and 10")
        }
        return try VerifyRegionRequest(
            processIdentifier: pid.flatMap { Int32(exactly: $0) },
            windowID: windowID,
            predicates: objects.map(Self.predicate),
            timeoutMilliseconds: timeout,
            stableSamples: stableSamples)
    }

    private static func predicate(_ object: [String: Value]) throws -> Predicate {
        guard let roiObject = object["roi"]?.objectValue,
              let x = roiObject["x"]?.doubleValue, let y = roiObject["y"]?.doubleValue,
              let width = roiObject["width"]?.doubleValue, let height = roiObject["height"]?.doubleValue,
              width > 0, height > 0, x >= 0, y >= 0
        else {
            throw VerifyStateInputError("region predicates need roi {x,y,width,height} in window points")
        }
        let roi = CGRect(x: x, y: y, width: width, height: height)
        if object["kind"]?.stringValue == "region_stable" {
            return .stable(roi: roi)
        }
        if let pattern = object["pattern"]?.stringValue {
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
    func verifyRegions(_ request: VerifyRegionRequest) async throws -> ToolResponse {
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

        while true {
            try Task.checkCancellation()
            guard let window = self.windowIdentityProvider(request.windowID) else {
                return response(.unknown, "Window \(request.windowID) is gone; region state is unknown.")
            }
            if let pid = request.processIdentifier, window.ownerProcessIdentifier != pid {
                return response(.unknown, "Window \(request.windowID) is not owned by PID \(pid).")
            }
            sampleCount += 1
            var allSatisfied = true
            for (index, predicate) in request.predicates.enumerated() {
                let rect = predicate.roi.offsetBy(dx: window.bounds.minX, dy: window.bounds.minY)
                switch predicate {
                case let .text(_, contains):
                    let text = try await probe.text(rect)
                    observedText[index] = String(text.prefix(500))
                    allSatisfied = allSatisfied && text.contains(contains)
                case let .pattern(_, regex, _):
                    let text = try await probe.text(rect)
                    observedText[index] = String(text.prefix(500))
                    let range = NSRange(text.startIndex..., in: text)
                    allSatisfied = allSatisfied && regex.firstMatch(in: text, range: range) != nil
                case .stable:
                    let current = try await probe.fingerprint(rect)
                    if let last = previous[index], !last.isChanged(comparedTo: current) {
                        identicalRuns[index, default: 1] += 1
                    } else {
                        identicalRuns[index] = 1
                    }
                    previous[index] = current
                    allSatisfied = allSatisfied && identicalRuns[index, default: 1] >= request.stableSamples
                }
            }
            if allSatisfied {
                return response(.satisfied, "Region predicates satisfied after \(sampleCount) sample(s).")
            }
            guard clock.now.advanced(by: VerifyRegionRequest.pollInterval) < deadline else {
                return response(
                    .unsatisfied,
                    "Region predicates not satisfied within \(request.timeoutMilliseconds) ms " +
                        "(\(sampleCount) samples).")
            }
            try await Task.sleep(for: VerifyRegionRequest.pollInterval)
        }
    }
}
