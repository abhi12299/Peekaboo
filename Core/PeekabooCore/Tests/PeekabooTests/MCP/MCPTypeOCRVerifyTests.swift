import Foundation
import PeekabooAutomationKit
import PeekabooFoundation
import TachikomaMCP
import Testing
@testable import PeekabooAgentRuntime

/// Long lines typed into a remote desktop can arrive scrambled. verify=ocr reads the region back after typing and
/// reports a mismatch before the agent presses Enter.
@MainActor
@Suite(.serialized)
struct MCPTypeOCRVerifyTests {
    /// The typed text must end the current (last) line: a longer line, a garbled line under an old matching
    /// one, or a scrambled line is a mismatch. A line the terminal wrapped still matches.
    @Test(arguments: [
        ("PS C:\\> echo pypi", false),
        ("PS C:\\> echo pypi done", true),
        ("PS C:\\> cho pypiech", true),
        ("PS C:\\> echo pypi\nPS C:\\> cho pypiech", true),
        ("PS C:\\> echo py\npi", false),
    ])
    func `ocr verify accepts only the typed text at the end of the current line`(
        observed: String,
        mismatch: Bool) async throws
    {
        let automation = PacingRecordingTypeAutomation(accessibilityGranted: true)
        let capture = SequencedAreaCaptureService([RegionTestImages.png()])
        let context = await MCPToolTestHelpers.makeContext(automation: automation, screenCapture: capture)

        // The first read is the line before typing (the prompt), the second the line after.
        let response = try await MCPScreenRegionProbe.$ocrRecognizer.withValue(QueuedOCR(["PS C:\\>", observed])) {
            try await TypeTool(context: context).execute(arguments: ToolArguments(raw: [
                "text": "echo pypi",
                "foreground": true,
                "roi": "10,10,600,30",
                "verify": "ocr",
            ]))
        }

        #expect(response.isError == mismatch)
        #expect(response.meta?.objectValue?["ocr_match"] == .bool(!mismatch))
        #expect(automation.typeActionsCallCount == 1)
    }

    /// The OCR read-back is evidence. When it fails after typing, the text was still sent: say so, keep the
    /// type metadata, and leave ocr_match unknown.
    @Test
    func `a failed ocr read back after typing says the text was dispatched`() async throws {
        let automation = PacingRecordingTypeAutomation(accessibilityGranted: true)
        let capture = SequencedAreaCaptureService([RegionTestImages.png()])
        capture.failingCaptures = [1]
        let context = await MCPToolTestHelpers.makeContext(automation: automation, screenCapture: capture)

        let response = try await TypeTool(context: context).execute(arguments: ToolArguments(raw: [
            "text": "echo pypi",
            "foreground": true,
            "roi": "10,10,600,30",
            "verify": "ocr",
        ]))

        #expect(response.isError)
        let text = response.content.compactMap { content -> String? in
            if case let .text(text, _, _) = content { return text }
            return nil
        }.joined()
        #expect(text.contains("was dispatched"))
        let meta = try #require(response.meta?.objectValue)
        #expect(meta["ocr_match"] == .null)
        #expect(meta["characters_typed"] != nil)
        #expect(automation.typeActionsCallCount == 1)
    }

