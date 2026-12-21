import Foundation
import CoreGraphics
import simd

/// Pictures of a merged HDR raster for the merge preview and the DNG's embedded preview.
enum HDRMergeFinishing {
    /// Luminance up to `knee` is shown as is; above it a shoulder approaches white smoothly, so highlights the merge
    /// recovered stay visible instead of clipping. Hue is kept by scaling the three channels together.
    static let knee: Float = 0.6

    @inline(__always) static func compress(_ y: Float) -> Float {
        y <= knee ? y : knee + (1 - knee) * (1 - exp(-(y - knee) / (1 - knee)))
    }

    static func picture(_ image: PanoramaRaster, maxDimension: Int? = nil) -> CGImage? {
        NightSkyFinishing.picture(image.rgba, channels: 4, width: image.width, height: image.height, exposure: 1, maxDimension: maxDimension)
    }

    /// A grayscale mask, white where `values` are high: where moving areas came from the reference alone. The slight
    /// disagreement every pair of brackets has only lowers weights a little, so it is left out of the picture.
    static func mask(_ values: [Float], width: Int, height: Int) -> CGImage? {
        let bytes = values.map { UInt8((ImagePrimitives.smoothstep(0.35, 0.65, $0) * 255).rounded()) }
        return ImagePrimitives.grayImage(bytes, width: width, height: height)
    }

    /// A grayscale picture of values from 0 to 1, white at 1.
    static func gray(_ values: [Float], width: Int, height: Int) -> CGImage? {
        let bytes = values.map { UInt8((max(0, min(1, $0)) * 255).rounded()) }
        return ImagePrimitives.grayImage(bytes, width: width, height: height)
    }
}
