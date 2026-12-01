import CoreGraphics
import CoreImage
import Foundation

/// The film print over small live pictures, as a camera's viewfinder shows a film's look before the photo is taken. The
/// picture is a display-referred frame (a camera's preview), taken as linear light: near enough for a viewfinder,
/// whose photo is then printed from its own RAW. Not thread-safe: one instance is used from one queue.
public final class FilmLivePreview: @unchecked Sendable {
    private let renderer = FilmSimulationRenderer()
    private let context = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
        .workingFormat: CIFormat.RGBAh,
        .cacheIntermediates: false,
    ])
    private static let output = CGColorSpace(name: CGColorSpace.displayP3)!

    public init() {}

    /// Whether the device has a GPU for the film print.
    public static var isAvailable: Bool { FilmCatalog.shared.isAvailable }

    /// Lets go of what the film print keeps between frames, once the viewfinder closes.
    public func releaseCaches() { renderer.releaseCaches() }

    /// `image` printed through `film`, at `longEdge` pixels on its long side at most; nil where it can't be rendered.
    public func render(_ image: CIImage, film: FilmSimulation, longEdge: Double) -> CGImage? {
        let extent = image.extent
        guard !extent.isEmpty, !extent.isInfinite else { return nil }
        let scale = min(1, longEdge / max(extent.width, extent.height))
        var scene = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        scene = scene.transformed(by: CGAffineTransform(translationX: -scene.extent.minX, y: -scene.extent.minY))
        scene = scene.cropped(to: scene.extent.integral)
        // No key: a live frame is developed once and never asked for again.
        let printed = renderer.apply(film.rendered, to: scene)
        return context.createCGImage(printed, from: printed.extent, format: .RGBA8, colorSpace: Self.output)
    }
}
