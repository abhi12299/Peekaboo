import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import PeekabooAutomationKit

struct PixelFingerprintTests {
    @Test
    func `identical images match and a changed block does not`() throws {
        let blank = try #require(PixelFingerprint(imageData: TestImages.png(width: 120, height: 80)))
        let same = try #require(PixelFingerprint(imageData: TestImages.png(width: 120, height: 80)))
        let changed = try #require(PixelFingerprint(imageData: TestImages.png(
            width: 120, height: 80, block: CGRect(x: 30, y: 20, width: 40, height: 30))))

        #expect(blank.difference(from: same) == 0)
        #expect(blank.difference(from: changed) > PixelFingerprint.defaultChangeThreshold)
        #expect(!blank.isChanged(comparedTo: same))
        #expect(blank.isChanged(comparedTo: changed))
    }

    @Test
    func `a caret-sized line is not a change but one typed character is`() throws {
        let field = try #require(PixelFingerprint(imageData: TestImages.png(width: 300, height: 40)))
        let caret = try #require(PixelFingerprint(imageData: TestImages.png(
            width: 300, height: 40, block: CGRect(x: 150, y: 13, width: 1, height: 14))))
        let glyph = try #require(PixelFingerprint(imageData: TestImages.png(
            width: 300, height: 40, block: CGRect(x: 150, y: 14, width: 7, height: 12))))

        #expect(!field.isChanged(comparedTo: caret))
        #expect(field.isChanged(comparedTo: glyph))
    }
}

/// Generates PNG data for tests: a white image with an optional black block (top-left origin).
enum TestImages {
    static func png(width: Int, height: Int, block: CGRect? = nil) -> Data {
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if let block {
            context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(
                x: block.minX,
                y: CGFloat(height) - block.maxY,
                width: block.width,
                height: block.height))
        }
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }
}
