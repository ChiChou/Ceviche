import Foundation
import CoreImage
import ImageIO
import Accelerate
import Metal

/// Dark frames: exposures with the lens capped, at the photos' shutter time, ISO and temperature. They hold what the
/// sensor adds without light (hot and warm pixels, amp glow, thermal signal), and their average, the master dark, takes
/// it back out of every photo before anything is found, aligned or stacked.
///
/// The photos are subtracted from as developed (linear, before any tone response), so each master is developed the same
/// way: with the photos' white balance, at the size the photos are being decoded at. A photo of another shutter time or
/// ISO takes the master scaled by its time × ISO over the darks', as thermal signal grows with both.
final class NightSkyDarkFrames: @unchecked Sendable {
    let urls: [URL]
    let metadata: [NightSkyFrameMetadata]
    /// Seconds × ISO each dark is brought to before averaging, the darks' median; nil when a dark didn't record both.
    let exposure: Double?
    private let device: MTLDevice
    private let lock = NSLock()
    private struct Key: Hashable { let edge: Int; let temperature: Double; let tint: Double }
    private var masters: [Key: CIImage] = [:]
    private var fullSizeHotPixels: [Int]?

    init(urls: [URL], device: MTLDevice) throws {
        precondition(!urls.isEmpty, "a master dark needs at least one dark frame")
        self.urls = urls
        self.device = device
        metadata = try urls.map(NightSkyFrameMetadata.read)
        let exposures = metadata.map(Self.sensorExposure)
        exposure = exposures.allSatisfy { $0 != nil } ? NightSkyStars.median(exposures.map { $0! }) : nil
    }

    var count: Int { urls.count }

    static func sensorExposure(_ m: NightSkyFrameMetadata) -> Double? {
        guard let t = m.exposure, t > 0 else { return nil }
        return t * (m.iso ?? 100)
    }

    /// How much of the master a photo takes: its time × ISO over the darks', 1 when either is unknown.
    func scale(for light: NightSkyFrameMetadata) -> Float {
        guard let exposure, let own = Self.sensorExposure(light) else { return 1 }
        return Float(own / exposure)
    }

    /// Checks the darks against the photos before anything is decoded: the same kind, camera and size.
    func validate(against lights: [NightSkyFrameMetadata]) throws {
        guard let first = lights.first else { return }
        for m in metadata {
            let camera = "\(m.base.make) \(m.base.model)", lightCamera = "\(first.base.make) \(first.base.model)"
            if m.base.isRAW != first.base.isRAW || camera != lightCamera || m.base.width != first.base.width || m.base.height != first.base.height {
                throw PanoramaError.message(L10n.tr("The dark frame \(m.filename) isn’t from the same camera, kind and size as the photos."))
            }
        }
    }

    /// `image`, photo `light` developed at `longEdge` (nil for full size), less the master dark.
    func subtract(from image: CIImage, light: NightSkyFrameMetadata, longEdge: Int?, whiteBalance: (temperature: Double, tint: Double)) throws -> CIImage {
        var dark = try master(longEdge: longEdge, whiteBalance: whiteBalance)
        if dark.extent.size != image.extent.size {
            dark = dark.transformed(by: CGAffineTransform(scaleX: image.extent.width / dark.extent.width, y: image.extent.height / dark.extent.height))
        }
        return Self.kernel.apply(extent: image.extent, arguments: [image, dark, scale(for: light)])!
    }

    /// Single pixels that stand well above their neighbors in the full-size master: the sensor's hot pixels, found without
    /// stars in the way and without the sky having to move. Builds the full-size master if it isn't built yet.
    func hotPixels(whiteBalance: (temperature: Double, tint: Double)) throws -> [Int] {
        try lock.withLock {
            if fullSizeHotPixels == nil || masters[key(nil, whiteBalance)] == nil { try build(longEdge: nil, whiteBalance: whiteBalance) }
            return fullSizeHotPixels ?? []
        }
    }

    /// The master developed at `longEdge` (nil for full size) with `whiteBalance`, built once per size.
    func master(longEdge: Int?, whiteBalance: (temperature: Double, tint: Double)) throws -> CIImage {
        try lock.withLock {
            if let built = masters[key(longEdge, whiteBalance)] { return built }
            return try build(longEdge: longEdge, whiteBalance: whiteBalance)
        }
    }

    private func key(_ longEdge: Int?, _ whiteBalance: (temperature: Double, tint: Double)) -> Key {
        Key(edge: longEdge ?? 0, temperature: whiteBalance.temperature, tint: whiteBalance.tint)
    }

