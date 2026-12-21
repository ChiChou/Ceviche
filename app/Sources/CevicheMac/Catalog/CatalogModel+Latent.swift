import Foundation
import CoreGraphics
import CevicheCore

/// Saving tool work as latent images, for the tools that keep no analysis: the package is a manifest, a thumbnail and a preview.
extension CatalogModel {
    /// A reference to `asset`'s original as it is now, for a latent image's sources.
    func latentSource(_ asset: CatalogAsset) async throws -> LatentImage.Source {
        let url = try await resolveOriginal(asset)
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        return try LatentImage.Source(assetID: asset.id, url: url)
    }

    /// Writes `latent` into the latent image `latentAssetID`, which keeps its identity, or files it in the catalog as a
    /// new one named `name`, dated by its newest source. Returns the latent image's asset ID.
    @discardableResult
    func storeLatent(_ latent: LatentImage, pictures: LatentImage.Pictures, name: String, sources: [CatalogAsset], into latentAssetID: String?,
                     store: CatalogStore) async throws -> String {
        guard self.store === store else { throw CancellationError() }
        var latent = latent
        let id: String
        if let latentAssetID {
            let bundle = CatalogImporter.sourceURL(for: try await store.asset(latentAssetID), root: store.root)
            let current = try await Task.detached(priority: .utility) { try LatentImage.load(bundle) }.value
            guard current.type == latent.type else { throw LatentImage.invalid() }
            latent.id = current.id; latent.catalogID = current.catalogID
            let saved = latent
            try await Task.detached(priority: .utility) { try saved.save(to: bundle, pictures: pictures) }.value
            try await store.updateLatent(assetID: latentAssetID, thumbnail: pictures.thumbnail)
            id = latentAssetID
        } else {
            let folder = TemporaryFiles.makeURL(name: "latent-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let bundle = folder.appendingPathComponent("\(name).\(LatentImage.fileExtension)")
            var options = CatalogImporter.ImportOptions(mode: .copy, catalogRoot: store.originalsRoot)
            options.objectCaptureDay = sources.map(\.captureDay).max()
            let saved = latent
            var prepared = try await Task.detached(priority: .utility) { [options] in
                try saved.save(to: bundle, pictures: pictures)
                return try CatalogImporter.prepareLatent(bundle, options: options)
            }.value
            prepared.0.captureTime = sources.compactMap(\.captureTime).max()
            id = try await store.insertCompletedOutput(prepared.0, thumbnail: pictures.thumbnail).id
        }
        if self.store === store { await refresh(); syncSoon() }
        return id
    }

    /// Reopens any latent image in its originating tool once its catalog and all source photos are verified.
    func openLatent(_ asset: CatalogAsset) {
        guard let store, canStartJob, !toolOpen else { return }
        Task {
            do {
                let url = try await resolveOriginal(asset)
                let latent = try LatentImage.load(url)
                // Its display options are optional: options that can't be read fall back to the defaults when the tool opens.
                guard latent.catalogID == store.manifest.id else {
                    self.failure = Failure(L10n.tr("Couldn’t Reopen the Tool"), L10n.tr("The catalog its photos are in is not open.")); return
                }
                var sources: [CatalogAsset] = []
                for source in latent.sources {
                    guard let found = try? await store.asset(source.assetID), found.trashedAt == nil, !found.isLatent else {
                        self.failure = Failure(L10n.tr("Couldn’t Reopen the Tool"), L10n.tr("The source photo “\(source.filename)” is no longer in the library. It reopens only with all of its source photos."))
                        return
                    }
                    sources.append(found)
                }
                guard self.store === store else { return }
                switch latent.type {
                case LatentImage.creativeFilters:
                    filters = FiltersRequest(assets: sources, latent: .init(assetID: asset.id, stack: try latent.filterStack()))
                case LatentImage.focusStack:
                    focusStack = FocusStackRequest(assets: sources, latent: (asset.id, try latent.focusStackSettings()))
                case LatentImage.panorama:
                    panoramaMerge = PanoramaMergeRequest(assets: sources, latent: (asset.id, try latent.panoramaSettings(), latent.sources))
                case LatentImage.negative:
                    negative = NegativeRequest(assets: sources, latent: (asset.id, try latent.negativeSettings(), latent.sources))
                case LatentImage.timelapse:
                    timelapse = TimelapseRequest(assets: sources, latent: (asset.id, try latent.timelapseSettings()))
                default:
                    guard let tool = NightSkyTool(rawValue: latent.type) else { return }
                    nightSky = NightSkyRequest(tool: tool, assets: sources, latentURL: url, latentAssetID: asset.id)
                }
            } catch { self.failure = Failure(L10n.tr("Couldn’t Reopen the Tool"), error) }
        }
    }
}

/// Whether a tool's outputs also keep its work as a latent image: each tool remembers its own, off until ticked. A
/// window opened from a latent image always keeps it up to date.
enum LatentPreference {
    static func key(_ type: String) -> String { "keepLatent.\(type)" }
    static func keeps(_ type: String, _ defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: key(type)) }
}

/// Serializes latent-image saves for a tool model: creates a new latent image on output when the tool's preference is
/// on, updates an existing one whenever state changes, and chains saves so closing right after output updates the
/// newly created asset rather than racing with it.
@MainActor
final class LatentSaver<State: Equatable> {
    let type: String
    private(set) var assetID: String?
    private var saved: State?
    private var pending: Task<Void, Never>?
    private var generation = 0

    init(type: String, assetID: String? = nil, saved: State? = nil) {
        self.type = type
        self.assetID = assetID
        self.saved = saved
    }

    func save(catalog: CatalogModel, output: Bool, state: State, picture: CGImage,
              sources: [CatalogAsset], name: String,
              make: @escaping (String, [LatentImage.Source]) throws -> LatentImage) {
        guard (output && LatentPreference.keeps(type) || assetID != nil), state != saved, let store = catalog.store else { return }
        saved = state
        generation &+= 1
        let gen = generation
        let previous = pending
        pending = Task {
            await previous?.value
            defer { if self.generation == gen { self.pending = nil } }
            do {
                var references: [LatentImage.Source] = []
                for asset in sources { references.append(try await catalog.latentSource(asset)) }
                let latent = try make(store.manifest.id, references)
                let pictures = try LatentImage.pictures(picture)
                self.assetID = try await catalog.storeLatent(latent, pictures: pictures, name: name,
                                                             sources: sources, into: self.assetID, store: store)
            } catch is CancellationError {
            } catch {
                self.saved = nil
                catalog.failure = Failure(L10n.tr("Couldn’t Keep It Editable"), error)
            }
        }
    }
}
