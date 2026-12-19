import Foundation
import GRDB

public struct CatalogMergeResult: Sendable {
    public let batchID = UUID().uuidString
    public let date = Date()
    public var imported: [String] = []
    public var updated: [String] = []
    public var skipped = 0
    public var failures: [String] = []
}

extension CatalogStore {
    /// Read directly so importing never opens a preview store, runs migrations or starts sync on the source.
    public func prepareCatalogImport(from root: URL) async throws -> CatalogImportPlan {
        guard let source = try CatalogManifest.load(root: root) else {
            throw EditorError.invalidDocument(L10n.tr("This folder does not contain a Ceviche catalog."))
        }
        guard root.resolvingSymlinksInPath().path != self.root.resolvingSymlinksInPath().path else {
            throw EditorError.invalidDocument(L10n.tr("Choose a different catalog."))
        }
        var config = Configuration()
        config.readonly = true
        let reader = try DatabaseQueue(path: root.appendingPathComponent("catalog.sqlite").path, configuration: config)
        try await reader.read { db in
            if try Self.migrator.hasBeenSuperseded(db) { throw CatalogOpenError.newer }
            guard try Self.migrator.hasCompletedMigrations(db) else { throw CatalogOpenError.earlier }
        }
        let originals = source.kind == .cloud ? source.originals.map { URL(fileURLWithPath: $0) } ?? root : root
        let storage = ResourceStorage.shared.scoped(to: source.kind)
        let (ids, matches) = try conflicts(reader: reader, root: root, originals: originals)
        return CatalogImportPlan(reader: reader, root: root, originals: originals, storage: storage, destination: self.root,
                                 ids: ids, conflicts: matches)
    }

    public func importCatalog(_ plan: CatalogImportPlan, choices: [String: CatalogDuplicateChoice],
                              progress: @Sendable (Int, Int, String) -> Void = { _, _, _ in }) async throws -> CatalogMergeResult {
        guard plan.destination == root else { throw EditorError.invalidDocument(L10n.tr("Choose a different catalog.")) }
        let reader = plan.reader, ids = plan.ids
        let conflicts = Dictionary(uniqueKeysWithValues: plan.conflicts.map { ($0.id, $0) })
        var result = CatalogMergeResult()
        var groups: [String: [String]] = [:]
        var members: [String: String] = [:]
        for (index, id) in ids.enumerated() {
            if Task.isCancelled { break }
            var name = id
            do {
                let (asset, group, inserted) = try mergePhoto(id, plan: plan, conflict: conflicts[id],
                                                            choice: choices[id] ?? .keep, batch: result, name: &name)
                members[id] = asset.id
                if inserted {
                    result.imported.append(asset.id)
                    if let group { groups[group, default: []].append(asset.id) }
                } else if conflicts[id] != nil, choices[id] == .replace {
                    result.updated.append(asset.id)
                } else { result.skipped += 1 }
            } catch { result.failures.append("\(name): \(error.localizedDescription)") }
            progress(index + 1, ids.count, name)
            await Task.yield()
        }
        for (cover, photos) in groups where photos.count > 1 {
            do { try stack(photos, cover: members[cover]) } catch { result.failures.append(error.localizedDescription) }
        }
        do { try mergeAlbums(reader, members: members) }
        catch { result.failures.append(error.localizedDescription) }
        return result
    }

