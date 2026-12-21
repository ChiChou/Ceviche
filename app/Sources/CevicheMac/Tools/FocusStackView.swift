import SwiftUI
import AppKit
import CevicheCore

/// What dragging over the preview repairs or paints.
enum FocusStackBrushMode: Hashable { case repair, add, remove }

/// A layer brush's history, a step per stroke or reset; Edit › Undo and Redo use it while Focus Stack or HDR Merge fills
/// the window.
@MainActor
final class BrushHistory<Stroke: Equatable>: ObservableObject {
    @Published private(set) var undoStack: [[Stroke]] = []
    @Published private(set) var redoStack: [[Stroke]] = []
    var current: () -> [Stroke]? = { nil }
    var apply: ([Stroke]) -> Void = { _ in }
    private(set) var applying = false
    func record(_ old: [Stroke]) { undoStack.append(old); redoStack = [] }
    func undo() { step(from: &undoStack, to: &redoStack) }
    func redo() { step(from: &redoStack, to: &undoStack) }
    private func step(from: inout [[Stroke]], to: inout [[Stroke]]) {
        guard let current = current(), let target = from.popLast() else { return }
        to.append(current)
        applying = true; apply(target); applying = false
    }
}

typealias FocusStackHistory = BrushHistory<FocusStackStroke>

/// Undo and Redo in the Edit menu for a layer brush.
struct BrushUndoCommands<Stroke: Equatable>: View {
    @ObservedObject var history: BrushHistory<Stroke>
    var body: some View {
        Button(L10n.tr("Undo"), action: history.undo).keyboardShortcut("z").disabled(history.undoStack.isEmpty)
        Button(L10n.tr("Redo"), action: history.redo).keyboardShortcut("z", modifiers: [.command, .shift]).disabled(history.redoStack.isEmpty)
    }
}

/// Analyzes the bracket once, then redraws the preview from that analysis as the options change.
@MainActor
final class FocusStackModel: ObservableObject {
    enum Stage: Equatable { case preparing(String, Double?), ready, failed(String) }

    let request: FocusStackRequest
    /// The preview and the result take the base photo's edits.
    private lazy var developer = MergePreviewDeveloper(assets: request.assets)
    @Published private(set) var stage = Stage.preparing(L10n.tr("Reading photos…"), nil)
    @Published private(set) var analysis: FocusStackAnalysis?
    @Published private(set) var preview: FocusStackPreview?
    @Published private(set) var rendering = false
    @Published private(set) var inspecting = false
    @Published private(set) var inspectionUnavailable = false
    @Published var inspectionMode = FocusStackInspectionMode.image {
        didSet {
            guard inspectionMode != oldValue, inspectionMode.requiresInspection else { return }
            inspectionUnavailable = false
            refreshInspection()
        }
    }
    @Published private(set) var previewError: String?
    @Published var settings = FocusStackSettings() {
        didSet {
            guard settings != oldValue else { return }
            if settings.strokes != oldValue.strokes, !history.applying { history.record(oldValue.strokes) }
            if let selectedLayer, settings.excluded.contains(selectedLayer) { self.selectedLayer = nil }
            remember(); render()
        }
    }
    let history = FocusStackHistory()
    /// The layer listed on the right that is highlighted over the preview and that the brush paints, by photo index.
    @Published var selectedLayer: Int? {
        didSet {
            guard selectedLayer != oldValue else { return }
            if selectedLayer == nil, brush != .repair { brush = nil }
            if selectedLayer != nil, brush == .repair { brush = nil }
            refreshMask()
        }
    }
    /// The selected layer's share of each preview pixel, white where the result comes from it alone.
    @Published private(set) var layerMask: (photo: Int, image: CGImage)?
    @Published var brush: FocusStackBrushMode? = .repair
    /// With it on, a brush stroke selects the connected area at the depth it touches instead of painting only where it
    /// went.
    @Published var smartSelection: Bool { didSet { preferences.set(smartSelection, forKey: "focusStackSmartSelection") } }
    /// The brush's width on screen in points.
    @Published var brushDiameter: Double { didSet { preferences.set(brushDiameter, forKey: "focusStackBrushDiameter") } }
    @Published var showSources: Bool { didSet { preferences.set(showSources, forKey: "focusStackShowSources") } }
    private(set) var stacker: FocusStacker?
    private weak var catalog: CatalogModel?
    private var access: [URL] = []
    private var task: Task<Void, Never>?
    private var renderTask: Task<Void, Never>?
    private let preferences = UserDefaults.standard

