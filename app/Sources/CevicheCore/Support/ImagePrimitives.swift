import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import simd

/// Small image, color, metadata, and filtering primitives shared across `CevicheCore` subsystems.
enum ImagePrimitives {
    static let sRGBSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    static let graySpace = CGColorSpaceCreateDeviceGray()

    /// Linear `[0, 1]` sample → sRGB-encoded `[0, 1]`.
    @inline(__always) static func srgbEncode(_ v: Float) -> Float {
        let clamped = min(1, max(0, v))
        return clamped <= 0.0031308 ? clamped * 12.92 : 1.055 * pow(clamped, 1 / 2.4) - 0.055
    }

    /// sRGB-encoded `[0, 1]` sample → linear `[0, 1]`.
    @inline(__always) static func srgbDecode(_ v: Float) -> Float {
        let clamped = min(1, max(0, v))
        return clamped <= 0.04045 ? clamped / 12.92 : pow((clamped + 0.055) / 1.055, 2.4)
    }

    /// Smooth Hermite interpolation from 0 at `edge0` to 1 at `edge1`.
    @inline(__always) static func smoothstep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
        let t = max(0, min(1, (x - edge0) / (edge1 - edge0)))
        return t * t * (3 - 2 * t)
    }

    /// Builds an 8-bit grayscale `CGImage` from `bytes` (`width × height`).
    static func grayImage(_ bytes: [UInt8], width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                       space: graySpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Builds an 8-bit sRGB RGBA `CGImage` from `bytes` (`width × height × 4`).
    static func srgbImage(_ bytes: [UInt8], width: Int, height: Int, alpha: CGImageAlphaInfo = .noneSkipLast) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: sRGBSpace, bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Re-wraps a 4-channel `CGImage` with `noneSkipLast` so TIFF/JPEG encoders write 3 opaque channels without copying.
    static func stripAlpha(from image: CGImage, colorSpace: CGColorSpace) -> CGImage? {
        guard let provider = image.dataProvider else { return nil }
        let info = CGBitmapInfo(rawValue: (image.bitmapInfo.rawValue & ~CGBitmapInfo.alphaInfoMask.rawValue) | CGImageAlphaInfo.noneSkipLast.rawValue)
        return CGImage(width: image.width, height: image.height, bitsPerComponent: image.bitsPerComponent,
                       bitsPerPixel: image.bitsPerPixel, bytesPerRow: image.bytesPerRow, space: colorSpace,
                       bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Renders `image` into a linear extended-sRGB RGBA Float32 buffer and zeroes any non-finite samples.
    static func renderLinearRGBA(_ image: CIImage, width: Int, height: Int, context: CIContext) -> [Float] {
        var pixels = [Float](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes {
            context.render(image, toBitmap: $0.baseAddress!, rowBytes: width * 16,
                           bounds: CGRect(x: 0, y: 0, width: width, height: height),
                           format: .RGBAf, colorSpace: PanoramaDecoder.space)
        }
        for i in pixels.indices where !pixels[i].isFinite { pixels[i] = 0 }
        return pixels
    }

    /// One clamped separable 1D box-mean or dilation (max) pass over a `width × height` Float plane.
    static func separableFilter(_ source: UnsafePointer<Float>, into destination: UnsafeMutablePointer<Float>,
                                width w: Int, height h: Int, radius: Int, horizontal: Bool, maximum: Bool) {
        let divisor = Float(2 * radius + 1)
        DispatchQueue.concurrentPerform(iterations: h) { y in
            for x in 0..<w {
                var v: Float = 0
                for d in -radius...radius {
                    let xx = horizontal ? min(max(x + d, 0), w - 1) : x
                    let yy = horizontal ? y : min(max(y + d, 0), h - 1)
                    let s = source[yy * w + xx]
                    v = maximum ? max(v, s) : v + s
                }
                destination[y * w + x] = maximum ? v : v / divisor
            }
        }
    }

    static func separableFilter(_ source: [Float], width: Int, height: Int, radius: Int, horizontal: Bool, maximum: Bool) -> [Float] {
        var destination = [Float](repeating: 0, count: width * height)
        source.withUnsafeBufferPointer { s in
            destination.withUnsafeMutableBufferPointer { d in
                separableFilter(s.baseAddress!, into: d.baseAddress!, width: width, height: height,
                                radius: radius, horizontal: horizontal, maximum: maximum)
            }
        }
        return destination
    }

    /// Whitelisted capture EXIF & TIFF dictionaries from `original` (never stale dimensions, thumbnails, or RAW
    /// processing tags), with output pixel dimensions stamped in.
    static func captureMetadata(from original: [String: Any], width: Int, height: Int) -> (exif: [String: Any]?, tiff: [String: Any]) {
        var cleanExif: [String: Any]?
        if let exif = original[kCGImagePropertyExifDictionary as String] as? [String: Any] {
            let keys: [CFString] = [
                kCGImagePropertyExifExposureTime, kCGImagePropertyExifFNumber, kCGImagePropertyExifISOSpeedRatings,
                kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifDateTimeDigitized,
                kCGImagePropertyExifSubsecTimeOriginal, kCGImagePropertyExifOffsetTimeOriginal,
                kCGImagePropertyExifFocalLength, kCGImagePropertyExifLensModel, kCGImagePropertyExifLensMake
            ]
            var filtered: [String: Any] = [:]
            for key in keys { filtered[key as String] = exif[key as String] }
            filtered[kCGImagePropertyExifPixelXDimension as String] = width
            filtered[kCGImagePropertyExifPixelYDimension as String] = height
            cleanExif = filtered
        }
        var cleanTiff: [String: Any] = [:]
        if let tiff = original[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            for key in [kCGImagePropertyTIFFMake, kCGImagePropertyTIFFModel, kCGImagePropertyTIFFDateTime] {
                cleanTiff[key as String] = tiff[key as String]
            }
        }
        return (cleanExif, cleanTiff)
    }

    /// Intersection-over-union of two axis-aligned rectangles.
    static func iou(_ a: CGRect, _ b: CGRect) -> Double {
        let intersection = a.intersection(b)
        guard !intersection.isNull else { return 0 }
        let area = intersection.width * intersection.height
        let union = a.width * a.height + b.width * b.height - area
        return union > 0 ? area / union : 0
    }
}
