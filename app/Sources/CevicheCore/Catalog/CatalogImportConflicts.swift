import Foundation
import GRDB

public enum CatalogDuplicateChoice: Sendable { case keep, replace }

public struct CatalogImportPlan: Sendable {
    public struct Conflict: Sendable {
        public let id: String
        public let filename: String
        public let current: String
        let destinationID: String
        let renderKey: String
        let updatedAt: Date
        let origin: String
        let sourceKey: String
        let sourceUpdatedAt: Date
    }

    let reader: DatabaseQueue
    let root: URL
    let originals: URL
    let storage: ResourceStorage
    let destination: URL
    let ids: [String]
    public let conflicts: [Conflict]

    /// Never open the incoming catalog's preview store for writing. A stale thumbnail could hide
    /// the very edit being compared, so render the saved development when its key doesn't match.
    public func preview(for conflict: Conflict, incoming: Bool, store: CatalogStore) async throws -> Data {
        let id = incoming ? conflict.id : conflict.destinationID
        let database: any DatabaseReader = incoming ? reader : store.database
        let folder = incoming ? root : store.root
        let asset = try await database.read { db in
            guard let asset = try CatalogAsset.fetchOne(db, key: id),
                  asset.renderKey == (incoming ? conflict.sourceKey : conflict.renderKey) else {
                throw EditorError.invalidDocument(L10n.tr("Photo changed during import."))
            }
            return asset
        }
        if asset.thumbnailKey != nil, asset.thumbnailRenderKey == asset.renderKey {
            var config = Configuration()
            config.readonly = true
            let path = folder.appendingPathComponent(PreviewStore.filename).path
            if let cache = try? DatabaseQueue(path: path, configuration: config),
               let data = try? await cache.read({ db in
                   try Data.fetchOne(db, sql: "SELECT data FROM preview WHERE assetID = ? AND tier = 0", arguments: [id])
               }) { return data }
        }
        try Task.checkCancellation()
        let url = try Self.original(asset, root: folder, originals: incoming ? originals : store.originalsRoot)
        let grant = url.startAccessingSecurityScopedResource()
        defer { if grant { url.stopAccessingSecurityScopedResource() } }
        if asset.isLatent { return try Data(contentsOf: url.appendingPathComponent("thumbnail.jpg")) }
        let adjustments = try await database.read { db in
            try CatalogStore.development(id, db).adjustmentsData.map {
                try CatalogStore.decodeDevelopment($0, db, resources: incoming ? storage : store.resources)
            }
        }
        try Task.checkCancellation()
        let (renderer, defaults) = try RawRenderer.open(url, hdr: asset.hdr)
        try Task.checkCancellation()
        return try await renderer.thumbnail(adjustments ?? defaults)
    }

    static func original(_ asset: CatalogAsset, root: URL, originals: URL) throws -> URL {
        guard case .catalog(let relative) = asset.locator else { return CatalogImporter.sourceURL(for: asset, root: root) }
        let parts = relative.split(separator: "/")
        guard parts.first == "Originals", parts.count > 1, !parts.contains(".."), !parts.contains(".") else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let shared = originals.appendingPathComponent(relative)
        return FileManager.default.fileExists(atPath: shared.path) ? shared : root.appendingPathComponent(relative)
    }
}

extension CatalogStore {
    /// Index only identity columns. A catalog-relative path alone never identifies the same photo across catalogs.
    private struct DuplicateIndex {
        var ids = Set<String>()
        var references: [String: String] = [:]
        var candidates: [String: [(id: String, size: Int64?, time: String?)]] = [:]

        init(_ db: Database) throws {
            let rows = try Row.fetchCursor(db, sql: """
                SELECT id, origin, filename, fileSize, captureTime FROM asset
                WHERE trashedAt IS NULL AND archivedAt IS NULL ORDER BY importedAt, id
                """)
            while let row = try rows.next() {
                try Task.checkCancellation()
                let id: String = row["id"], origin: String = row["origin"], filename: String = row["filename"]
                ids.insert(id)
                if !origin.hasPrefix("catalog:") { references[origin] = id }
                candidates[filename.lowercased(), default: []].append((id, row["fileSize"], row["captureTime"]))
            }
        }
    }

