import AppKit
import CevicheCore

/// Shared eligibility, capture-order sorting, output placement, and generated-output import helpers for background
/// tool jobs (Denoise, Wide-Angle Faces, Convert Negative, and merges).
extension CatalogModel {
    /// Sorts assets in capture order, breaking ties by filename.
    static func orderedByCapture(_ targets: [CatalogAsset]) -> [CatalogAsset] {
        targets.sorted { ($0.captureTime ?? "", $0.filename) < ($1.captureTime ?? "", $1.filename) }
    }

    /// True when every target is an active non-latent library photo and all targets share one kind (all RAW or all
    /// processed), with count inside `count`.
    func canMergeHomogeneous(_ targets: [CatalogAsset], count: ClosedRange<Int> = 2...Int.max) -> Bool {
        guard store != nil, canStartJob, !toolOpen, count.contains(targets.count) else { return false }
        guard targets.allSatisfy({ $0.inLibrary && !$0.isLatent }) else { return false }
        return targets.allSatisfy(Self.isRAW) || !targets.contains(where: Self.isRAW)
    }

    /// The photo's saved Exposure adjustment (0 when none is saved).
    func savedExposure(_ asset: CatalogAsset) async -> Double {
        guard let store, let current = try? await store.asset(asset.id), let saved = try? await store.savedAdjustments(of: current) else { return 0 }
        return saved.exposure
    }

