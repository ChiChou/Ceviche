import CoreImage
import Foundation

/// The everyday snapshot's looks: the single-use camera's flash, and the print that lived in a wallet. Both are sized
/// from the long side and seeded from nothing but their settings, so the preview and the file agree.
extension FilterRenderer {
    // MARK: Disposable Flash

    /// A single-use camera's flash and plastic lens: what is near (bright in a wide blur of the picture, as a flash lights
    /// what is close) keeps its light and the rest falls away by stops, with a hot centre and dark corners; the corners
    /// soften, contrast hardens, the lab's cast and coarse grain go over it all.
    static func disposable(_ image: CIImage, filter: CreativeFilter) -> CIImage {
        let extent = image.extent, long = max(extent.width, extent.height)
        guard filter.amount > 0, extent.width > 8, extent.height > 8 else { return image }
        let source = image.clampedToExtent()
        let near = source.applyingGaussianBlur(sigma: long * 0.03).cropped(to: extent)
        let soft = source.applyingGaussianBlur(sigma: max(0.6, long * 0.0015)).cropped(to: extent)
        // Grain about a 1800th of the long side across, whatever the file's size.
        let scale = max(1, long / 1800)
        let noise = CIFilter(name: "CIRandomGenerator")!.outputImage!
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .applyingGaussianBlur(sigma: 0.35 * scale)
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY)).cropped(to: extent)
        let parameters = CIVector(x: filter.amount / 100, y: filter["flash"] / 100, z: filter["grain"] / 100, w: filter["tone"].rounded())
        return flash.apply(extent: extent, arguments: [image, soft, near, noise, CIVector(cgRect: extent), parameters])!
    }

    private static let flash = kernel("filterDisposable",
        "coreimage::sample_t s, coreimage::sample_t soft, coreimage::sample_t near, coreimage::sample_t noise, float4 rect, float4 p, coreimage::destination dest", """
        float amount = p.x, flash = p.y, grain = p.z;
        float2 uv = (dest.coord() - rect.xy) / rect.zw * 2.0 - 1.0;
        float2 aspect = rect.zw / max(rect.z, rect.w);
        float r2 = dot(uv * aspect, uv * aspect) / dot(aspect, aspect);
        float3 x = mix(s.rgb, soft.rgb, smoothstep(0.3, 1.0, r2) * amount);
        float lit = smoothstep(0.01, 0.2, dot(near.rgb, float3(0.2126, 0.7152, 0.0722)));
        x *= exp2(amount * (flash * (0.5 * lit - 1.8 * (1.0 - lit)) - (0.3 + 0.9 * flash) * r2));
        float3 over = max(x - 1.0, 0.0);
        float3 e = pow(clamp(x, 0.0, 1.0), float3(1.0 / 2.2));
        e = clamp((e - 0.45) * (1.0 + 0.3 * amount) + 0.45, 0.0, 1.0);
        float3 cast = p.w < 0.5 ? float3(0.95, 1.04, 0.95) : p.w < 1.5 ? float3(1.0) : float3(1.05, 1.0, 0.9);
        e *= mix(float3(1.0), cast, amount);
        e += (noise.r - 0.5) * grain * amount * 0.22 * (0.35 + 2.6 * e * (1.0 - e));
        return float4(pow(clamp(e, 0.0, 1.0), float3(2.2)) + over, s.a);
        """)

    // MARK: Worn Print

    /// A print carried and handled for years: folded in half or in quarters (a ridge of light along the fold, a shadow on
    /// one side, the emulsion cracked to the paper in places), its corners rounded off and worn to paper, specks gone
    /// from its edges. Variation moves the folds and the wear.
    static func worn(_ image: CIImage, filter: CreativeFilter) -> CIImage {
        let extent = image.extent
        guard filter.amount > 0, extent.width > 8, extent.height > 8 else { return image }
        let parameters = CIVector(x: filter.amount / 100, y: filter["folds"].rounded(), z: filter["wear"] / 100, w: filter["variation"].rounded() + 1)
        return wear.apply(extent: extent, arguments: [image, CIVector(cgRect: extent), parameters]) ?? image
    }

    private static let wear = try! CIKernel.kernels(withMetalString: """
        #include <metal_stdlib>
        #include <CoreImage/CoreImage.h>
        using namespace metal;
        static float wornHash(float2 p) { return fract(sin(dot(p, float2(127.1, 311.7))) * 43758.5453); }
        static float wornNoise(float2 p) {
            float2 i = floor(p), f = fract(p);
            f = f * f * (3.0 - 2.0 * f);
            return mix(mix(wornHash(i), wornHash(i + float2(1, 0)), f.x), mix(wornHash(i + float2(0, 1)), wornHash(i + float2(1, 1)), f.x), f.y);
        }
        static float wornFbm(float2 p) { return 0.5 * wornNoise(p) + 0.3 * wornNoise(p * 2.1 + 17.0) + 0.2 * wornNoise(p * 4.3 + 41.0); }
        // A fold across the print at `at` (distance from it in long-side units, signed) along `along`.
        static float3 wornFold(float3 c, float d, float along, float seed, float amount, float3 paper) {
            d += (wornFbm(float2(along * 40.0, seed)) - 0.5) * 0.002;
            float ridge = exp(-d * d / (2.0 * 0.0016 * 0.0016));
            // The paper bends away on one side of the fold and toward the light on the other.
            float shade = d > 0.0 ? 0.4 * exp(-d / 0.012) : -0.18 * exp(d / 0.008);
            float crack = step(0.6, wornFbm(float2(along * 260.0, seed * 3.0))) * exp(-d * d / (2.0 * 0.0005 * 0.0005));
            c *= 1.0 - shade * amount;
            c = mix(c, c * 1.4 + 0.06, ridge * 0.7 * amount);
            return mix(c, paper, crack * amount);
        }
        extern "C" [[ stitchable ]] float4 filterWornPrint(coreimage::sample_t s, float4 rect, float4 p, coreimage::destination dest) {
            float amount = p.x, folds = p.y, wear = p.z, seed = p.w * 7.31;
            float long_ = max(rect.z, rect.w);
            float2 q = (dest.coord() - rect.xy) / long_;
            float2 size = rect.zw / long_;
            float3 paper = float3(0.83, 0.8, 0.72);
            float3 c = s.rgb;
            // Halving folds the long side; quarters fold the short one too.
            bool wide = rect.z >= rect.w;
            if (folds > 0.5) {
                float at = (wide ? size.x : size.y) * (0.5 + (wornHash(float2(seed, 1.0)) - 0.5) * 0.06);
                float tilt = (wornHash(float2(seed, 2.0)) - 0.5) * 0.03;
                float along = wide ? q.y : q.x;
                c = wornFold(c, (wide ? q.x : q.y) - at - tilt * along, along, seed, amount, paper);
            }
            if (folds > 1.5) {
                float at = (wide ? size.y : size.x) * (0.5 + (wornHash(float2(seed, 3.0)) - 0.5) * 0.06);
                float along = wide ? q.x : q.y;
                c = wornFold(c, at - (wide ? q.y : q.x), along, seed + 5.0, amount, paper);
            }
            // Corners worn round to the paper, each by its own amount, the edge ragged.
            float worn = 0.0;
            for (int i = 0; i < 4; i++) {
                float2 corner = float2(i % 2 == 0 ? 0.0 : size.x, i < 2 ? 0.0 : size.y);
                float2 v = q - corner;
                float reach = wear * 0.045 * (0.4 + wornHash(float2(seed, 10.0 + float(i))));
                float ragged = reach * (0.75 + 0.5 * wornFbm(normalize(v + 1e-6) * 6.0 + seed + float(i)));
                worn = max(worn, smoothstep(ragged, ragged * 0.8, length(v)));
            }
            // Specks off the edges, thicker where hands held it.
            float edge = min(min(q.x, size.x - q.x), min(q.y, size.y - q.y));
            float specks = step(1.0 - 0.3 * wear, wornFbm(q * 240.0 + seed)) * smoothstep(0.004 + 0.02 * wear, 0.0, edge);
            c = mix(c, paper, max(worn, specks) * amount);
            return float4(c, s.a);
        }
        """)[0] as! CIColorKernel
}
