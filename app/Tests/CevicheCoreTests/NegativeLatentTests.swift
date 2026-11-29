import XCTest
import CoreGraphics
@testable import CevicheCore

/// A Convert Negative session saved as a latent image: what it keeps survives the round trip, and payloads that don't
/// fit their sources are refused.
final class NegativeLatentTests: XCTestCase {
    private let inversion = NegativeInversion(base: SIMD3(0.8, 0.4, 0.2), density: SIMD3(3, 3.2, 3.4), gamma: SIMD3(1, 1.1, 0.9), stops: 8, monochrome: false)
    private let quad = FrameQuad(corners: [CGPoint(x: 0.1, y: 0.1), CGPoint(x: 0.9, y: 0.12), CGPoint(x: 0.88, y: 0.9), CGPoint(x: 0.1, y: 0.9)])

    private func session() -> NegativeLatent {
        var frames = ["a", "b", "c"].map { NegativeLatent.Frame(assetID: $0) }
        frames[0].frame = quad; frames[0].frameSet = true; frames[0].film = .color
        frames[0].orientation = NegativeOrientation().rotated(clockwise: true).flipped(horizontal: true)
        frames[0].base = SIMD3(0.7, 0.35, 0.18); frames[0].inversion = inversion
        frames[1].excluded = true
        frames[2].film = .blackAndWhite; frames[2].filmSet = true; frames[2].inversion = inversion; frames[2].apart = true
        frames[0].print = NegativePrint(stock: "portra400", paper: "paper")
        return NegativeLatent(frames: frames, roll: true, rollStarts: ["c"], rollsDecided: true, proposedRolls: [["a"], ["c"]], shown: 2)
    }

    func testRoundTripsThroughALatentImage() throws {
        let saved = session()
        let latent = try LatentImage(catalogID: "catalog", sources: [], negative: saved, width: 300, height: 200)
        // Sources are checked against the payload, in order: this one has none.
        XCTAssertEqual(latent.type, LatentImage.negative)
        XCTAssertThrowsError(try latent.negativeSettings())
        let decoded = try JSONDecoder().decode(NegativeLatent.self, from: latent.settings).validated(sources: ["a", "b", "c"])
        XCTAssertEqual(decoded, saved)
        XCTAssertEqual(decoded.included, ["a", "c"])
        XCTAssertTrue(decoded.hasRollInversions, "a scan left out needs no inversion")
        let choices = decoded.choices
        XCTAssertEqual(choices["a"]?.frame, quad)
        XCTAssertEqual(choices["a"]?.orientation, saved.frames[0].orientation)
        XCTAssertEqual(choices["a"]?.inversion, inversion)
        XCTAssertEqual(choices["a"]?.print, saved.frames[0].print)
        XCTAssertNil(choices["c"]?.print, "each roll its own paper")
        XCTAssertNil(choices["b"]?.frame, "a scan never looked at finds its frame as before")
    }

    func testRefusesPayloadsThatDontFit() throws {
        let saved = session()
        XCTAssertThrowsError(try saved.validated(sources: ["a", "c", "b"]), "the scans' order")
        XCTAssertThrowsError(try saved.validated(sources: ["a", "b"]))
        var bad = saved
        bad.rollStarts = ["a"]
        XCTAssertThrowsError(try bad.validated(sources: ["a", "b", "c"]), "a roll can't start at the first scan")
        bad = saved; bad.rollStarts = ["b"]
        XCTAssertThrowsError(try bad.validated(sources: ["a", "b", "c"]), "nor at one left out")
        bad = saved; bad.frames[0].frame = FrameQuad(corners: [.zero, CGPoint(x: 1, y: 1), CGPoint(x: 1, y: 0), CGPoint(x: 0, y: 1)])
        XCTAssertThrowsError(try bad.validated(sources: ["a", "b", "c"]), "crossed corners")
        bad = saved; bad.frames[0].inversion?.density = SIMD3(.nan, 1, 1)
        XCTAssertThrowsError(try bad.validated(sources: ["a", "b", "c"]))
        bad = saved; for i in bad.frames.indices { bad.frames[i].excluded = true }
        XCTAssertThrowsError(try bad.validated(sources: ["a", "b", "c"]), "nothing left to convert")
        bad = saved; bad.shown = 3
        XCTAssertThrowsError(try bad.validated(sources: ["a", "b", "c"]))
        // An orientation can only be one of eight.
        let json = #"{"quarterTurns":4,"mirrored":false}"#.data(using: .utf8)!
        XCTAssertThrowsError(try JSONDecoder().decode(NegativeOrientation.self, from: json))
    }

    /// Inversions from another measurement are measured again; what was chosen by hand stays.
    func testOtherAnalysisVersionDropsInversions() throws {
        var saved = session()
        saved.analysisVersion = NegativeLatent.currentAnalysis + 1
        let current = try saved.validated(sources: ["a", "b", "c"])
        XCTAssertEqual(current.analysisVersion, NegativeLatent.currentAnalysis)
        XCTAssertFalse(current.hasRollInversions)
        XCTAssertTrue(current.frames.allSatisfy { $0.inversion == nil && !$0.apart })
        XCTAssertEqual(current.frames[0].frame, quad)
        XCTAssertTrue(current.frames[0].frameSet)
        XCTAssertEqual(current.frames[2].film, .blackAndWhite)
    }

    /// The strip's positive comes from the small frame alone, turned as the scan is.
    func testThumbnailPositiveFollowsOrientation() throws {
        let rgba = [Float](repeating: 0.3, count: 120 * 80 * 4)
        let thumbnail = NegativeThumbnail(rgba: rgba, width: 120, height: 80)
        let upright = try XCTUnwrap(thumbnail.positive(inversion, orientation: NegativeOrientation()))
        XCTAssertEqual([upright.width, upright.height], [120, 80])
        let turned = try XCTUnwrap(thumbnail.positive(inversion, orientation: NegativeOrientation().rotated(clockwise: true)))
        XCTAssertEqual([turned.width, turned.height], [80, 120])
    }
}
