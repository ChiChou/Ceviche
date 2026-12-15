import Foundation
import CoreGraphics
import simd
@testable import CevicheCore

struct MeteorExtractionReview {
    let analyzer: NightSkyAnalyzer
    let plan: NightSkyAnalyzer.Plan
    private let luminance = SIMD3<Float>(0.2126, 0.7152, 0.0722)

    struct Grid {
        let width: Int
        let height: Int
        /// Analysis pixels per output pixel.
        let step: Double

        func analysis(_ pixel: SIMD2<Double>) -> SIMD2<Double> { (pixel + 0.5) * step - 0.5 }
        func pixel(_ analysis: SIMD2<Double>) -> SIMD2<Double> { (analysis + 0.5) / step - 0.5 }

        func bounds(_ points: [SIMD2<Double>], margin: Double) -> CGRect {
            let points = points.map(pixel)
            let x = max(0, floor((points.map(\.x).min() ?? 0) - margin))
            let y = max(0, floor((points.map(\.y).min() ?? 0) - margin))
            let right = min(Double(width), ceil((points.map(\.x).max() ?? 0) + margin + 1))
            let bottom = min(Double(height), ceil((points.map(\.y).max() ?? 0) + margin + 1))
            return CGRect(x: x, y: y, width: max(0, right - x), height: max(0, bottom - y))
        }
    }

    func writeComparison(before: [Float], after: [Float], clean: [Float], grid: Grid, channels: Int, label: String, output: URL) throws {
        let lines = Set(plan.restore.map(\.frame)).union([plan.base])
        for (index, line) in analyzer.lines.enumerated() where lines.contains(line.frame) {
            guard plan.restore.contains(line) || line.frame == plan.base else { continue }
            let destination = plan.base
            let map = analyzer.alignments[destination] ?? .identity
            let center = analyzer.pointOnBase((line.start + line.end) * 0.5, base: destination)
            let rect = grid.bounds([center], margin: label == "preview" ? 65 : 192)
            print("EXTRACTION \(label) line \(index) crop \(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))")
            let nearby = grid.bounds([line.start, line.end].map { analyzer.pointOnBase($0, base: destination) },
                                     margin: (line.radius + 3) / grid.step)
            var fluxBefore = SIMD3<Double>.zero, fluxAfter = SIMD3<Double>.zero
            var wingBefore = 0.0, wingAfter = 0.0, wings = 0
            for y in Int(nearby.minY)..<Int(nearby.maxY) {
                for x in Int(nearby.minX)..<Int(nearby.maxX) {
                    let camera = grid.analysis(SIMD2(Double(x), Double(y)))
                    guard analyzer.isSky(camera) else { continue }
                    let distance = line.distance(map.apply(camera))
                    let i = (y * grid.width + x) * channels
                    let b = SIMD3(before[i] - clean[i], before[i + 1] - clean[i + 1], before[i + 2] - clean[i + 2])
                    let a = SIMD3(after[i] - clean[i], after[i + 1] - clean[i + 1], after[i + 2] - clean[i + 2])
                    if distance <= max(0.75, line.width * 0.5) {
                        fluxBefore += SIMD3<Double>(b); fluxAfter += SIMD3<Double>(a)
                    } else if distance >= line.radius * 0.65, distance < line.radius {
                        wingBefore += Double(abs(simd_dot(b, luminance)))
                        wingAfter += Double(abs(simd_dot(a, luminance)))
                        wings += 1
                    }
                }
            }
            print("EXTRACTION \(label) line \(index) core RGB \(fluxBefore) → \(fluxAfter), wing mean |ΔY| \(wingBefore / Double(max(1, wings))) → \(wingAfter / Double(max(1, wings))) (\(wings) pixels)")
            let width = Int(rect.width), height = Int(rect.height)
            guard width > 0, height > 0 else { continue }
            for (name, pixels) in [("clean", clean), ("baseline", before), ("registered", after)] {
                var rgb: [Float] = []
                rgb.reserveCapacity(width * height * 3)
                for y in Int(rect.minY)..<Int(rect.maxY) {
                    for x in Int(rect.minX)..<Int(rect.maxX) {
                        let i = (y * grid.width + x) * channels
                        rgb.append(contentsOf: pixels[i..<(i + 3)])
                    }
                }
                NightSkySampleTests.save(NightSkyFinishing.picture(rgb, channels: 3, width: width, height: height, exposure: analyzer.displayExposure),
                                         output.appendingPathComponent("\(label)-line-\(index)-\(name).png"))
            }
            if channels == 3, let cache = analyzer.cache {
                try cache.read { reader in
                    var rgb: [Float] = []
                    rgb.reserveCapacity(width * height * 3)
                    for y in Int(rect.minY)..<Int(rect.maxY) {
                        for x in Int(rect.minX)..<Int(rect.maxX) {
                            let camera = grid.analysis(SIMD2(Double(x), Double(y)))
                            let anchor = grid.pixel(map.apply(camera))
                            let value = (reader.bilinear(line.frame, 1, anchor) ?? .zero) * analyzer.gains[line.frame]
                            rgb.append(contentsOf: [value.x, value.y, value.z])
                        }
                    }
                    NightSkySampleTests.save(NightSkyFinishing.picture(rgb, channels: 3, width: width, height: height, exposure: analyzer.displayExposure),
                                             output.appendingPathComponent("\(label)-line-\(index)-source.png"))
                }
            }
        }
    }
}