    /// Whether a generated output for `source` can be placed beside it on a local writable volume (outside the catalog's
    /// managed originals), or should be copied into the catalog's originals folder instead.
    static func outputPlacement(for source: URL, in store: CatalogStore) -> (folder: URL, beside: Bool) {
        let folder = source.deletingLastPathComponent()
        let insideCatalog = source.standardizedFileURL.path.hasPrefix(store.originalsRoot.standardizedFileURL.path + "/")
        let beside = !insideCatalog
            && AssetLocator.describing(source).scheme == .file
            && (try? folder.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
            && FileManager.default.isWritableFile(atPath: folder.path)
        return (folder, beside)
    }

    /// Picks a non-colliding `stem-suffix.ext` (or `-2`, `-3`, …) filename inside `directory`.
    static func uniqueOutputURL(stem: String, suffix: String, extension ext: String, in directory: URL) -> URL {
        var destination = directory.appendingPathComponent("\(stem)-\(suffix).\(ext)")
        var number = 2
        while FileManager.default.fileExists(atPath: destination.path) {
            destination = directory.appendingPathComponent("\(stem)-\(suffix)-\(number).\(ext)")
            number += 1
        }
        return destination
    }

    /// Imports a generated file at `url` into `store`, linking it to `output` (recording its generated copy, optionally
    /// copying catalog metadata and carrying edits over, committing atomically, and adding to `output.albumID`).
    /// Removes the copied file on any failure prior to commit.
    func importGeneratedOutput(at url: URL, beside: Bool, folder: URL, output: PendingOutput, store: CatalogStore,
                               metadata: CatalogMetadata? = nil,
                               progress: @escaping @Sendable (Double, String) -> Void = { _, _ in },
                               prepareEdits: ((URL) async throws -> (Adjustments, Data)?)? = nil) async throws -> CatalogAsset {
        progress(0.92, L10n.tr("Adding to the catalog"))
        var options = CatalogImporter.ImportOptions(mode: .copy, catalogRoot: store.originalsRoot)
        if beside { options.copyFolder = folder }
        let prepared = try await Task.detached(priority: .utility) { try CatalogImporter.prepare(url, options: options) }.value
        var asset = prepared.0
        asset.importBatchID = UUID().uuidString
        asset.id = output.id
        var thumbnail = prepared.1
        if let metadata { asset.metadata = metadata }

        let imported = CatalogImporter.sourceURL(for: asset.asset, root: store.root)
        var installed = false
        defer { if !installed { try? FileManager.default.removeItem(at: imported) } }
        try output.recordGenerated(imported)
        if let prepareEdits, let (edit, renderedThumbnail) = try await prepareEdits(imported) {
            asset.adjustmentsData = try JSONEncoder().encode(edit)
            thumbnail = renderedThumbnail
        }
        try output.beginCommit()
        let inserted = try await store.insertCompletedOutput(asset, thumbnail: thumbnail)
        installed = true
        if let album = output.albumID { try? await store.addToAlbum(album, assetIDs: [inserted.id]) }
        return inserted
    }

    /// Shared background runner for single-photo derived-copy tools (AI Noise Reduction, Wide-Angle Faces): reserves a
    /// pending output, runs `produce` into a scratch destination, imports the generated file with carried metadata and
    /// edits, refreshes the catalog once, selects the new photo, and reports completion/cancellation/failure.
    func runSingleCopyJob(for photo: CatalogAsset,
                          outputTitle: String,
                          activityTitle: String,
                          failureTitle: String,
                          stoppedNotice: String,
                          doneNotice: @escaping (String) -> String,
                          suffix: String,
                          fileExtension: @escaping (URL) -> String,
                          produce: @escaping @Sendable (URL, URL, Adjustments?, @escaping @Sendable (Double, String) -> Void) throws -> Void,
                          carryEdits: @escaping (CatalogAsset, Adjustments?, URL, RawRenderer) async throws -> Adjustments) {
        guard let store else { return }
        let output: PendingOutput
        do { output = try reserveOutput(source: photo, title: outputTitle, store: store) }
        catch { self.failure = Failure(failureTitle, error); return }
        activity.start(.merging, title: activityTitle, detail: photo.filename) { job in
            defer { self.finishOutput(output) }
            do {
                let work = Task { () async throws -> CatalogAsset in
                    let progress: @Sendable (Double, String) -> Void = { fraction, step in
                        Task { @MainActor in
                            output.progress = fraction
                            ActivityCenter.shared.update(job, progress: fraction, detail: step)
                        }
                    }
                    try Task.checkCancellation()
                    guard self.store === store, !output.aborted else { throw CancellationError() }
                    let source = try await self.resolveOriginal(photo)
                    let access = source.startAccessingSecurityScopedResource()
                    defer { if access { source.stopAccessingSecurityScopedResource() } }
                    let current = try await store.asset(photo.id)
                    let development = (try? await store.savedAdjustments(of: current)) ?? nil
                    let (folder, beside) = Self.outputPlacement(for: source, in: store)
                    let directory = output.scratchDirectory
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    let url = Self.uniqueOutputURL(stem: source.deletingPathExtension().lastPathComponent,
                                                   suffix: suffix, extension: fileExtension(source), in: directory)
                    defer { try? FileManager.default.removeItem(at: url) }
                    let detached = Task.detached(priority: .userInitiated) {
                        try autoreleasepool { try produce(source, url, development) { progress(0.9 * $0, $1) } }
                    }
                    _ = try await withTaskCancellationHandler { try await detached.value } onCancel: { detached.cancel() }

                    return try await self.importGeneratedOutput(at: url, beside: beside, folder: folder, output: output, store: store,
                                                                metadata: current.metadata, progress: progress) { imported in
                        let renderer = try await Task.detached { try RawRenderer(sourceURL: imported) }.value
                        progress(0.96, L10n.tr("Applying edits"))
                        let edit = try await carryEdits(photo, development, source, renderer)
                        guard edit != renderer.info.defaults else { return nil }
                        let rendered = try await renderer.preview(edit)
                        return (edit, rendered.thumbnail)
                    }
                }
                output.cancel = { work.cancel() }
                let made = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                self.finishOutput(output)
                if self.store === store {
                    self.indexer.workAvailable()
                    await self.refresh()
                    self.syncSoon()
                    if let shown = self.assets.first(where: { $0.id == made.id }) { self.select(shown) }
                }
                let done = doneNotice(made.filename)
                self.notice = done
                ActivityCenter.shared.finish(job, title: done, outcome: .done(made.filename), result: .photo(made.id))
            } catch is CancellationError {
                ActivityCenter.shared.finish(job, outcome: .stopped)
                self.notice = stoppedNotice
            } catch {
                self.failure = Failure(failureTitle, error)
                ActivityCenter.shared.finish(job, outcome: .failed(error.localizedDescription))
            }
        }
    }
}
