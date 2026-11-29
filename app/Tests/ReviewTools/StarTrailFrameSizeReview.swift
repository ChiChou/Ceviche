import XCTest
import CoreImage
@testable import CevicheCore

/// A star trail movie's last frame stacked at full size and shrunk, against stacked at the frame's size: both written
/// as JPEGs side by side (whole and a 1:1 crop of the trails), and the brightest trail pixels compared. Photos in
/// `CEVICHE_TRAIL_SAMPLES` (the first `CEVICHE_TRAIL_LIMIT`, 30 by default), frames of `CEVICHE_TRAIL_EDGES` long edges
/// (3840,1920), written to `CEVICHE_TRAIL_OUTPUT`. Skipped without samples.
final class StarTrailFrameSizeReview: XCTestCase {
    func testFrameSizeAgainstFullSize() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let folder = environment["CEVICHE_TRAIL_SAMPLES"], let output = environment["CEVICHE_TRAIL_OUTPUT"] else { throw XCTSkip("Set CEVICHE_TRAIL_SAMPLES and CEVICHE_TRAIL_OUTPUT") }
        let limit = environment["CEVICHE_TRAIL_LIMIT"].flatMap(Int.init) ?? 30
        let edges = (environment["CEVICHE_TRAIL_EDGES"] ?? "3840,1920").split(separator: ",").compactMap { Int($0) }
        let urls = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil)
            .filter { CatalogImporter.supported($0) }.sorted { $0.lastPathComponent < $1.lastPathComponent }.prefix(limit)
        let merger = try StarTrailsMerger(urls: Array(urls))
        _ = try merger.analyze()
        let exposure = merger.internalAnalyzer.displayExposure
        defer { NightSkyAnalyzer.animatesAtFrameSize = true }
        for edge in edges {
            // [still or video][stacked at full size or at the frame's size]
            var frames: [String: PanoramaRaster] = [:]
            for atFrameSize in [false, true] {
                NightSkyAnalyzer.animatesAtFrameSize = atFrameSize
                // The still: Dashed without glow builds to the merged stack. The video: Smooth with its glow.
                for (name, trails) in [("still", StarTrailsVideoTrails.dashed), ("video", .smooth)] {
                    try await merger.animationFrames(StarTrailsSettings(), trails: trails, longEdge: edge, frames: { _ in true }) { _, raster in
                        frames["\(name) \(atFrameSize)"] = raster
                    }
                }
            }
            func top(_ r: PanoramaRaster) -> Float {
                let g = stride(from: 1, to: r.rgba.count, by: 4).map { r.rgba[$0] }.sorted(by: >)
                let n = max(1, g.count / 200); return g.prefix(n).reduce(0, +) / Float(n)
            }
            for name in ["still", "video"] {
                let full = try XCTUnwrap(frames["\(name) false"]), small = try XCTUnwrap(frames["\(name) true"])
                print(String(format: "TRAILSIZE %d px %@: brightest 0.5%% stacked full %.4f, stacked at frame size %.4f (%.0f%%)",
                             edge, name, top(full), top(small), 100 * top(small) / top(full)))
            }
            let grid = [[frames["still false"]!, frames["still true"]!], [frames["video false"]!, frames["video true"]!]]
            let labels = [["Still, stacked at full size", "Still, shrunk before stacking"], ["Video, stacked at full size", "Video, shrunk before stacking"]]
            let folder = URL(fileURLWithPath: output)
            try write(grid, labels: labels, exposure: exposure, to: folder.appendingPathComponent("trails-\(edge).jpg"), crop: nil)
            let first = grid[0][0], side = min(first.width, first.height) / 3
            try write(grid, labels: labels, exposure: exposure, to: folder.appendingPathComponent("trails-\(edge)-crop.jpg"),
                      crop: CGRect(x: first.width / 2 - side / 2, y: first.height * 2 / 5 - side / 2, width: side, height: side))
        }
    }

    /// Rasters in a grid, rows top first, each labelled, at the screen's exposure.
    private func write(_ grid: [[PanoramaRaster]], labels: [[String]], exposure: Float, to url: URL, crop: CGRect?) throws {
        func image(_ r: PanoramaRaster) -> CIImage {
            let data = r.rgba.withUnsafeBytes { Data($0) }
            // Rows top first, Core Image's origin the bottom left.
            var image = CIImage(bitmapData: data, bytesPerRow: r.width * 16, size: CGSize(width: r.width, height: r.height), format: .RGBAf,
                                colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
                .transformed(by: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: CGFloat(r.height)))
                .applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: log2(max(1e-6, Double(exposure))) - 2])
            if let crop { image = image.cropped(to: CGRect(x: crop.minX, y: CGFloat(r.height) - crop.maxY, width: crop.width, height: crop.height)) }
            return image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        }
        let cells = grid.map { $0.map(image) }
        let cw = cells[0][0].extent.width, ch = cells[0][0].extent.height, gap: CGFloat = 16
        let rows = CGFloat(cells.count), columns = CGFloat(cells[0].count)
        let size = CGSize(width: cw * columns + gap * (columns - 1), height: ch * rows + gap * (rows - 1))
        var canvas = CIImage(color: .white).cropped(to: CGRect(origin: .zero, size: size))
        let fontSize = max(18, cw / 40)
        for (r, row) in cells.enumerated() { for (c, cell) in row.enumerated() {
            let x = CGFloat(c) * (cw + gap), y = size.height - CGFloat(r + 1) * ch - CGFloat(r) * gap
            canvas = cell.transformed(by: CGAffineTransform(translationX: x, y: y)).composited(over: canvas)
            if let text = CIFilter(name: "CITextImageGenerator", parameters: ["inputText": labels[r][c], "inputFontSize": fontSize, "inputScaleFactor": 1.0])?.outputImage {
                let plate = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.6)).cropped(to: text.extent.insetBy(dx: -8, dy: -4))
                let label = text.composited(over: plate)
                canvas = label.transformed(by: CGAffineTransform(translationX: x + 12 - label.extent.minX, y: y + ch - label.extent.height - 12 - label.extent.minY)).composited(over: canvas)
            }
        }}
        try CIContext().writeJPEGRepresentation(of: canvas, to: url, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: [:])
    }
}