    init(request: FocusStackRequest) {
        self.request = request
        self.latentSaver = LatentSaver(type: LatentImage.focusStack, assetID: request.latent?.assetID, saved: request.latent?.saved)
        smartSelection = UserDefaults.standard.object(forKey: "focusStackSmartSelection") as? Bool ?? true
        let diameter = UserDefaults.standard.double(forKey: "focusStackBrushDiameter")
        brushDiameter = diameter > 0 ? NightSkyBrushSize.clamped(diameter) : 40
        showSources = preferences.bool(forKey: "focusStackShowSources")
        settings.blending = preferences.string(forKey: "focusStackBlending").flatMap(FocusStackBlending.init(rawValue:)) ?? .labels
        settings.correctBreathing = preferences.object(forKey: "focusStackBreathing") as? Bool ?? true
        settings.cropToCoverage = preferences.object(forKey: "focusStackCrop") as? Bool ?? true
        history.current = { [weak self] in self?.settings.strokes }
        history.apply = { [weak self] in self?.settings.strokes = $0 }
        // Set beneath the observer: the strokes it opens with are where Undo starts, not a step of it.
        if let latent = request.latent { _settings = Published(initialValue: latent.saved) }
    }

    /// The latent image this window opened, or the one its merge left.
    private let latentSaver: LatentSaver<FocusStackSettings>
    var latentAssetID: String? { latentSaver.assetID }
    /// Keeps the settings and the brush strokes in the latent image: a new one only for a merge with Keep
    /// Latent Image ticked, which closing updates.
    func keepLatent(catalog: CatalogModel, output: Bool) {
        guard stage == .ready, let image = preview?.image else { return }
        let state = settings
        let sources = request.assets
        let stem = (sources[0].filename as NSString).deletingPathExtension
        latentSaver.save(catalog: catalog, output: output, state: state, picture: image, sources: sources, name: "\(stem)-Focus") {
            try LatentImage(catalogID: $0, sources: $1, focusStack: state, width: image.width, height: image.height)
        }
    }
    var canMerge: Bool {
        stage == .ready && preview != nil && previewError == nil && !rendering && !inspecting
            && (!inspectionMode.requiresInspection || preview?.inspection != nil || inspectionUnavailable)
    }
    var reference: Int? { settings.reference ?? analysis?.suggestedReference }

    func start(catalog: CatalogModel) {
        guard task == nil else { return }
        developer.store = catalog.store
        self.catalog = catalog
        catalog.focusStackHistory = history
        task = Task {
            do {
                var urls: [URL] = []
                for asset in request.assets {
                    let url = try await catalog.resolveOriginal(asset)
                    if url.startAccessingSecurityScopedResource() { access.append(url) }
                    urls.append(url)
                }
                let stacker = try FocusStacker(urls: urls)
                stacker.retouch = await catalog.retouching(of: request.assets, at: urls)
                let progress: @Sendable (Double, String) -> Void = { fraction, message in
                    Task { @MainActor in
                        guard case .preparing = self.stage else { return }
                        self.stage = .preparing(message.isEmpty ? L10n.tr("Measuring sharpness") : message, fraction)
                    }
                }
                let work = Task.detached(priority: .userInitiated) { try autoreleasepool { try stacker.analyze(progress: progress) } }
                let analysis = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                self.stacker = stacker; self.analysis = analysis
                stage = .preparing(L10n.tr("Creating preview…"), nil)
                render(immediately: true)
            } catch is CancellationError {
            } catch { abort(catalog: catalog, error) }
        }
    }

