import Foundation
import GRDB

/// Name, size and capture time: enough to recognize a photo already in the catalog without hashing it.
public struct ImportFingerprint: Hashable, Sendable {
    public let name: String
    public let size: Int64?
    public let captureTime: String?
    public init(name: String, size: Int64?, captureTime: String?) {
        self.name = name.lowercased(); self.size = size; self.captureTime = captureTime
    }
    public var captureDay: String { captureTime.map { String($0.prefix(10)) } ?? "" }
}

/// What the catalog already holds, and what recently left it, in forms a scan can match quickly.
public struct CatalogPresence: Sendable {
    struct Keys: Sendable {
        var importPaths: Set<String> = []
        var nameAndTime: Set<String> = []
        var nameAndSize: Set<String> = []
        mutating func insert(_ row: Row) {
            importPaths.insert(row["importPath"])
            importPaths.insert(row["origin"])
            let name = (row["filename"] as String).lowercased()
            if let time: String = row["captureTime"] { nameAndTime.insert(name + "|" + time) }
            if let size: Int64 = row["fileSize"] { nameAndSize.insert(name + "|" + String(size)) }
        }
        func contains(_ fingerprint: ImportFingerprint, locator: AssetLocator?, path: String?) -> Bool {
            if let locator, importPaths.contains(locator.string) { return true }
            if let path, importPaths.contains(path) { return true }
            if let time = fingerprint.captureTime, nameAndTime.contains(fingerprint.name + "|" + time) { return true }
            if let size = fingerprint.size, nameAndSize.contains(fingerprint.name + "|" + String(size)) { return true }
            return false
        }
    }
    var current = Keys()
    var deleted = Keys()
    public init() {}
    public func contains(_ fingerprint: ImportFingerprint, locator: AssetLocator? = nil, path: String? = nil) -> Bool {
        current.contains(fingerprint, locator: locator, path: path)
    }
    /// Imported once and removed from the catalog within `CatalogStore.deletedImportRetention`.
    public func wasDeleted(_ fingerprint: ImportFingerprint, locator: AssetLocator? = nil, path: String? = nil) -> Bool {
        deleted.contains(fingerprint, locator: locator, path: path)
    }
}

extension CatalogStore {
    /// How long a photo removed from the catalog is still recognized by imports, so it is not offered again.
    public static let deletedImportRetention: TimeInterval = 30 * 24 * 60 * 60
    public func presence(now: Date = Date()) throws -> CatalogPresence {
        try database.read { db in
            var presence = CatalogPresence()
            let columns = CatalogAsset.Columns.self
            for row in try Row.fetchAll(db, CatalogAsset.select(columns.importPath, columns.origin, columns.filename, columns.fileSize, columns.captureTime)) {
                presence.current.insert(row)
            }
            for row in try Row.fetchAll(db, sql: "SELECT importPath, origin, filename, fileSize, captureTime FROM deletedImport WHERE deletedAt >= ?",
                                        arguments: [now.addingTimeInterval(-Self.deletedImportRetention)]) {
                presence.deleted.insert(row)
            }
            return presence
        }
    }
    /// Notes photos about to leave the catalog for good, and forgets ones that left longer ago than the retention.
    static func rememberDeletedImports(_ assetIDs: [String], _ db: Database, now: Date = Date()) throws {
        try db.execute(sql: "DELETE FROM deletedImport WHERE deletedAt < ?", arguments: [now.addingTimeInterval(-deletedImportRetention)])
        for id in assetIDs {
            try db.execute(sql: """
                INSERT INTO deletedImport(importPath, origin, filename, fileSize, captureTime, deletedAt)
                SELECT importPath, origin, filename, fileSize, captureTime, ? FROM asset WHERE id = ?
                """, arguments: [now, id])
        }
    }
}

/// A photo found by scanning a card, folder or remote storage.
public struct ImportCandidate: Identifiable, Hashable, Sendable {
    public var id: String { locator.string }
    public let locator: AssetLocator
    /// Readable now (mounted storage); nil for files that must be downloaded first.
    public let url: URL?
    public let filename: String
    /// The folder inside the scanned root, for album-style grouping.
    public let folder: String
    public let fingerprint: ImportFingerprint
    public let modified: Date?
    /// Already in the catalog by locator, or by name with capture time or size.
    public var present: Bool
    /// Not in the catalog, but imported and then removed from it recently; offered without being preselected.
    public var recentlyDeleted = false
    /// The capture day from EXIF when the scan read it, else the file's modification day: a quick scan
    /// groups by the latter, which on a camera card is the same day.
    public var captureDay: String {
        if !fingerprint.captureDay.isEmpty { return fingerprint.captureDay }
        return modified.map { Self.dayFormatter.string(from: $0) } ?? ""
    }
    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.calendar = Calendar(identifier: .gregorian); f.dateFormat = "yyyy-MM-dd"; return f
    }()
    public init(locator: AssetLocator, url: URL?, filename: String, folder: String, fingerprint: ImportFingerprint, modified: Date?, present: Bool, recentlyDeleted: Bool = false) {
        self.locator = locator; self.url = url; self.filename = filename; self.folder = folder; self.fingerprint = fingerprint; self.modified = modified
        self.present = present; self.recentlyDeleted = !present && recentlyDeleted
    }
}