    func conflicts(reader: DatabaseQueue, root: URL, originals: URL) throws -> ([String], [CatalogImportPlan.Conflict]) {
        let known = try database.readSync { try DuplicateIndex($0) }
        return try reader.read { db in
            var ids: [String] = [], conflicts: [CatalogImportPlan.Conflict] = []
            let rows = try Row.fetchCursor(db, sql: """
                SELECT id, origin, filename, fileSize, captureTime FROM asset
                WHERE trashedAt IS NULL AND archivedAt IS NULL ORDER BY importedAt, id
                """)
            while let row = try rows.next() {
                try Task.checkCancellation()
                let id: String = row["id"], origin: String = row["origin"], filename: String = row["filename"]
                ids.append(id)
                let exact = known.ids.contains(id) ? id : known.references[origin]
                let size: Int64? = row["fileSize"], time: String? = row["captureTime"]
                let possible = known.candidates[filename.lowercased()]?.filter {
                    (size != nil && $0.size == size) || (time != nil && $0.time == time)
                } ?? []
                guard exact != nil || !possible.isEmpty, let source = try CatalogAsset.fetchOne(db, key: id) else { continue }
                var match = try exact.map { try asset($0) }
                if match == nil, !source.isLatent {
                    let file = try CatalogImportPlan.original(source, root: root, originals: originals)
                    let access = file.startAccessingSecurityScopedResource()
                    defer { if access { file.stopAccessingSecurityScopedResource() } }
                    for item in possible {
                        try Task.checkCancellation()
                        let candidate = try asset(item.id)
                        guard !candidate.isLatent else { continue }
                        let other = CatalogImporter.sourceURL(for: candidate, root: self.root)
                        let grant = other.startAccessingSecurityScopedResource()
                        defer { if grant { other.stopAccessingSecurityScopedResource() } }
                        if (try? CatalogImporter.sameContents(file, other)) == true { match = candidate; break }
                    }
                }
                guard let match else { continue }
                conflicts.append(.init(id: id, filename: source.filename, current: match.filename,
                                   destinationID: match.id, renderKey: match.renderKey, updatedAt: match.updatedAt,
                                       origin: source.origin, sourceKey: source.renderKey, sourceUpdatedAt: source.updatedAt))
            }
            return (ids, conflicts)
        }
    }

    /// Keep the destination file and identity. The old development remains recoverable through History.
    func replaceDuplicate(_ conflict: CatalogImportPlan.Conflict,
                          incoming: CatalogAsset, source: Database, storage: ResourceStorage) throws -> CatalogAsset {
        try database.writeSync { db in
            guard var current = try CatalogAsset.fetchOne(db, key: conflict.destinationID), current.inLibrary,
                  current.renderKey == conflict.renderKey, current.updatedAt == conflict.updatedAt else {
                throw EditorError.invalidDocument(L10n.tr("Photo changed during import."))
            }
            let incomingDevelopment = try Self.development(incoming.id, source)
            var development = try Self.development(current.id, db)
            func transfer(_ data: Data) throws -> Data {
                let value = try Self.decodeDevelopment(data, source, resources: storage)
                return try Self.encodeDevelopment(value, db, assetID: current.id, resources: resources)
            }
            let result = try incomingDevelopment.adjustmentsData.map(transfer)
            current.metadata = incoming.metadata
            current.placeCountry = incoming.placeCountry
            current.placeRegion = incoming.placeRegion
            current.placeCity = incoming.placeCity
            current.placeSource = incoming.placeSource
            current.xmpWarnings = incoming.xmpWarnings
            development.xmpData = incomingDevelopment.xmpData
            try revision(current.id, kind: .metadata, summary: L10n.tr("Imported metadata"),
                         payload: JSONEncoder().encode(current.metadata)).insert(db)
            if development.adjustmentsData == nil {
                let original = try Self.encodeDevelopment(current.info.defaults, db, assetID: current.id, resources: resources)
                try revision(current.id, kind: .edit, summary: Self.originalSummary, payload: original).insert(db)
            }
            let payload = try result ?? Self.encodeDevelopment(current.info.defaults, db, assetID: current.id, resources: resources)
            var step = revision(current.id, kind: .edit, summary: L10n.tr("Imported development"), payload: payload)
            step.milestone = true
            try step.insert(db)
            development.adjustmentsData = result
            try development.update(db)
            current.renderKey = UUID().uuidString
            current.thumbnailRenderKey = nil
            current.updatedAt = Date()
            current.developmentUpdatedAt = current.updatedAt
            current.lastEditedAt = result == nil ? nil : current.updatedAt
            try current.update(db)
            try Self.removeStaleBlobs(of: current.id, db)
            return current
        }
    }
}
