import CoreGraphics
import Foundation
import ImageIO

/// A small grayscale summary of a captured region, for cheap "did this area change" checks.
///
/// The image is scaled to `side`×`side` grayscale samples; two fingerprints compare by mean absolute difference.
/// A 32×32 grid keeps a typed character or a moved button visible while ignoring sub-pixel noise.
public struct PixelFingerprint: Sendable, Equatable {
    public static let defaultChangeThreshold = 0.002
    /// One cell (1/32 of each side) that changes this much is a change, however large the region: in a big
    /// region one typed character barely moves the mean. An 8 pt character stays above it in regions up to about
    /// 1000 pt wide; a 1 px caret stays below it in regions wider than about 130 pt (narrower ones already count
    /// a caret through the mean).
    public static let cellChangeThreshold = 0.25
    public static let side = 32

    public let samples: [UInt8]

    public init?(imageData: Data) {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        self.init(image: image)
    }

    /// Fingerprint of `rect` (image pixels, top-left origin) inside the image.
    public init?(imageData: Data, cropping rect: CGRect) {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let cropped = image.cropping(to: rect.integral)
        else { return nil }
        self.init(image: cropped)
    }

    public init?(image: CGImage) {
        let side = Self.side
        var samples = [UInt8](repeating: 0, count: side * side)
        let drawn = samples.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: side,
                height: side,
                bitsPerComponent: 8,
                bytesPerRow: side,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return nil }
        self.samples = samples
    }

    /// Mean absolute difference of the samples, from 0 (same) to 1.
    public func difference(from other: PixelFingerprint) -> Double {
        guard self.samples.count == other.samples.count, !self.samples.isEmpty else { return 1 }
        let total = zip(self.samples, other.samples).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        return Double(total) / Double(self.samples.count * 255)
    }

    /// The largest difference of one cell, from 0 (same) to 1.
    public func largestCellDifference(from other: PixelFingerprint) -> Double {
        guard self.samples.count == other.samples.count, !self.samples.isEmpty else { return 1 }
        let largest = zip(self.samples, other.samples).map { abs(Int($0.0) - Int($0.1)) }.max() ?? 0
        return Double(largest) / 255
    }

    public func isChanged(comparedTo other: PixelFingerprint, threshold: Double = Self.defaultChangeThreshold) -> Bool {
        self.difference(from: other) > threshold ||
            self.largestCellDifference(from: other) > Self.cellChangeThreshold
    }
}
