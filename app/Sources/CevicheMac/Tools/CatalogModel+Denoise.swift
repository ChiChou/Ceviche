import AppKit
import CevicheCore

struct DenoiseRequest: Identifiable {
    let id = UUID()
    let asset: CatalogAsset
}

/// Denoise: NAFNet over a whole RAW photo, written as a linear DNG beside it that keeps its EXIF, metadata and edits.
/// One photo at a time, as each needs its own look in the dialog.
extension CatalogModel {
    func canDenoise(_ targets: [CatalogAsset]) -> Bool {
        store != nil && canStartJob && !toolOpen && targets.count == 1 && targets[0].inLibrary && Self.isRAW(targets[0])
    }
    /// Opens the Denoise dialog for the selected photo.
    func requestDenoise(_ targets: [CatalogAsset]) {
        guard canDenoise(targets) else { return }
        denoise = DenoiseRequest(asset: targets[0])
    }

    /// The photo's saved Exposure and white balance, which Denoise develops it at.
    func denoiseDevelopment(_ asset: CatalogAsset) async -> DenoiseDevelopment {
        guard let store, let current = try? await store.asset(asset.id), let saved = try? await store.savedAdjustments(of: current) else { return DenoiseDevelopment() }
        return DenoiseDevelopment(saved)
    }

    /// Denoises the photo as a background job. The DNG goes beside the photo when that folder is on this Mac and
    /// writable, and is imported in place; otherwise it is copied into the catalog's originals.
    func startDenoise(_ photo: CatalogAsset, settings: DenoiseSettings) {
        runSingleCopyJob(
            for: photo,
            outputTitle: L10n.tr("Reducing noise"),
            activityTitle: L10n.tr("Reducing noise for \(photo.filename)"),
            failureTitle: L10n.tr("Couldn’t Reduce Noise"),
            stoppedNotice: L10n.tr("Noise reduction stopped"),
            doneNotice: { L10n.tr("Saved a denoised copy of \($0)") },
            suffix: PhotoDenoiser.suffix,
            fileExtension: { _ in "dng" },
            produce: { source, url, development, progress in
                try PhotoDenoiser.denoise(source, to: url, settings: settings, development: DenoiseDevelopment(development),
                                          progress: progress, cancelled: { Task.isCancelled })
            },
            carryEdits: { photo, development, source, renderer in
                // The white balance is in the DNG's pixels; the other edits carry over, as on iPad (CevicheCore's rule for a copy).
                let carriedDevelopment = try development.map { try PhotoDenoiser.carried($0, source: source) }
                var edit = try await MergeDevelopment.copied(from: photo, saved: carriedDevelopment, source: source, onto: renderer)
                // The noise is gone; the decoder's own noise reduction would only soften detail on top.
                edit.noiseReduction = 0
                if edit.colorNoiseReduction != nil { edit.colorNoiseReduction = 0 }
                return edit
            }
        )
    }
}
