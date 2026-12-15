import CoreGraphics
import CoreImage
import simd

/// Subtracts nearby registered sky from each transient and reconstructs transient footprints in the base.
struct NightSkyMeteorExtraction {
    private let analyzer: NightSkyAnalyzer
    private let plan: NightSkyAnalyzer.Plan
    private let linesByFrame: [Int: [NightSkyLine]]
    private let lines: [NightSkyLine]
    private let nearby: [Int: [Int]]

    init?(analyzer: NightSkyAnalyzer, plan: NightSkyAnalyzer.Plan) {
        guard let excluded = plan.meteorExclusions else { return nil }
        let byFrame = Dictionary(grouping: analyzer.lines, by: \.frame)
        let baseLines = (byFrame[plan.base] ?? []).filter { $0.kind != .shake || plan.restore.contains($0) }
        let lines = (baseLines + plan.restore.filter { $0.frame != plan.base }).sorted { $0.frame < $1.frame }
        var frames: [Int: [Int]] = [:]
        for frame in Set(lines.map(\.frame)) where (analyzer.alignments[frame]?.heldOutP95 ?? .infinity) <= 1 {
            let candidates = [1, -1, 2, -2, 3, -3].map { frame + $0 }.filter {
                analyzer.urls.indices.contains($0) && !excluded.contains($0)
                    && (analyzer.alignments[$0]?.heldOutP95 ?? .infinity) <= 1
            }
            if candidates.count >= 2 { frames[frame] = Array(candidates.prefix(4)) }
        }
        guard !frames.isEmpty else { return nil }
        self.analyzer = analyzer
        self.plan = plan
        linesByFrame = byFrame
        self.lines = lines
        nearby = frames
    }

    struct Grid {
        let width: Int
        let height: Int
        /// Analysis pixels per output pixel.
        let step: Double

        func analysis(_ pixel: SIMD2<Double>) -> SIMD2<Double> { (pixel + 0.5) * step - 0.5 }
        func pixel(_ analysis: SIMD2<Double>) -> SIMD2<Double> { (analysis + 0.5) / step - 0.5 }

        func bounds(_ points: [SIMD2<Double>], margin: Double) -> CGRect {
            let points = points.filter { $0.x.isFinite && $0.y.isFinite }.map(pixel)
            guard !points.isEmpty else { return .zero }
            let x = max(0, floor((points.map(\.x).min() ?? 0) - margin))
            let y = max(0, floor((points.map(\.y).min() ?? 0) - margin))
            let right = min(Double(width), ceil((points.map(\.x).max() ?? 0) + margin + 1))
            let bottom = min(Double(height), ceil((points.map(\.y).max() ?? 0) + margin + 1))
            return CGRect(x: x, y: y, width: max(0, right - x), height: max(0, bottom - y))
        }
    }

    struct Crop {
        let rect: CGRect
        let values: [Float]

        func sample(_ p: SIMD2<Double>) -> SIMD3<Float>? {
            values.withUnsafeBufferPointer {
                NightSkyAnalyzer.bilinear($0, Int(rect.width), Int(rect.height), p - SIMD2(rect.minX, rect.minY), channels: 4)
            }
        }
    }

    private typealias Sample = (Int, SIMD2<Double>) -> SIMD3<Float>?
    private let luminance = SIMD3<Float>(0.2126, 0.7152, 0.0722)

    func preview(_ pixels: UnsafeMutableBufferPointer<Float>, clean: UnsafeBufferPointer<Float>) throws {
        let grid = Grid(width: analyzer.previewWidth, height: analyzer.previewHeight, step: analyzer.previewScale)
        guard let cache = analyzer.cache else { return }
        try cache.read { reader in
            try apply(grid, pixels: pixels, clean: clean, channels: 3) { _, body in
                body { frame, camera in
                    reader.bilinear(frame, 0, grid.pixel(camera))
                }
            }
        }
    }

