import AppKit
import CevicheCore

struct WideAngleRequest: Identifiable {
    let id = UUID()
    let asset: CatalogAsset
}

/// Wide-Angle Faces: people at the sides of a wide-angle group shot made their true shape again, written beside the
/// photo with its EXIF, metadata and edits: a RAW as a linear DNG, a HEIC or JPEG in its own format, gain map included.
/// One photo at a time, as each needs its own people and lens checked in the dialog.
extension CatalogModel {
    func canCorrectWideAngle(_ targets: [CatalogAsset]) -> Bool {
        store != nil && canStartJob && !toolOpen && targets.count == 1 && targets[0].inLibrary && !targets[0].isLatent
    }
    /// Opens the Wide-Angle Faces dialog for the selected photo. A photo it can't correct yet, without a focal length
    /// or shot with a long lens, is shown there with why, and a focal length typed there makes it correctable.
    func requestWideAngle(_ targets: [CatalogAsset]) {
        guard canCorrectWideAngle(targets) else { return }
        wideAngle = WideAngleRequest(asset: targets[0])
    }

    /// Corrects the photo as a background job. `people` are the dialog's people, nil to find them anew; `focal` is a
    /// focal length typed there. The copy goes beside the photo when that folder is on this Mac and writable, and is
    /// imported in place; otherwise it is copied into the catalog's originals.
    func startWideAngle(_ photo: CatalogAsset, settings: WideAngleSettings, people: [WideAnglePerson]?, focal: Double?) {
        runSingleCopyJob(
            for: photo,
            outputTitle: L10n.tr("Correcting faces"),
            activityTitle: L10n.tr("Correcting faces in \(photo.filename)"),
            failureTitle: L10n.tr("Couldn’t Correct Faces"),
            stoppedNotice: L10n.tr("Face correction stopped"),
            doneNotice: { L10n.tr("Saved a corrected copy of \($0)") },
            suffix: WideAngleFaces.suffix,
            fileExtension: { WideAngleFaces.outputExtension(for: $0, format: settings.format) },
            produce: { source, url, development, progress in
                try WideAngleFaces.correct(source, to: url, settings: settings, people: people, focalLength: focal,
                                           retouch: development?.retouch ?? [], progress: progress, cancelled: { Task.isCancelled })
            },
            carryEdits: { photo, development, source, renderer in
                // Edits placed on the picture (masks, crops) stay behind: the people moved under them. Its retouching is burnt in.
                // CevicheCore's rule for a copy, shared with iPad.
                try await MergeDevelopment.copied(from: photo, saved: development, source: source, onto: renderer)
            }
        )
    }
}