    /// After typing, the current line must be the line read before typing plus exactly the typed text (or the
    /// typed text alone, as in an emptied field). Nothing is guessed about prompts: another command in front, a
    /// comment marker, or a missing space between words fails. A trailing caret glyph is ignored only when the
    /// line before typing showed the same glyph: otherwise it may be a real character.
    @Test(arguments: [
        LineCase(before: ["PS C:\\>"], after: ["PS C:\\> echo one"], typed: "echo one", matches: true),
        LineCase(before: ["C:\\>_"], after: ["C:\\>echo one_"], typed: "echo one", matches: true),
        LineCase(before: [], after: ["echo one"], typed: "echo one", matches: true),
        LineCase(before: ["user@vdi:~$ █"], after: ["user@vdi:~$ echo one█"], typed: "echo one", matches: true),
        LineCase(before: ["PS C:\\>"], after: ["PS C:\\> echo one_"], typed: "echo one", matches: false),
        LineCase(before: ["PS C:\\>"], after: ["PS C:\\> echo one |"], typed: "echo one", matches: false),
        LineCase(before: ["PS C:\\>"], after: ["PS C:\\> echo py", "pi"], typed: "echo pypi", matches: true),
        LineCase(before: ["PS C:\\> git commit"], after: ["PS C:\\> git commit -m x"], typed: " -m x", matches: true),
        LineCase(before: ["PS C:\\>"], after: ["PS C:\\> echo two # echo one"], typed: "echo one", matches: false),
        LineCase(before: ["PS C:\\>"], after: ["printf two && echo one"], typed: "echo one", matches: false),
        LineCase(before: ["PS C:\\>"], after: ["PS C:\\> echo onetwo"], typed: "echo one two", matches: false),
        LineCase(before: ["PS C:\\>"], after: ["PS C:\\> echo one done"], typed: "echo one", matches: false),
        LineCase(
            before: ["PS C:\\> old"],
            after: ["PS C:\\> old echo one"],
            typed: "echo one",
            cleared: true,
            matches: false),
        LineCase(before: nil, after: ["PS C:\\> echo one"], typed: "echo one", matches: false),
    ])
    func `the current line must be the line before typing plus exactly the typed text`(_ line: LineCase) {
        #expect(MCPScreenRegionProbe.typedLineMatches(
            line.typed,
            before: line.before,
            after: line.after,
            cleared: line.cleared) == line.matches)
    }

    /// The check reads one line; a line break would press Return and could run the command first.
    @Test
    func `ocr verify refuses text with a line break before typing`() async throws {
        let automation = PacingRecordingTypeAutomation(accessibilityGranted: true)
        let capture = SequencedAreaCaptureService([RegionTestImages.png()])
        let context = await MCPToolTestHelpers.makeContext(automation: automation, screenCapture: capture)

        let response = try await TypeTool(context: context).execute(arguments: ToolArguments(raw: [
            "text": "echo one\n",
            "foreground": true,
            "roi": "10,10,600,30",
            "verify": "ocr",
        ]))

        #expect(response.isError)
        #expect(automation.typeActionsCallCount == 0)
        #expect(capture.capturedAreas.isEmpty)
    }

    /// Vision boxes on one text line can differ in height; they still form one row, read left to right.
    @Test
    func `boxes on one line are read left to right whatever their heights`() {
        let observations = [
            OCRTextObservation(text: "b", confidence: 1, boundingBox: CGRect(x: 0.9, y: 0.4, width: 0.05, height: 0.2)),
            OCRTextObservation(
                text: "c",
                confidence: 1,
                boundingBox: CGRect(x: 0.1, y: 0.44, width: 0.05, height: 0.02)),
            OCRTextObservation(text: "a", confidence: 1, boundingBox: CGRect(x: 0.1, y: 0.8, width: 0.5, height: 0.1)),
        ]

        #expect(MCPScreenRegionProbe.readingOrder(observations) == ["a", "c", "b"])
    }

    @Test
    func `ocr verify needs a region`() async throws {
        let automation = PacingRecordingTypeAutomation(accessibilityGranted: true)
        let context = await MCPToolTestHelpers.makeContext(automation: automation)

        let response = try await TypeTool(context: context).execute(arguments: ToolArguments(raw: [
            "text": "echo pypi",
            "foreground": true,
            "verify": "ocr",
        ]))

        #expect(response.isError)
        #expect(automation.typeActionsCallCount == 0)
    }
}

struct LineCase: Sendable, CustomTestStringConvertible {
    let before: [String]?
    let after: [String]
    let typed: String
    var cleared = false
    let matches: Bool

    var testDescription: String {
        "\(self.before ?? ["<unread>"]) -> \(self.after) typed \"\(self.typed)\""
    }
}
