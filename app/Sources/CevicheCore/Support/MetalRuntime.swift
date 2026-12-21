import CoreGraphics
import CoreImage
import Foundation
import Metal

/// Process-wide Metal infrastructure shared by the GPU merge, analysis, and inspection engines:
/// one command queue per device, cached runtime-compiled MSL libraries and compute pipelines,
/// foreground-gated synchronous command submission, and flipped `CIImage` → `MTLTexture` upload.
enum MetalRuntime {
    private struct LibraryKey: Hashable {
        let device: ObjectIdentifier
        let name: String
        let safeMath: Bool
    }
    private struct PipelineKey: Hashable {
        let library: LibraryKey
        let function: String
    }

    private static let lock = NSLock()
    private static var queues: [ObjectIdentifier: MTLCommandQueue] = [:]
    private static var libraries: [LibraryKey: MTLLibrary] = [:]
    private static var pipelines: [PipelineKey: MTLComputePipelineState] = [:]

    /// Shared command queue for `device`, created once per device.
    static func queue(for device: MTLDevice) throws -> MTLCommandQueue {
        let key = ObjectIdentifier(device)
        if let existing = lock.withLock({ queues[key] }) { return existing }
        guard let created = device.makeCommandQueue() else { throw EditorError.noGPU }
        return lock.withLock {
            if let existing = queues[key] { return existing }
            queues[key] = created
            return created
        }
    }

    /// Compiles `source` once per `(device, name, safeMath)` and caches the resulting library.
    static func library(for device: MTLDevice, name: String, source: () -> String, safeMath: Bool = false) throws -> MTLLibrary {
        let key = LibraryKey(device: ObjectIdentifier(device), name: name, safeMath: safeMath)
        if let existing = lock.withLock({ libraries[key] }) { return existing }
        let options: MTLCompileOptions?
        if safeMath {
            let configured = MTLCompileOptions()
            configured.mathMode = .safe
            options = configured
        } else {
            options = nil
        }
        let compiled = try device.makeLibrary(source: source(), options: options)
        return lock.withLock {
            if let existing = libraries[key] { return existing }
            libraries[key] = compiled
            return compiled
        }
    }

    /// Returns cached compute pipelines for `functions` compiled from `source`.
    static func computePipelines(for device: MTLDevice, name: String, source: () -> String,
                                 functions: [String], safeMath: Bool = false) throws -> [String: MTLComputePipelineState] {
        let libKey = LibraryKey(device: ObjectIdentifier(device), name: name, safeMath: safeMath)
        var result: [String: MTLComputePipelineState] = [:]
        var missing: [String] = []
        lock.withLock {
            for fn in functions {
                if let cached = pipelines[PipelineKey(library: libKey, function: fn)] { result[fn] = cached }
                else { missing.append(fn) }
            }
        }
        if missing.isEmpty { return result }
        let lib = try library(for: device, name: name, source: source, safeMath: safeMath)
        var built: [String: MTLComputePipelineState] = [:]
        for fn in missing {
            guard let function = lib.makeFunction(name: fn) else {
                throw EditorError.invalidDocument("Missing Metal function \(fn)")
            }
            built[fn] = try device.makeComputePipelineState(function: function)
        }
        lock.withLock {
            for (fn, state) in built {
                let pKey = PipelineKey(library: libKey, function: fn)
                if let existing = pipelines[pKey] { result[fn] = existing }
                else { pipelines[pKey] = state; result[fn] = state }
            }
        }
        return result
    }

    /// Dispatches a 1D compute grid sized to the pipeline's threadgroup limit.
    static func dispatch1D(_ encoder: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, count: Int) {
        guard count > 0 else { return }
        let width = min(count, pipeline.maxTotalThreadsPerThreadgroup)
        encoder.dispatchThreads(MTLSize(width: count, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: width, height: 1, depth: 1))
    }

    /// Dispatches a 2D (or 1D when `height == 1`) compute grid sized to the pipeline's execution width.
    static func dispatch2D(_ encoder: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        if height == 1 {
            dispatch1D(encoder, pipeline, count: width)
            return
        }
        let tw = pipeline.threadExecutionWidth
        let th = max(1, pipeline.maxTotalThreadsPerThreadgroup / tw)
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
    }

    /// Waits for foreground GPU eligibility (iOS), commits, waits for completion, and throws any Metal command error.
    static func commitAndWait(_ commands: MTLCommandBuffer) throws {
        GPUForeground.wait()
        commands.commit()
        commands.waitUntilCompleted()
        if let error = commands.error { throw error }
    }

    /// Allocates or resizes `texture` as a private render-target texture matching `width × height` and renders `image`
    /// vertically flipped (Core Image bottom-left → Metal top-left) in linear extended sRGB.
    static func renderFlipped(_ image: CIImage, into texture: inout MTLTexture?, device: MTLDevice,
                              commands: MTLCommandBuffer, context: CIContext,
                              format: MTLPixelFormat = .rgba16Float,
                              colorSpace: CGColorSpace = PanoramaDecoder.space,
                              width: Int? = nil, height: Int? = nil) -> MTLTexture? {
        let w = width ?? Int(image.extent.width.rounded(.down))
        let h = height ?? Int(image.extent.height.rounded(.down))
        guard w > 0, h > 0 else { return nil }
        if texture == nil || texture!.width != w || texture!.height != h || texture!.pixelFormat != format {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
            descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
            descriptor.storageMode = .private
            texture = device.makeTexture(descriptor: descriptor)
        }
        guard let target = texture else { return nil }
        let flipped = image.transformed(by: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: CGFloat(h)))
        context.render(flipped, to: target, commandBuffer: commands,
                       bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: colorSpace)
        return target
    }

    /// Creates a non-caching linear extended-sRGB `CIContext`. Callers decoding full-size RAWs should create a fresh
    /// instance per decode so Core Image releases RAW decoder surfaces on deallocation.
    static func linearContext(device: MTLDevice? = nil, format: CIFormat = .RGBAh) -> CIContext {
        let options: [CIContextOption: Any] = [
            .workingColorSpace: PanoramaDecoder.space,
            .workingFormat: format,
            .cacheIntermediates: false
        ]
        return device.map { CIContext(mtlDevice: $0, options: options) } ?? CIContext(options: options)
    }
}