    /// Draws the preview for the current options. Renders run one at a time; a newer request replaces a waiting one.
    func render(immediately: Bool = false) {
        guard stacker != nil else { return }
        inspectionUnavailable = false
        let previous = renderTask
        previous?.cancel()
        let settings = self.settings, layer = selectedLayer
        renderTask = Task { [weak self] in
            await previous?.value
            if !immediately { try? await Task.sleep(for: .milliseconds(25)) }
            guard !Task.isCancelled, let self, let stacker = self.stacker else { return }
            self.rendering = true
            let (result, mask) = await Task.detached(priority: .userInitiated) {
                (Result { try stacker.preview(settings) }, layer.flatMap { photo in (try? stacker.layerMask(settings, photo: photo)).map { (photo, $0) } })
            }.value
            guard !Task.isCancelled else { return }
            var developed: CGImage?
            if case .success(let preview) = result {
                developed = await self.developer.image(preview.source, base: stacker.urls[preview.source.base], size: max(preview.image.width, preview.image.height))
                guard !Task.isCancelled else { return }
            }
            self.rendering = false
            switch result {
            case .success(var preview):
                preview.image = developed ?? preview.image
                self.preview = preview; self.previewError = nil; self.layerMask = mask
                self.refreshInspection()
            case .failure(let error): self.previewError = error.localizedDescription
            }
            if case .preparing = self.stage { self.stage = .ready }
        }
    }

