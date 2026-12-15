import CoreGraphics
import CoreImage
import Foundation

/// Adaptive preparation of a capture before accurate OCR, for light and dark workspaces alike:
/// mostly-dark images (dark editors, dark score pills) are inverted to dark-on-light text, and small captures
/// (tab bars, muted "expected …" sublabels) are upscaled 2×. Both keep normalized coordinates unchanged.
enum OCRPreprocessor {
    /// Fraction of dark pixels above which the image counts as a dark theme.
    nonisolated static let darkThreshold = 0.55
    /// Shorter side (pixels) below which the image is upscaled 2×.
    nonisolated static let upscaleBelow = 700
    /// Never upscale past this many pixels on the long edge.
    nonisolated static let maxUpscaledEdge = 3200

    struct Plan: Equatable, Sendable {
        var invert: Bool
        var scale: CGFloat
        var isNoop: Bool { !invert && scale == 1 }
    }

    /// Share of pixels with luminance below 0.4, sampled on a 64×64 thumbnail.
    nonisolated static func darkPixelFraction(of image: CGImage) -> Double {
        let side = 64
        var pixels = [UInt8](repeating: 0, count: side * side)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return 0 }
        let dark = pixels.filter { $0 < 102 }.count
        return Double(dark) / Double(pixels.count)
    }

    nonisolated static func plan(for image: CGImage) -> Plan {
        let invert = darkPixelFraction(of: image) >= darkThreshold
        let shorter = min(image.width, image.height)
        let longer = max(image.width, image.height)
        let scale: CGFloat = (shorter > 0 && shorter < upscaleBelow && longer * 2 <= maxUpscaledEdge) ? 2 : 1
        return Plan(invert: invert, scale: scale)
    }

    nonisolated static func prepared(_ image: CGImage) -> CGImage {
        let plan = plan(for: image)
        guard !plan.isNoop else { return image }
        var output = CIImage(cgImage: image)
        if plan.invert, let invert = CIFilter(name: "CIColorInvert") {
            invert.setValue(output, forKey: kCIInputImageKey)
            output = invert.outputImage ?? output
        }
        if plan.scale != 1, let scale = CIFilter(name: "CILanczosScaleTransform") {
            scale.setValue(output, forKey: kCIInputImageKey)
            scale.setValue(plan.scale, forKey: kCIInputScaleKey)
            scale.setValue(1.0, forKey: kCIInputAspectRatioKey)
            output = scale.outputImage ?? output
        }
        let context = CIContext(options: [.useSoftwareRenderer: false])
        let extent = CGRect(x: 0, y: 0, width: CGFloat(image.width) * plan.scale, height: CGFloat(image.height) * plan.scale)
        return context.createCGImage(output, from: extent) ?? image
    }
}
