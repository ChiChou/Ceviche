import XCTest
import CevicheCore
@testable import CevicheMac

final class CardImportFilterTests: XCTestCase {
    @MainActor func testCameraBatchesRespectBulkAndIndividualSelections() {
        let model = CardImportModel(camera: CameraImportModel())
        func photo(_ name: String, present: Bool = false) -> ImportCandidate {
            ImportCandidate(locator: .volume(uuid: "camera", relativePath: name), url: nil,
                            filename: name, folder: "", fingerprint: ImportFingerprint(name: name, size: nil, captureTime: nil),
                            modified: nil, present: present)
        }
        let first = photo("1.ARW"), second = photo("2.ARW"), old = photo("3.ARW", present: true)
        model.updateCameraCandidates([first], scanning: true)
        XCTAssertTrue(model.allShownSelected)
        model.allShownSelected = false
        model.updateCameraCandidates([first, second], scanning: true)
        XCTAssertTrue(model.chosen.isEmpty)
        model.allShownSelected = true
        model.selected.remove(first.id)
        model.updateCameraCandidates([first, second, old], scanning: true)
        XCTAssertEqual(model.selected, [second.id, old.id])
        model.selectNew()
        model.updateCameraCandidates([first, old, photo("4.ARW"), photo("5.ARW", present: true)], scanning: true)
        XCTAssertEqual(model.chosen.map(\.filename), ["1.ARW", "4.ARW"])
        model.allShownSelected = false
        model.updateCameraCandidates([first, photo("6.ARW")], scanning: false)
        XCTAssertTrue(model.chosen.isEmpty)
        model.updateCameraCandidates([first, photo("7.ARW")], scanning: false)
        XCTAssertEqual(model.chosen.map(\.filename), ["7.ARW"])
    }

    @MainActor func testKindFilterAndSelectAllFollowTheShownPhotos() async throws {
        let (directory, jpeg) = try EditorFixtures.photo()
        defer { try? FileManager.default.removeItem(at: directory) }
        let card = directory.appendingPathComponent("DCIM")
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        for name in ["DSC001.JPG", "DSC002.JPG", "DSC003.JPEG"] { try FileManager.default.copyItem(at: jpeg, to: card.appendingPathComponent(name)) }
        let model = CardImportModel(request: CardImportRequest(roots: [card], title: "Card", defaultMode: .copy))
        model.start(store: try CatalogStore(root: directory.appendingPathComponent("Catalog")))
        for _ in 0..<50 where model.scanning { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(model.candidates.count, 3)
        XCTAssertEqual(model.availableKinds.map(\.kind), ["JPEG", "JPG"]); XCTAssertEqual(model.availableKinds.map(\.count), [1, 2])
        XCTAssertTrue(model.allShownSelected, "New photos start selected")
        model.toggleKind("JPEG")
        XCTAssertEqual(model.shown.count, 2, "A chip hides its type")
        XCTAssertEqual(model.chosen.count, 2, "Hidden photos stay selected but do not import")
        model.allShownSelected = false
        XCTAssertEqual(model.selected.count, 1, "Unchecking Select All only drops the shown photos")
        XCTAssertFalse(model.allShownSelected)
        model.allShownSelected = true
        XCTAssertEqual(model.selected.count, 3)
        model.toggleKind("JPG")
        XCTAssertTrue(model.shown.isEmpty, "Every type can be hidden; the grid then says so")
        model.toggleKind("JPEG"); model.toggleKind("JPG")
        XCTAssertTrue(model.hiddenKinds.isEmpty); XCTAssertEqual(model.shown.count, 3)
    }
}