public enum ImportScanner {
    /// Recursively lists supported photos under `roots`, newest folders first, marking ones the catalog has.
    /// Hidden folders and packages are skipped; XMP sidecars travel with their photo at import. A quick scan
    /// reads only the file's size and date, not its EXIF, so a whole card is listed in a moment; capture
    /// times are then read when a photo comes into view.
    public static func scan(_ roots: [URL], presence: CatalogPresence, quick: Bool = false) -> AsyncThrowingStream<ImportCandidate, Error> {
        AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                do {
                    for root in roots {
                        try Task.checkCancellation()
                        let isDirectory = (try? root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                        if !isDirectory {
                            if CatalogImporter.supported(root) { continuation.yield(try candidate(root, folder: "", presence: presence, quick: quick)) }
                            continue
                        }
                        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
                        while let next = enumerator.nextObject() {
                            try Task.checkCancellation()
                            guard let file = next as? URL else { continue }
                            if LatentImage.isBundle(file) { enumerator.skipDescendants(); continue }
                            guard CatalogImporter.supported(file),
                                  (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                            let folder = AssetLocator.relativePath(of: file.deletingLastPathComponent(), in: root) ?? ""
                            if let item = try? candidate(file, folder: folder, presence: presence, quick: quick) { continuation.yield(item) }
                        }
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    static func candidate(_ url: URL, folder: String, presence: CatalogPresence, quick: Bool = false) throws -> ImportCandidate {
        let fingerprint: ImportFingerprint
        if quick { let stamp = try CatalogImporter.fileStamp(url); fingerprint = ImportFingerprint(name: url.lastPathComponent, size: stamp.fileSize.map { Int64($0) }, captureTime: nil) }
        else { fingerprint = try CatalogImporter.fingerprint(url) }
        let locator = AssetLocator.describing(url)
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        let path = url.resolvingSymlinksInPath().path
        return ImportCandidate(locator: locator, url: url, filename: url.lastPathComponent, folder: folder, fingerprint: fingerprint, modified: modified,
                               present: presence.contains(fingerprint, locator: locator, path: path),
                               recentlyDeleted: presence.wasDeleted(fingerprint, locator: locator, path: path))
    }
    /// Groups for an album-style view: by folder when a card has several, otherwise by capture day.
    public static func groups(_ candidates: [ImportCandidate]) -> [(title: String, items: [ImportCandidate])] {
        let folders = Set(candidates.map(\.folder))
        let keyed: [String: [ImportCandidate]]
        if folders.count > 1 { keyed = Dictionary(grouping: candidates) { $0.folder.isEmpty ? L10n.tr("Top level") : $0.folder } }
        else { keyed = Dictionary(grouping: candidates) { $0.captureDay.isEmpty ? L10n.tr("Unknown Date") : $0.captureDay } }
        return keyed.keys.sorted(by: >).map { (title: $0, items: keyed[$0]!.sorted { ($0.fingerprint.captureTime ?? "", $0.filename) < ($1.fingerprint.captureTime ?? "", $1.filename) }) }
    }
}

/// What a move does with an original the fingerprint check took for one the catalog has. Name with size or
/// capture time only suggests a match: two cameras, or a reformatted card, can repeat both.
public enum MoveCheck: Equatable, Sendable {
    /// The catalog's own copy holds the same bytes: already imported. The move keeps the original and counts it as failed.
    case inCatalog
    /// Not the same photo after all: import it.
    case different
    /// Not proven either way: the original stays, and the move counts it as failed.
    case unverified(String)
}

extension CatalogStore {
    /// Photos outside the Trash that the fingerprint check takes `url`'s photo for.
    public func importMatches(_ url: URL, fingerprint: ImportFingerprint) throws -> [CatalogAsset] {
        try database.read { db in
            try CatalogAsset.filter(sql: "filename = ? COLLATE NOCASE AND trashedAt IS NULL", arguments: [url.lastPathComponent]).fetchAll(db)
        }.filter { asset in
            guard ImportFingerprint(name: asset.filename, size: nil, captureTime: nil).name == fingerprint.name else { return false }
            if let time = fingerprint.captureTime, asset.captureTime == time { return true }
            if let size = fingerprint.size, asset.fileSize == size { return true }
            return false
        }
    }
}

extension CatalogImporter {
    /// Whether two files hold the same bytes: sizes first, then both read at once in large chunks, stopping at the first
    /// difference. A read that fails, such as a card pulled out mid-compare, throws: nothing is proven.
    public static func sameContents(_ a: URL, _ b: URL, chunk: Int = 4 << 20) throws -> Bool {
        guard try fileStamp(a).fileSize == fileStamp(b).fileSize else { return false }
        let left = try ChunkReader(a, chunk: chunk), right = try ChunkReader(b, chunk: chunk)
        while true {
            try Task.checkCancellation()
            // The card and the catalog are usually different drives: each is read while the other is.
            DispatchQueue.concurrentPerform(iterations: 2) { ($0 == 0 ? left : right).fill() }
            if let error = left.error ?? right.error { throw error }
            guard left.count == right.count else { return false }
            if left.count == 0 { return true }
            guard memcmp(left.buffer.baseAddress!, right.buffer.baseAddress!, left.count) == 0 else { return false }
        }
    }
    /// Before a move deletes `original`: only a copy the catalog keeps itself, read back byte for byte, proves the photo
    /// is safe. A photo referenced where it is, a copy not downloaded or unreadable, or the very same file prove nothing.
    public static func moveCheck(_ original: URL, matches: [CatalogAsset], root: URL) -> MoveCheck {
        var reason: String?
        for asset in matches {
            let url = sourceURL(for: asset, root: root)
            if sameFile(original, url) { reason = L10n.tr("Not deleted: the catalog uses this file"); continue }
            guard FileManager.default.fileExists(atPath: url.path), isDownloaded(url) else { reason = reason ?? L10n.tr("Not deleted: the catalog’s copy isn’t on this Mac"); continue }
            let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
            do {
                guard try sameContents(original, url) else { continue }
                if case .catalog = asset.locator { return .inCatalog }
                reason = L10n.tr("Not deleted: in the catalog only by reference")
            } catch { reason = reason ?? L10n.tr("Not deleted: couldn’t compare with the catalog’s copy") }
        }
        return reason.map(MoveCheck.unverified) ?? .different
    }
    /// The same file on disk, by volume and file identity, whatever path reaches it.
    static func sameFile(_ a: URL, _ b: URL) -> Bool {
        let keys: Set<URLResourceKey> = [.volumeIdentifierKey, .fileResourceIdentifierKey]
        var a = a, b = b; a.removeAllCachedResourceValues(); b.removeAllCachedResourceValues()
        guard let left = try? a.resourceValues(forKeys: keys), let right = try? b.resourceValues(forKeys: keys),
              let leftVolume = left.volumeIdentifier as? NSObject, let rightVolume = right.volumeIdentifier as? NSObject,
              let leftFile = left.fileResourceIdentifier as? NSObject, let rightFile = right.fileResourceIdentifier as? NSObject
        else { return a.resolvingSymlinksInPath().standardizedFileURL.path == b.resolvingSymlinksInPath().standardizedFileURL.path }
        return leftVolume.isEqual(rightVolume) && leftFile.isEqual(rightFile)
    }
}

/// One file read in fixed chunks into a buffer made once, past the page cache: a card read through once would only
/// push out what other apps keep there.
private final class ChunkReader: @unchecked Sendable {
    let descriptor: Int32
    let buffer: UnsafeMutableRawBufferPointer
    private(set) var count = 0
    private(set) var error: Error?
    init(_ url: URL, chunk: Int) throws {
        descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        _ = fcntl(descriptor, F_NOCACHE, 1)
        buffer = .allocate(byteCount: chunk, alignment: Int(getpagesize()))
    }
    deinit { close(descriptor); buffer.deallocate() }
    /// Fills the buffer, or up to the end of the file. A failed read is kept, not retried.
    func fill() {
        count = 0; error = nil
        while count < buffer.count {
            let read = Darwin.read(descriptor, buffer.baseAddress! + count, buffer.count - count)
            if read > 0 { count += read; continue }
            if read == 0 { return }
            if errno == EINTR { continue }
            error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO); return
        }
    }
}