    /// Queue map generation behind image/mask work; switching inspection modes shares the same field.
    /// No photograph fusion is repeated for a view change, and stale work cannot attach to a newer preview.
    private func refreshInspection() {
        guard inspectionMode.requiresInspection, preview != nil, preview?.inspection == nil, !inspectionUnavailable else { return }
        let previous = renderTask, settings = self.settings
        renderTask = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled, let self, let stacker = self.stacker,
                  self.inspectionMode.requiresInspection, self.settings == settings,
                  self.preview?.settings == settings, self.preview?.inspection == nil else { return }
            self.inspecting = true
            defer { self.inspecting = false }
            let work = Task.detached(priority: .userInitiated) { Result { try stacker.inspection(settings) } }
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, self.settings == settings, self.preview?.settings == settings else { return }
            switch result {
            case .success(let field): self.preview?.inspection = field; self.inspectionUnavailable = field == nil
            case .failure: self.inspectionUnavailable = true
            }
        }
    }

    /// Draws the selected layer's mask for the current preview, after any render in progress; the stacker runs one
    /// task at a time.
    private func refreshMask() {
        guard stacker != nil else { return }
        guard let layer = selectedLayer else { layerMask = nil; return }
        let previous = renderTask, settings = self.settings
        renderTask = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled, let self, let stacker = self.stacker else { return }
            let mask = await Task.detached(priority: .userInitiated) { try? stacker.layerMask(settings, photo: layer) }.value
            guard !Task.isCancelled, self.selectedLayer == layer else { return }
            self.layerMask = mask.map { (layer, $0) }
        }
    }

    /// The brush's dabs on the preview, in fractions of its width and height and a radius in fractions of its width,
    /// added to the selected layer.
    func paint(_ dabs: [(x: Double, y: Double, radius: Double)]) {
        guard let preview, let brush, !dabs.isEmpty else { return }
        guard brush == .repair || selectedLayer != nil else { return }
        let selection = (brush == .repair || smartSelection) ? (settings.strokes.compactMap(\.selection).max() ?? 0) + 1 : nil
        settings.strokes += dabs.map { dab in
            let p = CGPoint(x: dab.x, y: dab.y).applying(preview.toBrushSpace)
            return FocusStackStroke(x: p.x, y: p.y, radius: dab.radius * preview.brushScale, photo: brush == .repair ? -1 : selectedLayer!, add: brush != .remove, selection: selection, repair: brush == .repair ? true : nil)
        }
    }
    /// Removes what the brush painted on one layer, or on every layer.
    func resetPainting(_ layer: Int?) {
        settings.strokes.removeAll { layer == nil || $0.photo == layer }
    }

    func toggle(_ index: Int) {
        if settings.excluded.contains(index) { settings.excluded.remove(index) } else { settings.excluded.insert(index) }
    }
    func makeReference(_ index: Int) {
        settings.excluded.remove(index)
        settings.reference = index == analysis?.suggestedReference ? nil : index
    }

    /// Hands the merge to the catalog's background jobs; the originals stay open until it finishes.
    /// Processed photos are kept as `format` asks; RAW photos give a DNG.
    func merge(catalog: CatalogModel, format: ProcessedFormat = .original) {
        guard canMerge, let stacker, let analysis else { return }
        let access = self.access
        self.access = []
        let reference = settings.reference ?? analysis.suggestedReference
        catalog.startFocusStack(stacker, analysis: analysis, settings: settings, editsFrom: developer.asset(for: stacker.urls[reference]), access: access, format: format)
        keepLatent(catalog: catalog, output: true)
        close(catalog: catalog)
    }

    /// Setup failed outright (an original missing, photos the tool can't take): there is nothing to work with, so the
    /// tool closes and says why.
    private func abort(catalog: CatalogModel, _ error: Error) {
        stop(); catalog.focusStack = nil; catalog.focusStackHistory = nil
        catalog.failure = Failure(L10n.tr("Can’t Stack These Photos"), error)
    }
    func close(catalog: CatalogModel) {
        keepLatent(catalog: catalog, output: false)
        stop()
        catalog.focusStack = nil
        catalog.focusStackHistory = nil
    }
    /// Ends the analysis and releases the originals; also when the catalog closes the view from outside.
    func stop() {
        task?.cancel(); renderTask?.cancel()
        access.forEach { $0.stopAccessingSecurityScopedResource() }; access = []
    }

    private func remember() {
        preferences.set(settings.blending.rawValue, forKey: "focusStackBlending")
        preferences.set(settings.correctBreathing, forKey: "focusStackBreathing")
        preferences.set(settings.cropToCoverage, forKey: "focusStackCrop")
    }
}

/// Focus Stack fills the window like the HDR merge: the preview in the middle, the layers on the right, the bracket in a
/// strip below in capture order, the options and the layer brush under the title bar, Cancel and Merge in the title bar.
struct FocusStackView: View {
    @ObservedObject var catalog: CatalogModel
    @StateObject private var model: FocusStackModel
    /// Raised by the inspection controls' Fit button.
    @State private var fit = 0
    private var inspectionMode: FocusStackInspectionMode { model.inspectionMode }
    @State private var relief: Float = 0.22
    @State private var inspectionOpacity: Float = 0.65
    @State private var invertRelief = false
    @State private var resetRelief = 0