    func fullSize(_ pixels: UnsafeMutableBufferPointer<Float>, clean: UnsafeBufferPointer<Float>, channels: Int = 4,
                  cropTiming: (Double) -> Void) throws {
        let grid = Grid(width: analyzer.width, height: analyzer.height, step: 1 / analyzer.scale)
        let jobs = lines.map { line -> [(frame: Int, rect: CGRect)] in
            guard line.length > 0, let frames = nearby[line.frame] else { return [] }
            return cropBounds(for: line, frames: [line.frame] + frames, grid: grid)
        }
        let bytes = jobs.map { $0.reduce(0) { $0 + Int($1.rect.width * $1.rect.height) * 16 } }
        let budget = 64 * 1024 * 1024
        var batchEnd = 0
        var cropSeconds = 0.0
        var crops: [Int: [Int: Crop]] = [:]
        try apply(grid, pixels: pixels, clean: clean, channels: channels) { index, body in
            if index >= batchEnd {
                crops.removeAll(keepingCapacity: true)
                var batchBytes = 0
                batchEnd = index
                while batchEnd < jobs.count, batchBytes + bytes[batchEnd] <= budget {
                    batchBytes += bytes[batchEnd]
                    batchEnd += 1
                }
                if batchEnd == index {
                    // A long diagonal can demand most of a frame from every neighbor.
                    // Keep the existing blend if its crops cannot fit in a batch.
                    batchEnd += 1
                } else {
                    let start = Date()
                    var requests: [Int: [(line: Int, rect: CGRect)]] = [:]
                    for line in index..<batchEnd {
                        for job in jobs[line] { requests[job.frame, default: []].append((line, job.rect)) }
                    }
                    for frame in requests.keys.sorted() {
                        try Task.checkCancellation()
                        try autoreleasepool {
                            guard let image = try? analyzer.developedForGPU(frame) else {
                                try Task.checkCancellation()
                                return
                            }
                            let context = analyzer.context
                            for request in requests[frame] ?? [] {
                                let rect = request.rect
                                var rgba = [Float](repeating: 0, count: Int(rect.width * rect.height) * 4)
                                rgba.withUnsafeMutableBytes {
                                    context.render(image, toBitmap: $0.baseAddress!, rowBytes: Int(rect.width) * 16,
                                                   bounds: CGRect(x: rect.minX, y: Double(grid.height) - rect.maxY,
                                                                  width: rect.width, height: rect.height),
                                                   format: .RGBAf, colorSpace: PanoramaDecoder.space)
                                }
                                crops[request.line, default: [:]][frame] = Crop(rect: rect, values: rgba)
                            }
                        }
                    }
                    cropSeconds += Date().timeIntervalSince(start)
                }
            }
            let samples = crops.removeValue(forKey: index)
            body { frame, camera in samples?[frame]?.sample(grid.pixel(camera)) }
        }
        cropTiming(cropSeconds)
    }

    private func cropBounds(for line: NightSkyLine, frames: [Int], grid: Grid) -> [(frame: Int, rect: CGRect)] {
        let direction = (line.end - line.start) / line.length
        let normal = SIMD2(-direction.y, direction.x)
        let margin = 4 * line.radius + 3
        // Include the line, both side strips and interpolation at the crop boundary.
        var perimeter: [SIMD2<Double>] = []
        for t in stride(from: 0.0, through: 1, by: 0.125) {
            let p = line.start + direction * (-margin + t * (line.length + 2 * margin))
            perimeter.append(p + normal * margin)
            perimeter.append(p - normal * margin)
        }
        return frames.compactMap { frame in
            let rect = grid.bounds(perimeter.map { analyzer.pointOnBase($0, base: frame) }, margin: 3)
            return rect.width >= 2 && rect.height >= 2 ? (frame, rect) : nil
        }
    }