    private func mergePhoto(_ id: String, plan: CatalogImportPlan, conflict: CatalogImportPlan.Conflict?,
                            choice: CatalogDuplicateChoice, batch: CatalogMergeResult, name: inout String) throws -> (CatalogAsset, String?, Bool) {
        try plan.reader.read { db in
            guard var asset = try CatalogAsset.fetchOne(db, key: id), asset.inLibrary,
                  let exif = try CatalogExif.fetchOne(db, key: id) else { throw EditorError.invalidDocument(L10n.tr("Photo not found.")) }
            name = asset.filename
            if let conflict {
                guard asset.origin == conflict.origin, asset.renderKey == conflict.sourceKey, asset.updatedAt == conflict.sourceUpdatedAt else {
                    throw EditorError.invalidDocument(L10n.tr("Photo changed during import."))
                }
                switch choice {
                case .keep: return (try self.asset(conflict.destinationID), nil, false)
                case .replace:
                    return (try replaceDuplicate(conflict, incoming: asset, source: db, storage: plan.storage), nil, false)
                }
            } else if let existing = try database.readSync({ try CatalogAsset.fetchOne($0, key: id) }) { return (existing, nil, false) }
            let group = asset.stackID
            asset.stackID = nil
            asset.importBatchID = batch.batchID
            asset.importedAt = batch.date
            asset.updatedAt = batch.date
            asset.thumbnailKey = nil
            asset.thumbnailRenderKey = nil
            asset.analysisOrigin = "local"
            asset.analysisVersion = nil
            var copied: URL?
            var committed = false
            defer { if !committed, let copied { try? FileManager.default.removeItem(at: copied) } }
            if case .catalog = asset.locator {
                let file = try CatalogImportPlan.original(asset, root: plan.root, originals: plan.originals)
                let grant = file.startAccessingSecurityScopedResource()
                defer { if grant { file.stopAccessingSecurityScopedResource() } }
                let day = asset.captureDay.contains("/") ? "" : asset.captureDay
                let (url, path) = try CatalogImporter.copyIntoCatalog(file, sidecar: nil, root: originalsRoot, captureDay: day)
                copied = url
                asset.sourcePath = url.path
                asset.origin = AssetLocator.catalog(relativePath: path).string
                asset.importPath = asset.origin
                asset.bookmark = nil
                asset.isCopy = true
            } else {
                // Relinking changes the locator but can leave a catalog-relative import key behind.
                asset.importPath = asset.origin
                if let existing = try existingImport(asset.importPath) { return (existing, nil, false) }
            }

            var development = try Self.development(id, db)
            let snapshots = try CatalogSnapshot.filter(CatalogSnapshot.Columns.assetID == id).fetchAll(db)
            let history = try CatalogRevision.filter(CatalogRevision.Columns.assetID == id).fetchAll(db)
            try database.writeSync { destination in
                // Each catalog owns its mask blobs and look resources. Re-encode every development against
                // the new owner, keeping revision IDs, timestamps and thumbnails intact.
                func transfer(_ payload: Data) throws -> Data {
                    let edits = try Self.decodeDevelopment(payload, db, resources: plan.storage)
                    return try Self.encodeDevelopment(edits, destination, assetID: asset.id, resources: resources)
                }
                try asset.insert(destination)
                try exif.insert(destination)
                development.adjustmentsData = try development.adjustmentsData.map(transfer)
                try development.insert(destination)
                for var snapshot in snapshots {
                    snapshot.payload = try transfer(snapshot.payload)
                    try snapshot.insert(destination)
                }
                for var revision in history {
                    if revision.kind == .edit { revision.payload = try transfer(revision.payload) }
                    try revision.insert(destination)
                }
                if !asset.isLatent { try CatalogAnalysisJob(assetID: asset.id).insert(destination) }
                try Self.analysisChanged(destination)
            }
            committed = true
            return (asset, group, true)
        }
    }

    private func mergeAlbums(_ reader: DatabaseQueue, members: [String: String]) throws {
        try reader.read { db in
            for album in try CatalogAlbum.fetchAll(db) {
                let ids = try String.fetchAll(db, sql: "SELECT assetID FROM albumAsset WHERE albumID = ? ORDER BY position", arguments: [album.id])
                    .compactMap { members[$0] }
                guard !ids.isEmpty else { continue }
                try database.writeSync { destination in
                    if try !CatalogAlbum.exists(destination, key: album.id) {
                        try album.insert(destination)
                        try destination.execute(sql: "UPDATE album SET updatedAt = ? WHERE id = ?", arguments: [Date(), album.id])
                    }
                    try Self.addToAlbum(album.id, assetIDs: ids, db: destination)
                }
            }
        }
    }
}
