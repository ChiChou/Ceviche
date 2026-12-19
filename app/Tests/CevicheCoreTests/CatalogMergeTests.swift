import XCTest
@testable import CevicheCore

final class CatalogMergeTests: XCTestCase {
    func testCopiesReferencesAndRepeatImport() async throws {
        let (folder, file) = try CatalogTests().fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try CatalogStore(root: folder.appendingPathComponent("Source"))
        let destination = try CatalogStore(root: folder.appendingPathComponent("Destination"))
        let reference = try CatalogImporter.prepare(file).0
        let copy = try CatalogImporter.prepare(file, options: .init(mode: .copy, catalogRoot: source.root)).0
        _ = try await source.insert(reference, thumbnail: nil)
        _ = try await source.insert(copy, thumbnail: nil)
        var edits = Adjustments()
        edits.exposure = 1.3
        _ = try await source.saveEdits(edits, assetID: copy.id, baseline: Adjustments())
        _ = try await source.createSnapshot(name: "Bright", adjustments: edits, thumbnail: nil, assetID: copy.id)
        let ids = [reference.id, copy.id]
        let album = try await source.createAlbum(name: "Trip", assetIDs: ids)
        try await source.stack(ids, cover: reference.id)
        let collision = try CatalogImporter.copyIntoCatalog(file, sidecar: nil, root: destination.root, captureDay: copy.captureDay).0
        let result = try await destination.importCatalog(destination.prepareCatalogImport(from: source.root), choices: [:])
        XCTAssertEqual(result.failures, [])
        XCTAssertEqual(Set(result.imported), Set(ids))
        let imported = try await destination.asset(copy.id)
        let other = try await destination.asset(reference.id)
        XCTAssertEqual(other.origin, reference.origin)
        XCTAssertFalse(other.isCopy)
        XCTAssertEqual(imported.stackID, reference.id)
        XCTAssertTrue(imported.isCopy)
        let url = CatalogImporter.sourceURL(for: imported, root: destination.root)
        XCTAssertNotEqual(url.path, collision.path)
        XCTAssertTrue(url.path.hasPrefix(destination.root.path + "/"))
        XCTAssertEqual(try Data(contentsOf: url), try Data(contentsOf: file))
        let saved = try await destination.savedAdjustments(of: imported)
        XCTAssertEqual(saved?.exposure, edits.exposure)
        let before = try await source.history(assetID: copy.id)
        let after = try await destination.history(assetID: copy.id)
        XCTAssertEqual(before.map(\.id), after.map(\.id))
        let snapshots = try await destination.snapshots(assetID: copy.id)
        XCTAssertEqual(snapshots.first?.name, "Bright")
        let members = try await destination.activeAlbumPhotoIDs(album.id)
        XCTAssertEqual(Set(members), Set(ids))
        let again = try await destination.importCatalog(destination.prepareCatalogImport(from: source.root), choices: [:])
        XCTAssertEqual(again.skipped, 2)
        XCTAssertTrue(again.imported.isEmpty)
    }

    func testMissingOriginalAndSelfImport() async throws {
        let (folder, file) = try CatalogTests().fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try CatalogStore(root: folder.appendingPathComponent("Source"))
        let destination = try CatalogStore(root: folder.appendingPathComponent("Destination"))
        let copy = try CatalogImporter.prepare(file, options: .init(mode: .copy, catalogRoot: source.root)).0
        _ = try await source.insert(copy, thumbnail: nil)
        try FileManager.default.removeItem(atPath: copy.sourcePath)
        let result = try await destination.importCatalog(destination.prepareCatalogImport(from: source.root), choices: [:])
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertTrue(result.imported.isEmpty)
        do {
            _ = try await destination.prepareCatalogImport(from: destination.root)
            XCTFail("Accepted the destination as a source")
        } catch is EditorError {}
    }

    func testPreflightSkipAndReplace() async throws {
        let (folder, file) = try CatalogTests().fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try CatalogStore(root: folder.appendingPathComponent("Source"))
        let destination = try CatalogStore(root: folder.appendingPathComponent("Destination"))
        let incoming = try CatalogImporter.prepare(file).0
        let current = try CatalogImporter.prepare(file, options: .init(mode: .copy, catalogRoot: destination.root)).0
        _ = try await source.insert(incoming, thumbnail: nil)
        _ = try await destination.insert(current, thumbnail: nil)
        var ours = current.info.defaults, theirs = incoming.info.defaults
        ours.exposure = 1.0
        theirs.exposure = 2.0
        theirs.contrast = 12
        _ = try await source.saveEdits(theirs, assetID: incoming.id, baseline: incoming.info.defaults)
        _ = try await destination.saveEdits(ours, assetID: current.id, baseline: current.info.defaults)
        var metadata = incoming.metadata
        metadata.rating = 5
        try await source.updateMetadata(metadata, assetID: incoming.id)

        let plan = try await destination.prepareCatalogImport(from: source.root)
        XCTAssertEqual(plan.conflicts.map(\.id), [incoming.id])
        let conflict = try XCTUnwrap(plan.conflicts.first)
        let currentPreview = try await plan.preview(for: conflict, incoming: false, store: destination)
        let incomingPreview = try await plan.preview(for: conflict, incoming: true, store: destination)
        XCTAssertFalse(currentPreview.isEmpty)
        XCTAssertFalse(incomingPreview.isEmpty)
        XCTAssertNotEqual(currentPreview, incomingPreview)
        let untouched = try await destination.savedAdjustments(of: current.asset)
        XCTAssertEqual(untouched?.exposure, 1)
        let kept = try await destination.importCatalog(plan, choices: [incoming.id: .keep])
        XCTAssertEqual(kept.skipped, 1)
        let afterSkip = try await destination.savedAdjustments(of: current.asset)
        XCTAssertEqual(afterSkip?.exposure, 1)
        let replaced = try await destination.importCatalog(plan, choices: [incoming.id: .replace])
        XCTAssertEqual(replaced.updated, [current.id])
        XCTAssertEqual(replaced.failures, [])
        let updated = try await destination.asset(current.id)
        XCTAssertEqual(updated.rating, 5)
        XCTAssertEqual(updated.origin, current.origin)
        let edits = try await destination.savedAdjustments(of: updated)
        XCTAssertEqual(edits?.exposure, 2)
        let stale = try await destination.importCatalog(plan, choices: [incoming.id: .replace])
        XCTAssertEqual(stale.failures.count, 1)
    }

    func testSameNameAndSizeWithDifferentBytesAreSeparate() async throws {
        let (folder, file) = try CatalogTests().fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try CatalogStore(root: folder.appendingPathComponent("Source"))
        let destination = try CatalogStore(root: folder.appendingPathComponent("Destination"))
        for store in [source, destination] {
            let photo = try CatalogImporter.prepare(file, options: .init(mode: .copy, catalogRoot: store.root)).0
            _ = try await store.insert(photo, thumbnail: nil)
            if store === destination {
                let url = URL(fileURLWithPath: photo.sourcePath)
                var bytes = try Data(contentsOf: url)
                bytes[bytes.count / 2] ^= 1
                try bytes.write(to: url)
            }
        }
        let plan = try await destination.prepareCatalogImport(from: source.root)
        XCTAssertTrue(plan.conflicts.isEmpty)
        let result = try await destination.importCatalog(plan, choices: [:])
        XCTAssertEqual(result.imported.count, 1)
        XCTAssertEqual(result.failures, [])
    }
}
