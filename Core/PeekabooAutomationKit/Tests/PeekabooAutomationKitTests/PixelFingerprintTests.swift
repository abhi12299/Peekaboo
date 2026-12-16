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

    /// In a large region one character barely moves the mean; it must still count, while a caret must not.
    @Test
    func `one typed character in a large region is a change but a caret is not`() throws {
        let terminal = try #require(PixelFingerprint(imageData: TestImages.png(width: 800, height: 400)))
        let glyph = try #require(PixelFingerprint(imageData: TestImages.png(
            width: 800, height: 400, block: CGRect(x: 400, y: 200, width: 8, height: 16))))
        let caret = try #require(PixelFingerprint(imageData: TestImages.png(
            width: 800, height: 400, block: CGRect(x: 400, y: 200, width: 1, height: 16))))

        #expect(terminal.isChanged(comparedTo: glyph))
        #expect(!terminal.isChanged(comparedTo: caret))
    }
}

extension PixelFingerprintTests {
    @Test
    func `a global region maps back to the snapshot's image pixels`() {
        let rect = CaptureCoordinateMapper.imageRect(
            forGlobal: CGRect(x: 150, y: 120, width: 40, height: 20),
            logicalBounds: CGRect(x: 100, y: 100, width: 400, height: 300),
            imageSize: CGSize(width: 800, height: 600))
        #expect(rect == CGRect(x: 100, y: 40, width: 80, height: 40))

        let clipped = CaptureCoordinateMapper.imageRect(
            forGlobal: CGRect(x: 80, y: 90, width: 40, height: 20),
            logicalBounds: CGRect(x: 100, y: 100, width: 400, height: 300),
            imageSize: CGSize(width: 800, height: 600))
        #expect(clipped == CGRect(x: 0, y: 0, width: 40, height: 20))
    }

    @Test
    func `a crop of the snapshot matches a fresh capture of the same area`() throws {
        // Snapshot: 200x100 with a block at (40,20,30,30). The crop (30,10,60,60) holds the block at (10,10).
        let snapshot = TestImages.png(width: 200, height: 100, block: CGRect(x: 40, y: 20, width: 30, height: 30))
        let crop = try #require(PixelFingerprint(
            imageData: snapshot,
            cropping: CGRect(x: 30, y: 10, width: 60, height: 60)))
        let sameArea = try #require(PixelFingerprint(imageData: TestImages.png(
            width: 60, height: 60, block: CGRect(x: 10, y: 10, width: 30, height: 30))))
        let movedArea = try #require(PixelFingerprint(imageData: TestImages.png(width: 60, height: 60)))

        #expect(!crop.isChanged(comparedTo: sameArea))
        #expect(crop.isChanged(comparedTo: movedArea))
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