    private func apply(_ grid: Grid, pixels: UnsafeMutableBufferPointer<Float>, clean: UnsafeBufferPointer<Float>, channels: Int,
                       samples: (Int, (Sample) -> Void) throws -> Void) throws {
        let baseMap = analyzer.alignments[plan.base] ?? .identity

        // Keep only one contribution from overlapping fragments of the same exposure. Add independent exposures.
        var repaired: [Int: (coverage: Float, color: SIMD3<Float>)] = [:]
        var additions: [Int: SIMD3<Float>] = [:]
        var fallback = Set<Int>()
        var frameLight: [Int: SIMD3<Float>] = [:]
        var lastFrame: Int?
        func flushFrame() {
            for (p, value) in frameLight { additions[p, default: .zero] += value }
            frameLight.removeAll(keepingCapacity: true)
        }

        for (index, line) in lines.enumerated() {
            try Task.checkCancellation()
            guard line.length > 0 else { continue }
            if lastFrame != line.frame { flushFrame(); lastFrame = line.frame }
            let neighbors = nearby[line.frame] ?? []
            let isBase = line.frame == plan.base
            let selected = !isBase || plan.restore.contains(line)
            let rect = grid.bounds([line.start, line.end].map { analyzer.pointOnBase($0, base: plan.base) },
                                   margin: (line.radius + 3) / grid.step)
            try samples(index) { sample in
                func aligned(_ frame: Int, at a: SIMD2<Double>) -> SIMD3<Float>? {
                    let camera = analyzer.pointOnBase(a, base: frame)
                    guard camera.x.isFinite, camera.y.isFinite, analyzer.isSky(camera), let rgb = sample(frame, camera),
                          rgb.x.isFinite, rgb.y.isFinite, rgb.z.isFinite else { return nil }
                    return rgb * analyzer.gains[frame]
                }
                func background(_ a: SIMD2<Double>) -> SIMD3<Float>? {
                    let values = neighbors.compactMap { frame -> SIMD3<Float>? in
                        guard !(linesByFrame[frame] ?? []).contains(where: { $0.distance(a) <= $0.radius + grid.step }) else { return nil }
                        return aligned(frame, at: a)
                    }
                    return Self.median(values)
                }

                // Account for chromatic sky drift between the event and the neighboring exposures.
                var sideResiduals: [(SIMD2<Double>, SIMD3<Float>)] = []
                let difference = NightSkyLineBackground(line: line) { a in
                    guard !(linesByFrame[line.frame] ?? []).contains(where: { $0.distance(a) <= $0.radius }),
                          let signal = aligned(line.frame, at: a), let sky = background(a) else { return nil }
                    let residual = signal - sky
                    sideResiduals.append((a, residual))
                    return residual
                }
                let noise: Float = difference.map { profile in
                    let deviations = sideResiduals.map { Double(abs(simd_dot($0.1 - profile.value(at: $0.0), luminance))) }
                    return max(1e-5, Float(1.4826 * NightSkyStars.median(deviations)))
                } ?? 0
                let axis = (line.end - line.start) / line.length
                func light(at a: SIMD2<Double>, relativeTo profile: NightSkyLineBackground) -> (sky: SIMD3<Float>, residual: SIMD3<Float>)? {
                    guard let observed = aligned(line.frame, at: a), let neighbor = background(a) else { return nil }
                    let sky = neighbor + profile.value(at: a)
                    return (sky, observed - sky)
                }

                for y in Int(rect.minY)..<Int(rect.maxY) {
                    for x in Int(rect.minX)..<Int(rect.maxX) {
                        let camera = grid.analysis(SIMD2(Double(x), Double(y)))
                        let a = baseMap.apply(camera)
                        let coverage = line.coverage(a)
                        guard coverage > 0, analyzer.isSky(camera) else { continue }
                        let p = y * grid.width + x
                        guard let difference, let value = light(at: a, relativeTo: difference) else {
                            if selected { fallback.insert(p) }
                            continue
                        }
                        if isBase, coverage > (repaired[p]?.coverage ?? 0) {
                            repaired[p] = (coverage, value.sky)
                        }
                        guard selected else { continue }
                        // A median along the streak downweights isolated hot pixels and small registration residuals.
                        let lv = simd_dot(value.residual, luminance)
                        var along = [lv]
                        for direction in [-1.0, 1.0] {
                            let point = a + axis * (direction * grid.step * 2)
                            if let neighbor = light(at: point, relativeTo: difference) {
                                along.append(simd_dot(neighbor.residual, luminance))
                            }
                        }
                        let strength = coverage * NightSkyAnalyzer.smoothstep(noise, 3 * noise, along.sorted()[along.count / 2])
                        let addition = strength * value.residual
                        if simd_dot(addition, luminance) > simd_dot(frameLight[p] ?? .zero, luminance) {
                            frameLight[p] = addition
                        }
                        // Include successfully measured zero-signal pixels when removing the former blend.
                        if frameLight[p] == nil { frameLight[p] = .zero }
                    }
                }
            }
        }
        flushFrame()

        for p in repaired.keys where additions[p] == nil { additions[p] = .zero }
        for (p, light) in additions where !fallback.contains(p) {
            let q = p * channels
            let original = SIMD3(clean[q], clean[q + 1], clean[q + 2])
            let repair = repaired[p].map { $0.coverage * ($0.color - original) } ?? .zero
            let corrected = original + repair + light
            for c in 0..<3 { pixels[q + c] = corrected[c] }
        }
    }

    static func median(_ values: [SIMD3<Float>]) -> SIMD3<Float>? {
        guard values.count >= 2 else { return nil }
        var result = SIMD3<Float>.zero
        for c in 0..<3 {
            let sorted = values.map { $0[c] }.sorted()
            result[c] = (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) * 0.5
        }
        return result
    }
}