    /// Averages the darks, each brought to `exposure`. With three or more, each pixel's brightest sample is left out, so
    /// a cosmic-ray hit or a light leak in one dark doesn't become a defect subtracted from every photo. Call holding `lock`.
    @discardableResult
    private func build(longEdge: Int?, whiteBalance: (temperature: Double, tint: Double)) throws -> CIImage {
        var sum: [Float] = [], peak: [Float] = []
        var width = 0, height = 0
        for (k, url) in urls.enumerated() {
            if Task.isCancelled { throw CancellationError() }
            try autoreleasepool {
                let image = try HDRMergeDecoder.developedImage(url, metadata: metadata[k].base, longEdge: longEdge, whiteBalance: whiteBalance)
                let w = Int(image.extent.width.rounded(.down)), h = Int(image.extent.height.rounded(.down))
                if k == 0 {
                    width = w; height = h
                    guard Double(w) * Double(h) * 48 < MemoryBudget.bytes else {
                        throw PanoramaError.message(L10n.tr("Not enough memory to average \(w) × \(h) dark frames."))
                    }
                    sum = [Float](repeating: 0, count: w * h * 4)
                    if count >= 3 { peak = [Float](repeating: -.infinity, count: w * h * 4) }
                } else if w != width || h != height {
                    throw PanoramaError.message(L10n.tr("The dark frame \(metadata[k].filename) develops at a different size from the others."))
                }
                let context = CIContext(mtlDevice: device, options: [.workingColorSpace: PanoramaDecoder.space, .workingFormat: CIFormat.RGBAf, .cacheIntermediates: false])
                var frame = [Float](repeating: 0, count: w * h * 4)
                frame.withUnsafeMutableBytes {
                    context.render(image, toBitmap: $0.baseAddress!, rowBytes: w * 16, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBAf, colorSpace: PanoramaDecoder.space)
                }
                var factor = exposure.flatMap { e in Self.sensorExposure(metadata[k]).map { Float(e / $0) } } ?? 1
                frame.withUnsafeMutableBufferPointer { f in
                    for i in f.indices where !f[i].isFinite { f[i] = 0 }
                    let n = vDSP_Length(f.count)
                    if factor != 1 { vDSP_vsmul(f.baseAddress!, 1, &factor, f.baseAddress!, 1, n) }
                    sum.withUnsafeMutableBufferPointer { vDSP_vadd($0.baseAddress!, 1, f.baseAddress!, 1, $0.baseAddress!, 1, n) }
                    if !peak.isEmpty { peak.withUnsafeMutableBufferPointer { vDSP_vmax($0.baseAddress!, 1, f.baseAddress!, 1, $0.baseAddress!, 1, n) } }
                }
            }
        }
        var mean = sum
        sum = []
        let dropsPeak = !peak.isEmpty
        if dropsPeak { vDSP.subtract(mean, peak, result: &mean) }
        peak = []
        vDSP.multiply(1 / Float(dropsPeak ? count - 1 : count), mean, result: &mean)
        if longEdge == nil { fullSizeHotPixels = Self.hotPixels(mean, width: width, height: height) }
        // Half floats: a master that may be held at full size for the whole session takes half the memory, and dark
        // signal needs nothing finer.
        var half = [Float16](repeating: 0, count: mean.count)
        for i in mean.indices { half[i] = Float16(i % 4 == 3 ? 1 : mean[i]) }
        mean = []
        let image = CIImage(bitmapData: half.withUnsafeBytes { Data($0) }, bytesPerRow: width * 8, size: CGSize(width: width, height: height),
                            format: .RGBAh, colorSpace: PanoramaDecoder.space)
        masters[key(longEdge, whiteBalance)] = image
        return image
    }

    /// The master's hot pixels, the brightest first when there are more than the repair takes.
    static func hotPixels(_ rgba: [Float], width: Int, height: Int) -> [Int] {
        let found = NightSkyAnalyzer.spikes(rgba, width: width, height: height)
        guard found.count > 100_000 else { return found }
        func l(_ i: Int) -> Float { 0.2126 * rgba[4 * i] + 0.7152 * rgba[4 * i + 1] + 0.0722 * rgba[4 * i + 2] }
        return Array(found.sorted { l($0) > l($1) }.prefix(100_000)).sorted()
    }

    private static let kernel: CIColorKernel = {
        try! CIColorKernel.kernels(withMetalString: """
            #include <metal_stdlib>
            #include <CoreImage/CoreImage.h>
            using namespace metal;
            extern "C" [[ stitchable ]] float4 nightSkySubtractDark(coreimage::sample_t light, coreimage::sample_t dark, float scale) {
                return float4(light.rgb - scale * dark.rgb, light.a);
            }
            """)[0] as! CIColorKernel
    }()
}

extension NightSkyPhotos {
    /// The photos that are dark frames, by position in `urls`: black all over, as with the lens capped. Judged from the
    /// small picture each file carries, so it is quick enough to run on every photo before analysis. Empty unless at
    /// least two photos are left that aren't dark.
    public static func darkFrames(_ urls: [URL]) -> Set<Int> {
        var dark = [Bool](repeating: false, count: urls.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: urls.count) { i in
            let found = isDark(urls[i])
            lock.withLock { dark[i] = found }
        }
        let found = Set(dark.indices.filter { dark[$0] })
        return urls.count - found.count >= 2 ? found : []
    }

    /// Whether a photo is black all over: in its 8-bit picture, the mean under 4 and 99 % of pixels under 12 of 255. A
    /// night sky exposed to be used sits far above that (median 27 to 66 in the sequences checked), and its stars and
    /// lights fill the top percent; a capped lens leaves only a few hot pixels.
    static func isDark(_ url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                                                                          kCGImageSourceThumbnailMaxPixelSize: 320] as CFDictionary) else { return false }
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return false }
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        guard let context = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var histogram = [Int](repeating: 0, count: 256), total = 0
        for p in 0..<(w * h) {
            let l = (54 * Int(pixels[4 * p]) + 183 * Int(pixels[4 * p + 1]) + 19 * Int(pixels[4 * p + 2])) >> 8
            histogram[l] += 1; total += l
        }
        let n = w * h
        guard Double(total) / Double(n) < 4 else { return false }
        return histogram[12...].reduce(0, +) <= n / 100
    }
}
