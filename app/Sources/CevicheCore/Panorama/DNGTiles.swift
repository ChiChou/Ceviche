import Foundation
import CoreGraphics

/// A merge larger than macOS develops as one DNG (`PanoramaDNGWriter.developableSide`), kept as a grid of DNG tiles
/// that one `RawRenderer` develops as a single picture. Apple's decoder works pixel by pixel on these linear DNGs (no
/// local tone map, sharpening or noise reduction), so the tiles meet without a seam, and every edit after the decoder
/// sees the whole picture. Written beside `url` with a manifest in place of the one DNG; read with `renderer(for:)`.
public enum DNGTiles {
    struct Tile: Codable {
        let file: String
        /// From the top left, in pixels of the whole picture.
        let x: Int, y: Int, width: Int, height: Int
    }
    struct Manifest: Codable {
        let width: Int, height: Int
        let tiles: [Tile]
    }

    static func manifestURL(for url: URL) -> URL { url.appendingPathExtension("tiles") }

    /// Writes `image` as tiles no larger than the decoder develops, each with `writer`'s metadata.
    static func write(_ image: PanoramaRaster, with writer: PanoramaDNGWriter, to url: URL,
                      progress: (Double) -> Void = { _ in }, cancelled: () -> Bool = { false }) throws {
        let limit = PanoramaDNGWriter.developableSide
        let columns = (image.width + limit - 1) / limit, rows = (image.height + limit - 1) / limit
        let tileWidth = (image.width + columns - 1) / columns, tileHeight = (image.height + rows - 1) / rows
        let stem = url.deletingPathExtension().lastPathComponent
        var tiles: [Tile] = []
        var writer = writer
        writer.preview = nil
        writer.scratch = true
        for row in 0..<rows {
            for column in 0..<columns {
                if cancelled() { throw CancellationError() }
                let x = column * tileWidth, y = row * tileHeight
                let width = min(tileWidth, image.width - x), height = min(tileHeight, image.height - y)
                var rgba = [Float](repeating: 0, count: width * height * 4)
                image.rgba.withUnsafeBufferPointer { source in
                    rgba.withUnsafeMutableBufferPointer { tile in
                        for line in 0..<height {
                            let from = ((y + line) * image.width + x) * 4
                            tile.baseAddress!.advanced(by: line * width * 4).update(from: source.baseAddress!.advanced(by: from), count: width * 4)
                        }
                    }
                }
                let file = "\(stem)-tile\(tiles.count + 1).dng"
                let done = Double(tiles.count), count = Double(rows * columns)
                try writer.write(PanoramaRaster(width: width, height: height, rgba: rgba), to: url.deletingLastPathComponent().appendingPathComponent(file),
                                 progress: { progress((done + $0) / count) }, cancelled: cancelled)
                tiles.append(Tile(file: file, x: x, y: y, width: width, height: height))
            }
        }
        try JSONEncoder().encode(Manifest(width: image.width, height: image.height, tiles: tiles)).write(to: manifestURL(for: url))
    }

    /// The renderer for the DNG at `url`, or for the tiles written in its place.
    public static func renderer(for url: URL) throws -> RawRenderer {
        let manifestURL = manifestURL(for: url)
        guard !FileManager.default.fileExists(atPath: url.path), FileManager.default.fileExists(atPath: manifestURL.path) else {
            return try RawRenderer(sourceURL: url)
        }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL))
        let folder = url.deletingLastPathComponent()
        // Core Image counts rows from the bottom.
        let tiles = manifest.tiles.map { tile in
            (url: folder.appendingPathComponent(tile.file),
             rect: CGRect(x: tile.x, y: manifest.height - tile.y - tile.height, width: tile.width, height: tile.height))
        }
        return try RawRenderer(sourceURL: tiles[0].url, tiles: tiles, canvas: CGSize(width: manifest.width, height: manifest.height))
    }
}