/// What developing one RAW costs at a scale: `CEVICHE_DECODE_SAMPLE`, rendered in half floats as the merge does at
/// 1, 0.7, 0.507, 0.5, 0.48 and 0.24, each in a fresh process-wide state as far as one test allows, its peak footprint printed.
final class RawDecodeScaleReview: XCTestCase {
    private static func footprint() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
    }
    func testDecodeAtScales() throws {
        guard let path = ProcessInfo.processInfo.environment["CEVICHE_DECODE_SAMPLE"] else { throw XCTSkip("Set CEVICHE_DECODE_SAMPLE to a RAW file") }
        let url = URL(fileURLWithPath: path)
        let scales = (ProcessInfo.processInfo.environment["CEVICHE_DECODE_SCALES"] ?? "1,0.7,0.507,0.5,0.48,0.24").split(separator: ",").compactMap { Double($0) }
        let device = MTLCreateSystemDefaultDevice()!
        for scale in scales {
            Thread.sleep(forTimeInterval: 3)
            let before = Self.footprint()
            var peak = before
            let lock = NSLock(); var running = true
            let sampler = Thread { while lock.withLock({ running }) { let f = Self.footprint(); lock.withLock { peak = max(peak, f) }; Thread.sleep(forTimeInterval: 0.01) } }
            sampler.start()
            var size = CGSize.zero
            try autoreleasepool {
                let native = try XCTUnwrap(CIRAWFilter(imageURL: url)).nativeSize
                let image = try PanoramaDecoder.developedImage(url, longEdge: Int((max(native.width, native.height) * scale).rounded()), whiteBalance: (5500, 0))
                let context = CIContext(mtlDevice: device, options: [.workingColorSpace: PanoramaDecoder.space, .workingFormat: CIFormat.RGBAh, .cacheIntermediates: false])
                let w = Int(image.extent.width), h = Int(image.extent.height); size = CGSize(width: w, height: h)
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
                descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]; descriptor.storageMode = .private
                let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
                let commands = try XCTUnwrap(device.makeCommandQueue()?.makeCommandBuffer())
                context.render(image, to: texture, commandBuffer: commands, bounds: image.extent, colorSpace: PanoramaDecoder.space)
                commands.commit(); commands.waitUntilCompleted()
            }
            lock.withLock { running = false }
            print(String(format: "DECODE scale %.3f → %d × %d: %.0f → peak %.0f MB (+%.0f)", scale, Int(size.width), Int(size.height), before, peak, peak - before))
        }
    }
}
