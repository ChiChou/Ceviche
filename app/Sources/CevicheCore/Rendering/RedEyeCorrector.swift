import CoreImage
import Vision

/// Red eye: the pupils of the faces Vision finds, kept only where they measure red, and their red pixels taken to a
/// neutral dark. Core Image's own detector misses most red eyes in real photos (soft, small or turned faces).
enum RedEyeCorrector {
    /// A red pupil in the coordinates of the image it was found in.
    struct Eye: Equatable {
        var center: CGPoint
        var radius: Double
    }

    /// Faces are found on a copy no longer than this; pupils are measured on the image itself.
    private static let detectionSize = 2048.0
    /// A pixel is red when its red exceeds its green and blue by this share of itself, in display values: red pupils
    /// measure about 0.8, skin 0.2–0.4.
    static let redness = 0.5
    private static let context = CIContext(options: [.cacheIntermediates: false, .name: "RedEye"])

    static func find(in image: CIImage) -> [Eye] {
        let extent = image.extent
        guard extent.width >= 8, extent.height >= 8, extent.width.isFinite, extent.height.isFinite else { return [] }
        let scale = min(1, detectionSize / max(extent.width, extent.height))
        let small = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale), highQualityDownsample: true)
        let request = VNDetectFaceLandmarksRequest()
        guard (try? VNImageRequestHandler(ciImage: small, options: [:]).perform([request])) != nil else { return [] }
        let size = small.extent.size
        func original(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x / scale + extent.minX, y: p.y / scale + extent.minY) }
        var eyes: [Eye] = []
        for face in request.results ?? [] {
            guard let landmarks = face.landmarks else { continue }
            for (pupil, contour) in [(landmarks.leftPupil, landmarks.leftEye), (landmarks.rightPupil, landmarks.rightEye)] {
                guard let pupil, pupil.pointCount > 0, let contour, contour.pointCount > 2 else { continue }
                let points = contour.pointsInImage(imageSize: size).map(original)
                let width = (points.map(\.x).max() ?? 0) - (points.map(\.x).min() ?? 0)
                guard width >= 6 else { continue }
                if let eye = measure(image, around: original(pupil.pointsInImage(imageSize: size)[0]), eyeWidth: width) { eyes.append(eye) }
            }
        }
        return eyes
    }

    /// The red pupil within a third of the eye's width of `center`, or nil when too little of it is red.
    static func measure(_ image: CIImage, around center: CGPoint, eyeWidth: Double) -> Eye? {
        let reach = eyeWidth / 3
        let box = CGRect(x: center.x - reach, y: center.y - reach, width: 2 * reach, height: 2 * reach).intersection(image.extent)
        guard box.width >= 2, box.height >= 2 else { return nil }
        // At most 64 pixels across, averaged down.
        let side = min(64, Int(max(box.width, box.height).rounded(.up)))
        let k = Double(side) / max(box.width, box.height)
        let w = max(1, Int((box.width * k).rounded())), h = max(1, Int((box.height * k).rounded()))
        let crop = image.cropped(to: box).transformed(by: CGAffineTransform(translationX: -box.minX, y: -box.minY))
            .transformed(by: CGAffineTransform(scaleX: Double(w) / box.width, y: Double(h) / box.height), highQualityDownsample: true)
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        context.render(crop, toBitmap: &pixels, rowBytes: w * 4, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBA8, colorSpace: space)
        let middle = CGPoint(x: (center.x - box.minX) * Double(w) / box.width, y: (center.y - box.minY) * Double(h) / box.height)
        let limit = reach * Double(w) / box.width
        var count = 0.0, sx = 0.0, sy = 0.0, inside = 0.0
        for row in 0..<h { for column in 0..<w {
            // Bitmap rows run downward; the image's y runs up.
            let x = Double(column) + 0.5, y = Double(h - 1 - row) + 0.5
            guard hypot(x - middle.x, y - middle.y) <= limit else { continue }
            inside += 1
            let i = (row * w + column) * 4
            let r = Double(pixels[i]), g = Double(pixels[i + 1]), b = Double(pixels[i + 2])
            guard r >= 40, (r - max(g, b)) / r >= redness else { continue }
            count += 1; sx += x; sy += y
        } }
        // A pupil fills a good part of the disc; a few red pixels are a vein or the lid.
        guard inside > 0, count >= max(3, inside * 0.04) else { return nil }
        let toImage = box.width / Double(w)
        let radius = min(reach, 1.35 * (count / .pi).squareRoot() * toImage + 1.5 * toImage)
        return Eye(center: CGPoint(x: box.minX + sx / count * toImage, y: box.minY + sy / count * toImage), radius: radius)
    }

    static func apply(_ eyes: [Eye], to image: CIImage) -> CIImage {
        guard !eyes.isEmpty else { return image }
        var mask = CIImage(color: .black).cropped(to: image.extent)
        for eye in eyes {
            let disc = CIFilter(name: "CIRadialGradient", parameters: [
                "inputCenter": CIVector(x: eye.center.x, y: eye.center.y),
                "inputRadius0": eye.radius * 0.75, "inputRadius1": eye.radius * 1.25,
                "inputColor0": CIColor.white, "inputColor1": CIColor.black])?.outputImage
            if let disc { mask = disc.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: mask]).cropped(to: image.extent) }
        }
        return kernel.apply(extent: image.extent, arguments: [image, mask]) ?? image
    }

    /// Within the mask, a pixel's red goes to the mean of its green and blue as far as it is red, so the pupil turns a
    /// neutral dark and its catchlight and the iris around it stay.
    private static let kernel = FilterRenderer.kernel("cevicheRedEye", "coreimage::sample_t s, coreimage::sample_t m", """
        float3 c = max(s.rgb, 0.0);
        float3 d = pow(c, float3(1.0 / 2.2));
        float red = (d.r - max(d.g, d.b)) / max(d.r, 1e-4);
        float k = m.r * smoothstep(0.3, 0.5, red) * step(0.06, d.r);
        float n = 0.5 * (c.g + c.b);
        return float4(mix(s.rgb, float3(n), k), s.a);
        """)
}
