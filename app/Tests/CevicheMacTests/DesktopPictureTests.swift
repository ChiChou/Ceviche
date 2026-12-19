import XCTest
@testable import CevicheMac
import CevicheCore

final class DesktopPictureTests: XCTestCase {
    @MainActor func testDesktopKeepsAspectAndEnoughPixelsForFill() async throws {
        let target = CGSize(width: 3840, height: 2160)
        for (source, expected) in [(CGSize(width: 6000, height: 4000), CGSize(width: 3840, height: 2560)),
                                   (CGSize(width: 4000, height: 6000), CGSize(width: 3840, height: 5760)),
                                   (CGSize(width: 9000, height: 3000), CGSize(width: 6480, height: 2160)),
                                   (CGSize(width: 800, height: 600), CGSize(width: 800, height: 600))] {
            let settings = DesktopPicture.settings(source: source, target: target)
            try settings.validate()
            XCTAssertEqual(settings.format, .jpeg)
            XCTAssertFalse(settings.includeLocation)
            XCTAssertFalse(settings.includeMetadata)
            XCTAssertNil(settings.sizing.frame)
            XCTAssertEqual(try settings.sizing.dimensions(for: source).size, expected)
        }
    }
}
