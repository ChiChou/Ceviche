import AppKit
import IOKit.graphics
import CevicheCore

@MainActor
enum DesktopPicture {
    /// A scaled Retina desktop's backing buffer can be larger or smaller than the panel.
    private static func target(_ screen: NSScreen) -> CGSize {
        let frame = screen.frame.size
        var edge = max(frame.width, frame.height) * screen.backingScaleFactor
        if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
           let modes = CGDisplayCopyAllDisplayModes(number.uint32Value, nil) as? [CGDisplayMode],
           let native = modes.filter({ $0.ioFlags & UInt32(kDisplayModeNativeFlag) != 0 })
                .map({ max($0.pixelWidth, $0.pixelHeight) }).max() {
            edge = CGFloat(native)
        }
        let scale = max(3840, edge) / max(frame.width, frame.height)
        return CGSize(width: frame.width * scale, height: frame.height * scale)
    }

    /// Keep the entire developed photo. The limiting dimension for Fill can be its short edge.
    static func settings(source: CGSize, target: CGSize) -> ExportSettings {
        var settings = ExportSettings()
        settings.select(.jpeg)
        settings.depth = 8
        settings.quality = 0.95
        settings.profile.preset = .displayP3
        settings.includeMetadata = false
        settings.includeLocation = false
        settings.preserveAlpha = false
        let scale = min(1, max(target.width / source.width, target.height / source.height))
        settings.sizing.longEdge = Int(ceil(max(source.width, source.height) * scale))
        return settings
    }

    static func set(report: @escaping (String) -> Void,
                    render: @escaping @MainActor (URL, CGSize) async throws -> URL) {
        guard let screen = NSApp.keyWindow?.screen ?? NSScreen.main else { NSSound.beep(); return }
        let pixels = target(screen)
        let folder = FileAccess.home.appendingPathComponent("Pictures", isDirectory: true)
        guard FileAccess.shared.authorizeFolder(folder) else { return }
        Task {
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let url = try await render(folder, pixels)
                try NSWorkspace.shared.setDesktopImageURL(url, for: screen, options: [
                    .imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue, .allowClipping: true
                ])
            } catch { report(error.localizedDescription) }
        }
    }

    static var suffix: String { " - Ceviche \(UUID().uuidString.prefix(8))" }
}

extension EditorModel {
    func setDesktopPicture() {
        guard !busy, let renderer, let info, let size = outputSize else { return }
        let edits = adjustments
        let base = ((info.filename as NSString).lastPathComponent as NSString).deletingPathExtension
        DesktopPicture.set(report: { [weak self] in self?.error = $0 }) { folder, target in
            let url = folder.appendingPathComponent(base + DesktopPicture.suffix + ".jpg")
            try await renderer.export(to: url, adjustments: edits, settings: DesktopPicture.settings(source: size, target: target),
                                      overwriteExisting: false)
            return url
        }
    }
}

extension CatalogModel {
    func setDesktopPicture(_ asset: CatalogAsset) {
        guard let store, canStartJob, asset.inLibrary, !asset.isLatent else { return }
        DesktopPicture.set(report: { [weak self] in self?.error = $0 }) { folder, target in
            guard let url = try await Self.exportFile(asset, store: store, settings: ExportSettings(), profile: .displayP3,
                                                      to: folder, suffix: DesktopPicture.suffix, desktop: target) else { throw EditorError.render }
            return url
        }
    }
}
