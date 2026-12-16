import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import PeekabooAutomationKit

/// Over RDP, OCR read the console line `type .ssh\id-ed25519.pub` as `.5shlld-ed2S519.pub`. An experiment on
/// rendered 9-11 pt console lines showed fast recognition produces exactly that kind of misread, accurate
/// recognition at 1x reads the line exactly, and 3x upscaling makes accurate worse (it drops spaces).
@Suite(.serialized)
struct OCRSmallConsoleTextTests {
    static let line = #"type .ssh\id-ed25519.pub"#

    /// Real Vision on an image: no input is sent. The first run can take about a minute while Vision loads.
    @Test
    func `accurate OCR reads an 11 pt console line exactly`() async throws {
        let png = try Self.renderLine(Self.line, fontName: "Menlo", pointSize: 11)

        let result = try await OCRService().recognizeText(in: png, timeoutSeconds: 120, quality: .accurate)

        #expect(result.observations.map(\.text).joined(separator: " ") == Self.line)
    }

    /// Light text on a dark console background at 1x, as a remote desktop streams it.
    static func renderLine(_ text: String, fontName: String, pointSize: CGFloat) throws -> Data {
        let width = 220
        let height = 22
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.05, green: 0.05, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateWithName(fontName as CFString, pointSize, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: CGColor(red: 0.85, green: 0.85, blue: 0.85, alpha: 1),
        ]
        let ctLine = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        context.textPosition = CGPoint(x: 4, y: 6)
        CTLineDraw(ctLine, context)
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }
}
