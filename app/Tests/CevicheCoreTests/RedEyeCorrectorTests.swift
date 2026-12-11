import XCTest
import CoreImage
@testable import CevicheCore

final class RedEyeCorrectorTests: XCTestCase {
    /// A red pupil with a white catchlight on a brown iris, in skin.
    private func eye() throws -> CIImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 200, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 0.85, green: 0.65, blue: 0.55, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
        context.setFillColor(CGColor(srgbRed: 0.35, green: 0.22, blue: 0.12, alpha: 1)); context.fillEllipse(in: CGRect(x: 70, y: 70, width: 60, height: 60))
        context.setFillColor(CGColor(srgbRed: 0.6, green: 0.08, blue: 0.06, alpha: 1)); context.fillEllipse(in: CGRect(x: 85, y: 85, width: 30, height: 30))
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)); context.fillEllipse(in: CGRect(x: 102, y: 102, width: 5, height: 5))
        return CIImage(cgImage: try XCTUnwrap(context.makeImage()))
    }
    private func pixel(_ image: CIImage, _ x: Int, _ y: Int) -> [Double] {
        var p = [UInt8](repeating: 0, count: 4)
        CIContext().render(image, toBitmap: &p, rowBytes: 4, bounds: CGRect(x: x, y: y, width: 1, height: 1), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return p.prefix(3).map { Double($0) / 255 }
    }
    func testFindsTheRedPupilAndNeutralizesOnlyIt() throws {
        let image = try eye()
        let found = try XCTUnwrap(RedEyeCorrector.measure(image, around: CGPoint(x: 96, y: 98), eyeWidth: 120))
        XCTAssertEqual(found.center.x, 100, accuracy: 2); XCTAssertEqual(found.center.y, 100, accuracy: 2)
        XCTAssertGreaterThanOrEqual(found.radius, 15); XCTAssertLessThanOrEqual(found.radius, 26)
        let fixed = RedEyeCorrector.apply([found], to: image)
        let pupil = pixel(fixed, 92, 95)
        XCTAssertLessThan(pupil[0] - max(pupil[1], pupil[2]), 0.05, "The pupil is no longer red: \(pupil)")
        XCTAssertEqual(pixel(fixed, 104, 104)[1], pixel(image, 104, 104)[1], accuracy: 0.02, "The catchlight stays")
        for (x, y, what) in [(75, 100, "iris"), (10, 10, "skin"), (100, 125, "iris above the pupil")] {
            for (a, b) in zip(pixel(fixed, x, y), pixel(image, x, y)) { XCTAssertEqual(a, b, accuracy: 0.01, "The \(what) stays") }
        }
    }
    func testAnEyeThatIsNotRedIsLeftAlone() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 100, height: 100, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 0.85, green: 0.65, blue: 0.55, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
        context.setFillColor(CGColor(srgbRed: 0.05, green: 0.05, blue: 0.05, alpha: 1)); context.fillEllipse(in: CGRect(x: 40, y: 40, width: 20, height: 20))
        XCTAssertNil(RedEyeCorrector.measure(CIImage(cgImage: try XCTUnwrap(context.makeImage())), around: CGPoint(x: 50, y: 50), eyeWidth: 60))
    }
}