    init(catalog: CatalogModel, request: FocusStackRequest) {
        self.catalog = catalog; _model = StateObject(wrappedValue: FocusStackModel(request: request))
    }
    var body: some View {
        ToolWorkspace(title: L10n.tr("Focus Stack"), status: status, statusIsWarning: statusIsWarning,
                      primary: L10n.tr("Merge"), primaryDisabled: !model.canMerge,
                      primaryOptions: CatalogModel.processed(model.request.assets) ? [(L10n.tr("Merge to TIFF"), { model.merge(catalog: catalog, format: .tiff) })] : [],
                      cancel: { model.close(catalog: catalog) }, action: { model.merge(catalog: catalog) },
                      toolbar: { toolbar }) {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        previewTabs
                        Rule()
                        canvas
                    }
                    if model.analysis != nil { layers }
                }
                if model.analysis != nil {
                    Rule()
                    filmstrip
                }
            }
        }
        .onAppear { model.start(catalog: catalog) }
        .onDisappear { model.stop() }
    }

    private var status: String {
        if case .failed(let message) = model.stage { return message }
        if let error = model.previewError { return error }
        guard let analysis = model.analysis else { return L10n.tr("\(model.request.assets.count) photos") }
        let unaligned = analysis.frames.filter { $0.shift == nil }.map(\.filename)
        if !unaligned.isEmpty { return L10n.tr("Couldn’t align \(unaligned.joined(separator: ", ")); stacked as framed") }
        let used = analysis.frames.count - model.settings.excluded.count
        guard let preview = model.preview else { return L10n.tr("\(used) of \(analysis.frames.count) photos") }
        let size = "\(preview.outputWidth.formatted()) × \(preview.outputHeight.formatted())"
        return L10n.tr("\(used) of \(analysis.frames.count) photos - \(size)")
    }
    private var statusIsWarning: Bool {
        if case .failed = model.stage { return true }
        return model.previewError != nil || model.analysis?.frames.contains { $0.shift == nil } == true
    }

    // MARK: Canvas

    /// The preview on the shared canvas. The source tint, the selected layer's highlight and the brush lie over the
    /// picture at its shown size, so they move and zoom with it; the depth and confidence views take its place there.
    /// The relief is a view of its own, turned and zoomed by itself.
    private var canvas: some View {
        let plain = inspectionMode == .image || inspectionMode == .sources
        let waiting = inspectionMode.requiresInspection && model.preview?.inspection == nil
        return ZStack {
            if let preview = model.preview, inspectionMode == .relief, !waiting {
                Theme.imageSurround
                FocusStackInspectionCanvas(preview: preview, mode: .relief, relief: relief, inverted: invertRelief, reset: resetRelief)
            } else if waiting {
                Theme.imageSurround
                if model.inspectionUnavailable { Text(L10n.tr("GPU preview unavailable")).foregroundStyle(.secondary) }
            } else {
                ZoomCanvas(image: model.preview?.image, dragPans: !(plain && (model.brush == .repair || model.selectedLayer != nil) && model.brush != nil),
                           showsControls: plain, fit: fit) { _ in
                    if let preview = model.preview {
                        if plain {
                            if model.showSources { Image(decorative: preview.sources, scale: 1).resizable().interpolation(.none).opacity(0.5) }
                            highlight
                            let brushMode = model.brush == .repair || model.selectedLayer != nil ? model.brush : nil
                            let brushColor = model.selectedLayer.flatMap(layerColor) ?? Theme.accent
                            BrushCanvas(mode: brushMode, diameter: model.brushDiameter,
                                        fillColor: brushMode != .remove ? brushColor.opacity(0.35) : .black.opacity(0.5)) { model.paint($0) }
                        } else {
                            FocusStackInspectionCanvas(preview: preview, mode: inspectionMode, opacity: inspectionOpacity)
                        }
                    }
                }
            }
            switch model.stage {
            case .preparing(let message, let fraction): ToolProgressCard(message: message, fraction: fraction)
            case .failed(let message):
                ContentUnavailableView(L10n.tr("Can’t Stack These Photos"), systemImage: "camera.macro", description: Text(message))
            case .ready:
                if model.rendering || (waiting && !model.inspectionUnavailable) { ToolProgressCard(message: L10n.tr("Creating preview…")).transition(.opacity) }
            }
        }
        .overlay(alignment: .bottomTrailing) { if model.preview != nil, !plain { inspectionControls } }
        .brushSizeKeys(diameter: $model.brushDiameter, isActive: { inspectionMode == .image || inspectionMode == .sources }) { event in
            guard model.analysis != nil else { return false }
            return MergeLayersPanel.handleKey(event, indices: layerFrames.map(\.index), selectedLayer: &model.selectedLayer, leaveOut: leaveOut)
        }
    }

    /// The selected layer in its color, and everything else dimmed.
    @ViewBuilder private var highlight: some View {
        if let layer = model.selectedLayer, let mask = model.layerMask, mask.photo == layer {
            LayerMaskHighlight(mask: mask.image, color: layerColor(layer) ?? Theme.accent)
        }
    }

    private var inspectionControls: some View {
        HStack(spacing: 10) {
            if inspectionMode == .relief {
                Text(L10n.tr("Relief"))
                FormSlider(value: Binding(get: { Double(relief) }, set: { relief = Float($0) }), in: 0...0.6).frame(width: 100).accessibilityLabel(L10n.tr("Relief"))
                Toggle(L10n.tr("Invert"), isOn: $invertRelief).toggleStyle(.formCheckbox)
                Button { resetRelief += 1 } label: { Image(systemName: "arrow.counterclockwise") }
                    .help(L10n.tr("Reset View")).accessibilityLabel(L10n.tr("Reset View"))
            } else {
                LinearGradient(colors: inspectionMode == .depth ? [.blue, .yellow] : [.red, .green], startPoint: .leading, endPoint: .trailing)
                    .frame(width: 50, height: 8).clipShape(Capsule())
                Text(inspectionMode == .depth ? L10n.tr("First → Last") : L10n.tr("Low → High"))
                FormSlider(value: Binding(get: { Double(inspectionOpacity) }, set: { inspectionOpacity = Float($0) }), in: 0...1).frame(width: 90).accessibilityLabel(L10n.tr("Opacity"))
                Button { fit += 1 } label: { Image(systemName: "arrow.down.right.and.arrow.up.left") }
                    .help(L10n.tr("Fit")).accessibilityLabel(L10n.tr("Fit"))
            }
        }
        .buttonStyle(.borderless).font(.callout).foregroundStyle(.white)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.black.opacity(0.75), in: Capsule()).environment(\.colorScheme, .dark).padding(12)
        .help(inspectionMode == .relief ? L10n.tr("Drag to orbit; scroll to zoom. Gaps mark missing focus evidence or depth jumps.") :
              (inspectionMode == .depth ? L10n.tr("Focus position in capture order, not physical distance. Hatching marks missing focus evidence.") :
               L10n.tr("Focus evidence from sharpness and agreement. Hatching marks missing focus evidence.")))
    }

    // MARK: Toolbar

    /// The options in one row under the title bar, then the layer brush, so the preview keeps the window's full width.
    private var toolbar: some View {
        HStack(spacing: 14) {
            Text(L10n.tr("Blend")).foregroundStyle(.secondary)
            FormSegments(title: L10n.tr("Blend"), selection: $model.settings.blending, options: FocusStackBlending.allCases, label: { $0.title }).labelsHidden().fixedSize()
                .help(L10n.tr("Edge-Aware takes each area from the photo that is sharpest there, with joins that follow the picture’s edges. Multiscale blends every detail size separately, for comparison; it can leave halos beside depth edges."))
            Toggle(L10n.tr("Correct Focus Breathing"), isOn: $model.settings.correctBreathing)
                .help(L10n.tr("Matches the small change in magnification that focusing causes, so details line up from photo to photo"))
            Toggle(L10n.tr("Crop to Common Area"), isOn: $model.settings.cropToCoverage)
                .help(L10n.tr("Crops to the area every included photo covers"))
            if model.request.latent == nil { LatentCheckbox(type: LatentImage.focusStack) }
            ToolbarDivider()
            paintControls.disabled(inspectionMode != .image && inspectionMode != .sources)
            Spacer(minLength: 0)
        }
        .disabled(model.analysis == nil)
    }

    /// View choices belong to the preview, independently of the processing options and the layer list.
    private var previewTabs: some View {
        FormSegments(title: L10n.tr("View"), selection: $model.inspectionMode,
                         options: FocusStackInspectionMode.allCases, label: { mode in
                switch mode {
                case .image: L10n.tr("Image")
                case .sources: L10n.tr("Sources")
                case .depth: L10n.tr("Depth")
                case .confidence: L10n.tr("Confidence")
                case .relief: L10n.tr("3D")
                }
            }).labelsHidden().fixedSize()
            .frame(maxWidth: .infinity).frame(height: 36).background(Theme.statusBar)
            .disabled(model.analysis == nil)
            .onAppear { if model.showSources { model.inspectionMode = .sources } }
            .onChange(of: inspectionMode) { _, mode in model.showSources = mode == .sources }
    }

    /// Undo and Redo, the brush size, then the brushes that add to and take from the selected layer and its reset, as in
    /// the night-sky tools. A brush icon clicked again puts the brush down.
    @ViewBuilder private var paintControls: some View {
        let layer = model.selectedLayer
        ToolUndoRedoButtons(canUndo: !model.history.undoStack.isEmpty, canRedo: !model.history.redoStack.isEmpty,
                            undo: model.history.undo, redo: model.history.redo)
        BrushSizeControl(diameter: $model.brushDiameter)
        ToolIconButton(icon: "bandage", label: L10n.tr("Repair Edge"), on: model.brush == .repair) { use(.repair) }
            .help(L10n.tr("Paint over a halo to repair it from an aligned source. No layer selection needed."))
        HStack(spacing: 2) {
            ToolIconButton(icon: "paintbrush.pointed", badge: "plus", label: L10n.tr("Add to Layer"), on: model.brush == .add && layer != nil) { use(.add) }
                .help(L10n.tr("Add to Layer: paint over the preview to take those areas from the selected layer’s photo alone"))
            ToolIconButton(icon: "paintbrush.pointed", badge: "minus", label: L10n.tr("Remove from Layer"), on: model.brush == .remove && layer != nil) { use(.remove) }
                .help(L10n.tr("Remove from Layer: paint over the preview to take the selected layer’s photo out of those areas; the other photos fill them"))
            ToolIconButton(icon: "wand.and.rays", label: L10n.tr("Smart Selection"), on: model.smartSelection) { model.smartSelection.toggle() }
                .help(L10n.tr("Smart Selection: a stroke selects the whole connected area at the depth it touches, with edges that follow the picture. Off, the brushes paint only where they go."))
            ToolIconButton(icon: "arrow.counterclockwise", label: L10n.tr("Reset Layer")) { model.resetPainting(layer) }
                .disabled(layer.map { l in !model.settings.strokes.contains { $0.photo == l } } ?? true)
                .help(L10n.tr("Removes what the brushes painted on the selected layer, so it is as the stack chose it"))
        }.disabled(layer == nil)
    }
    private func use(_ mode: FocusStackBrushMode) {
        let next: FocusStackBrushMode? = model.brush == mode ? nil : mode
        model.brush = next
        if next == .repair { model.selectedLayer = nil; model.inspectionMode = .image }
    }

    // MARK: Layers

    /// Each included photo is a layer: the areas the result takes from it. Click one to highlight it and paint it.
    private var layers: some View {
        MergeLayersPanel(
            items: layerFrames.map { frame in
                MergeLayerItem(index: frame.index, filename: frame.filename, thumbnail: frame.thumbnail, subtitle: nil,
                               share: model.preview?.contributions[frame.index] ?? 0, isBase: frame.index == model.reference,
                               isPainted: model.settings.strokes.contains { $0.photo == frame.index },
                               color: layerColor(frame.index) ?? .gray)
            },
            selectedLayer: $model.selectedLayer,
            hasStrokes: !model.settings.strokes.isEmpty,
            dimThreshold: 0,
            leaveOutHelp: L10n.tr("Leave this photo out of the stack (⌫)"),
            leaveOutMenuTitle: L10n.tr("Leave Out of Stack"),
            canLeaveOut: canLeaveOut,
            leaveOut: leaveOut,
            resetAll: { model.resetPainting(nil) }
        )
    }

    /// Included photos in capture order, as in the strip, so rows stay put while painting changes their shares.
    private var layerFrames: [FocusStackFrameInfo] {
        (model.analysis?.frames ?? []).filter { !model.settings.excluded.contains($0.index) }
    }

    /// The reference stays, and so do the last two photos.
    private func canLeaveOut(_ index: Int) -> Bool {
        index != model.reference && layerFrames.count > 2
    }
    /// Leaves a photo out of the stack; when it was selected, the next layer is selected instead.
    private func leaveOut(_ index: Int) {
        guard canLeaveOut(index) else { return }
        MergeLayersPanel.leaveOut(index, from: layerFrames.map(\.index), selectedLayer: &model.selectedLayer, toggle: model.toggle)
    }

    private func layerColor(_ index: Int) -> Color? {
        guard let frames = model.analysis?.frames, let position = frames.firstIndex(where: { $0.index == index }) else { return nil }
        return FocusStackPreview.layerColor(position: position, count: frames.count)
    }

    // MARK: Filmstrip

    /// The bracket in capture order: click a photo to keep its framing; the checkbox leaves it out.
    private var filmstrip: some View {
        ToolFilmstrip { ForEach(model.analysis?.frames ?? []) { frame in photo(frame) } }
    }

    private func photo(_ frame: FocusStackFrameInfo) -> some View {
        let isReference = model.reference == frame.index
        let included = !model.settings.excluded.contains(frame.index)
        return VStack(alignment: .leading, spacing: 4) {
            ToolFrameThumbnail(image: frame.thumbnail, asset: model.request.assets.indices.contains(frame.index) ? model.request.assets[frame.index] : nil,
                               previews: catalog.previews, outline: isReference ? Theme.accent : nil, badge: isReference ? L10n.tr("Base") : nil, dimmed: !included)
            .onTapGesture { model.makeReference(frame.index) }
            .help(L10n.tr("Keep the framing and exposure of this photo"))
            HStack(spacing: 4) {
                Toggle(isOn: Binding(get: { included }, set: { _ in model.toggle(frame.index) })) { EmptyView() }
                    .labelsHidden().toggleStyle(.formCheckbox).controlSize(.small)
                    .disabled(isReference || (included && model.settings.excluded.count >= (model.analysis?.frames.count ?? 0) - 2))
                    .help(L10n.tr("Include this photo in the stack"))
                RoundedRectangle(cornerRadius: Theme.Radius.tag).fill(layerColor(frame.index) ?? .gray).frame(width: 9, height: 9).opacity(included ? 1 : 0.35)
                Text(contribution(frame)).font(.system(size: 11, weight: .semibold)).monospacedDigit()
                Text(frame.filename).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }.frame(width: 132, alignment: .leading)
        }
        .help(alignmentHelp(frame))
    }

    /// The share of the result this photo supplies.
    private func contribution(_ frame: FocusStackFrameInfo) -> String {
        guard !model.settings.excluded.contains(frame.index), let preview = model.preview else { return "–" }
        return L10n.tr("\(Int(((preview.contributions[frame.index] ?? 0) * 100).rounded()))%")
    }

    private func alignmentHelp(_ frame: FocusStackFrameInfo) -> String {
        guard let shift = frame.shift, let scale = frame.scale else { return L10n.tr("\(frame.filename): couldn’t be aligned, used as framed") }
        let magnification = String(format: "%+.2f", locale: Locale.current, (scale - 1) * 100)
        let distance = String(format: "%.1f", locale: Locale.current, (shift.x * shift.x + shift.y * shift.y).squareRoot())
        let degrees = String(format: "%.2f", locale: Locale.current, frame.rotationDegrees ?? 0)
        return L10n.tr("\(frame.filename): magnified \(magnification)%, moved \(distance) px, turned \(degrees)°")
    }
}


