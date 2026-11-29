import SwiftUI
import CevicheCore

/// What the Convert Negative dialog shows: one scan with its frame's corners to move, as the negative or inverted in
/// place. Each scan keeps its own frame and history while the dialog is open; film, orientation and film base are
/// each scan's own too, unless the scans are balanced as one roll, which shares them and measures one inversion
/// on every scan to convert.
@MainActor
final class NegativeModel: ObservableObject {
    enum Stage: Equatable { case loading, ready, failed(String) }
    /// One step of a scan's history.
    struct State: Equatable { var frame: FrameQuad; var film: NegativeFilm; var orientation: NegativeOrientation; var base: SIMD3<Float>? }

    let request: NegativeRequest
    @Published private(set) var stage = Stage.loading
    /// The scan previewed, by position in the request.
    @Published var index = 0 { didSet { if index != oldValue { remember(request.assets[oldValue]); load() } } }
    @Published private(set) var scan: CGImage?
    /// The scan inverted as the frame measures it, while `invert` is on.
    @Published private(set) var inverted: CGImage?
    @Published private(set) var rendering = false
    @Published var invert = UserDefaults.standard.bool(forKey: "negativeInvert") {
        didSet { UserDefaults.standard.set(invert, forKey: "negativeInvert"); renderInverted() }
    }
    @Published private(set) var frame = FrameQuad.full {
        didSet {
            guard frame != oldValue else { return }
            // A scan loading measures its roll once it is ready.
            if isRoll { if dragStart == nil, remembersRoll { keepsRestored = false; measureRoll() } } else { renderInverted() }
        }
    }
    @Published private(set) var film = NegativeFilm.color {
        didSet { if film != oldValue { rememberRoll(); if remembersRoll { keepsRestored = false; rebalance() } } }
    }
    @Published private(set) var orientation = NegativeOrientation() { didSet { if orientation != oldValue { rememberRoll(); refreshPositives() } } }
    /// Film base picked on unexposed film at an exposure of 1, instead of the one read around each frame.
    @Published private(set) var base: SIMD3<Float>? {
        didSet { if base != oldValue { rememberRoll(); if remembersRoll { keepsRestored = false; rebalance() } } }
    }
    /// Waiting for a click on unexposed film.
    @Published var pickingBase = false
    /// Balance every scan to convert as one roll.
    @Published var roll = UserDefaults.standard.object(forKey: "negativeRoll") as? Bool ?? true {
        didSet { UserDefaults.standard.set(roll, forKey: "negativeRoll"); keepsRestored = false; if roll { measureRoll() } else { rollTask?.cancel(); measuring = nil; rollInversions = nil; apart = []; proposedRolls = []; renderInverted() } }
    }
    /// Each scan's inversion from the roll once every scan to convert is measured.
    @Published private(set) var rollInversions: [String: NegativeInversion]?
    /// Scans in the roll whose film base doesn't match the others', converted on their own.
    @Published private(set) var apart: Set<String> = []
    /// The rolls the measured scans look like, by capture order, settings and film base: a proposal to split the
    /// selection, never applied on its own.
    @Published private(set) var proposedRolls: [[String]] = []
    /// The scans that begin a roll once the selection is split; nil balances every scan as one roll.
    @Published private(set) var rollStarts: Set<String>?
    /// Whether the proposal was taken or turned down.
    @Published private(set) var rollsDecided = false
    /// Scans measured so far and how many, while the roll is measured.
    @Published private(set) var measuring: (done: Int, total: Int)?
    /// The paper color negatives are printed on, for every scan; nil inverts them.
    @Published var print: NegativePrint? = NegativeModel.savedPrint {
        didSet {
            UserDefaults.standard.set(print.flatMap { try? JSONEncoder().encode($0) }, forKey: "negativePrint")
            if print != oldValue { renderInverted(); refreshPositives() }
        }
    }
    private static var savedPrint: NegativePrint? {
        UserDefaults.standard.data(forKey: "negativePrint").flatMap { try? JSONDecoder().decode(NegativePrint.self, from: $0) }
    }
    @Published private(set) var undoStack: [State] = []
    @Published private(set) var redoStack: [State] = []
    /// Scans left out of the conversion; they can still be previewed.
    @Published private(set) var excluded: Set<String> = []
    private(set) var detected: FrameQuad?
    private var choices: [String: NegativeChoice] = [:]
    private var histories: [String: (undo: [State], redo: [State])] = [:]
    /// The frame when the corner being dragged was picked up.
    private var dragStart: FrameQuad?
    private weak var catalog: CatalogModel?
    private var previewer: NegativePreviewer?
    private var access: URL?
    private var loadTask: Task<Void, Never>?
    private var renderTask: Task<Void, Never>?
    private var rollTask: Task<Void, Never>?
    private var balanceTask: Task<Void, Never>?
    /// Each scan's part of the roll's measurement, in the frame it was measured in.
    private var samples: [String: NegativeSample] = [:]
    /// Each roll's shared film, orientation and base, by its first scan, so they carry over to the roll's other scans.
    private var rollStates: [String: State] = [:]
    /// Each scan's capture time and session settings, read when it is measured.
    private var sessions: [String: (captured: Date?, settings: String, camera: String)] = [:]
    /// False while a scan is loading, so the values it loads with aren't taken for a change to its roll.
    private var remembersRoll = true
    /// The roll's inversions came from the latent image and nothing they were measured from has changed: they convert
    /// and preview as saved while the scans are measured again only for their positives in the strip.
    private var keepsRestored = false
    /// Scans whose frame or film was set by hand, here or before the latent image was saved.
    private var framesSet: Set<String> = [], filmsSet: Set<String> = []
    /// Each measured scan's positive, small, for the strip.
    @Published private(set) var positives: [String: CGImage] = [:]
    private var positivesTask: Task<Void, Never>?
    /// Originals changed since the latent image was saved; their saved choices were dropped.
    @Published private(set) var changedSources: [String] = []
    @Published private(set) var changedIDs: Set<String> = []
    /// The latent image this window opened, or the one its conversion left, and what it last kept.
    private(set) var latentAssetID: String?
    private var savedLatent: NegativeLatent?

    /// Takes up a saved session when opened from a latent image: its scans left out, rolls, paper and each scan's
    /// choices, and the roll's inversions while they still fit. Set here, so nothing it restores counts as a change.
    init(request: NegativeRequest) {
        self.request = request
        guard let latent = request.latent else { return }
        let saved = latent.saved
        latentAssetID = latent.assetID; savedLatent = saved
        roll = saved.roll; print = saved.print; index = saved.shown
        excluded = Set(saved.frames.filter(\.excluded).map(\.assetID))
        rollStarts = saved.rollStarts.map(Set.init); rollsDecided = saved.rollsDecided; proposedRolls = saved.proposedRolls
        choices = [:]; rollStates = [:]
        for frame in saved.frames where frame.frame != nil || frame.film != nil || frame.base != nil || frame.orientation != NegativeOrientation() {
            choices[frame.assetID] = NegativeChoice(frame: frame.frame, film: frame.film, orientation: frame.orientation, base: frame.base)
        }
        framesSet = Set(saved.frames.filter(\.frameSet).map(\.assetID)); filmsSet = Set(saved.frames.filter(\.filmSet).map(\.assetID))
        if saved.roll {
            let byID = Dictionary(saved.frames.map { ($0.assetID, $0) }, uniquingKeysWith: { a, _ in a })
            for roll in rolls {
                guard let first = roll.first.flatMap({ byID[$0.id] }), let film = first.film else { continue }
                rollStates[first.assetID] = State(frame: first.frame ?? .full, film: film, orientation: first.orientation, base: first.base)
            }
        }
        if saved.hasRollInversions, request.assets.count > 1 {
            rollInversions = Dictionary(uniqueKeysWithValues: saved.frames.compactMap { f in f.inversion.map { (f.assetID, $0) } })
            apart = Set(saved.frames.filter(\.apart).map(\.assetID))
            keepsRestored = true
        }
    }

    var asset: CatalogAsset { request.assets[index] }
    private var state: State { State(frame: frame, film: film, orientation: orientation, base: base) }
    /// The scans to convert, in the request's order.
    var included: [CatalogAsset] { request.assets.filter { !excluded.contains($0.id) } }
    /// Whether the scans are balanced as one roll; a single scan is always its own.
    var isRoll: Bool { roll && request.assets.count > 1 }
    /// The scans to convert as the rolls they are balanced in: one, unless the selection was split.
    var rolls: [[CatalogAsset]] { NegativeRoll.rolls(included, id: \.id, starts: rollStarts) }
    /// What a scan's roll is known by: its first scan.
    private func rollKey(_ id: String) -> String { rolls.first { $0.contains { $0.id == id } }?.first?.id ?? id }
    /// Whether a scan begins a roll other than the first.
    func startsRoll(_ id: String) -> Bool { rolls.dropFirst().contains { $0.first?.id == id } }
    /// The number of the roll a scan is in, from 1.
    func rollNumber(_ id: String) -> Int? { rolls.firstIndex { $0.contains { $0.id == id } }.map { $0 + 1 } }
    private func rememberRoll() {
        guard isRoll, remembersRoll, stage == .ready else { return }
        rollStates[rollKey(asset.id)] = state
    }
    /// Splits the selection into the proposed rolls, or keeps it as one.
    func decideRolls(split: Bool) {
        rollsDecided = true
        guard split, proposedRolls.count > 1 else { return }
        // The roll on screen keeps what was set on it.
        let shared = rollStates[rollKey(asset.id)]
        rollStarts = Set(proposedRolls.compactMap(\.first))
        if let shared { rollStates[rollKey(asset.id)] = shared }
        keepsRestored = false; measureRoll()
    }
    /// Starts a roll at this scan, or joins it to the roll before.
    func toggleRollStart(_ id: String) {
        guard isRoll, included.first?.id != id, included.contains(where: { $0.id == id }) else { return }
        rollsDecided = true
        var starts = rollStarts ?? []
        if starts.contains(id) { starts.remove(id) } else { starts.insert(id) }
        rollStarts = starts.isEmpty ? nil : starts
        keepsRestored = false; measureRoll()
    }
    /// Whether everything converting needs is measured.
    var canConvert: Bool { stage != .loading && (!isRoll || rollInversions != nil) }
    /// Whether the scan's frame, film or orientation was changed here rather than left as detected.
    func changed(_ id: String) -> Bool {
        framesSet.contains(id) || filmsSet.contains(id) || (id == asset.id ? !undoStack.isEmpty : !(histories[id]?.undo.isEmpty ?? true))
    }
    /// Leaves a scan out of the conversion or takes it back; the last scan left can't go.
    func toggle(_ id: String) {
        if excluded.contains(id) { excluded.remove(id) } else if included.count > 1 { excluded.insert(id) }
        keepsRestored = false; measureRoll()
    }
    /// Previews the scan `offset` places along, staying within the request.
    func step(_ offset: Int) { index = min(request.assets.count - 1, max(0, index + offset)) }

    func start(catalog: CatalogModel) {
        guard self.catalog == nil else { return }
        self.catalog = catalog
        catalog.negativeHistory = self
        if let latent = request.latent { checkSources(latent.sources, catalog: catalog) }
        load()
    }
    func stop() {
        loadTask?.cancel(); renderTask?.cancel(); rollTask?.cancel(); balanceTask?.cancel(); positivesTask?.cancel()
        access?.stopAccessingSecurityScopedResource(); access = nil
        if catalog?.negativeHistory === self { catalog?.negativeHistory = nil }
    }
    /// Every scan's choices, the one on screen included.
    func allChoices() -> [String: NegativeChoice] {
        if stage == .ready { remember(asset) }
        return NegativeRoll.choices(request.assets.map(\.id), kept: choices, samples: samples, inversions: isRoll ? rollInversions : nil,
                                    shared: { self.rollShared(self.rollKey($0)) }, print: print)
    }
    /// What a roll's scans share, by the roll's first scan.
    private func rollShared(_ key: String) -> NegativeRollShared? {
        rollStates[key].map { NegativeRollShared(film: $0.film, orientation: $0.orientation, base: $0.base) }
    }
    private func remember(_ asset: CatalogAsset) {
        guard previewer != nil else { return }
        choices[asset.id] = NegativeChoice(frame: frame, film: film, orientation: orientation, base: base)
        histories[asset.id] = (undoStack, redoStack)
    }

    /// What the crop shows: the inverted scan once there is one, else the negative.
    var shown: CGImage? { invert ? inverted ?? scan : scan }

    // MARK: Changes

    /// Moves one corner while it is dragged; the whole drag is one step of history.
    func drag(corner: Int, to point: CGPoint) {
        var moved = frame
        moved.corners[corner] = CGPoint(x: min(1, max(0, point.x)), y: min(1, max(0, point.y)))
        guard moved.isValid else { return }
        if dragStart == nil { dragStart = frame }
        frame = moved
    }
    func endDrag() {
        if let dragStart, dragStart != frame {
            record(State(frame: dragStart, film: film, orientation: orientation, base: base))
            framesSet.insert(asset.id); keepsRestored = false
        }
        dragStart = nil
        if isRoll { measureRoll() }
    }
    func resetFrame() {
        guard let detected, detected != frame else { return }
        record(state); frame = detected; framesSet.remove(asset.id)
    }
    func setFilm(_ new: NegativeFilm) {
        guard new != film else { return }
        record(state); film = new; filmsSet.insert(asset.id)
    }
    /// Takes the film base from unexposed film at `point` on the scan.
    func pickBase(at point: CGPoint) {
        pickingBase = false
        guard stage == .ready, let previewer, dragStart == nil else { return }
        let color = previewer.base(at: CGPoint(x: min(1, max(0, point.x)), y: min(1, max(0, point.y))))
        guard color.min() > 0 else { return }
        record(state); base = color
    }
    /// Reads the film base around the frame again.
    func clearBase() {
        guard stage == .ready, base != nil else { return }
        record(state); base = nil
    }
    func rotate(clockwise: Bool) {
        guard stage == .ready, dragStart == nil else { return }
        record(state); orientation = orientation.rotated(clockwise: clockwise)
    }
    func flip(horizontal: Bool) {
        guard stage == .ready, dragStart == nil else { return }
        record(state); orientation = orientation.flipped(horizontal: horizontal)
    }
    private func record(_ old: State) { undoStack.append(old); redoStack = [] }
    func undo() { step(from: &undoStack, to: &redoStack) }
    func redo() { step(from: &redoStack, to: &undoStack) }
    private func step(from: inout [State], to: inout [State]) {
        guard stage == .ready, dragStart == nil, let target = from.popLast() else { return }
        to.append(state)
        frame = target.frame; film = target.film; orientation = target.orientation; base = target.base
    }

    // MARK: Rendering

    private func load() {
        guard let catalog else { return }
        loadTask?.cancel(); renderTask?.cancel()
        access?.stopAccessingSecurityScopedResource(); access = nil
        previewer = nil; scan = nil; inverted = nil; dragStart = nil; stage = .loading
        let asset = self.asset
        (undoStack, redoStack) = histories[asset.id] ?? ([], [])
        loadTask = Task {
            do {
                let url = try await catalog.resolveOriginal(asset)
                if url.startAccessingSecurityScopedResource() { access = url }
                let previewer = try await Task.detached(priority: .userInitiated) { try autoreleasepool { try NegativePreviewer(url) } }.value
                guard !Task.isCancelled else { return }
                let saved = choices[asset.id]
                let frame = saved?.frame ?? previewer.detected
                // A roll keeps the film, orientation and base it had on the scan before.
                let shared = isRoll ? rollStates[rollKey(asset.id)] : nil
                let film = await Task.detached(priority: .userInitiated) { shared?.film ?? saved?.film ?? previewer.suggestedFilm(frame) }.value
                guard !Task.isCancelled else { return }
                sessions[asset.id] = NegativeRollScan.session(url)
                self.previewer = previewer; detected = previewer.detected; scan = previewer.scan
                remembersRoll = false
                orientation = shared?.orientation ?? saved?.orientation ?? NegativeOrientation(); base = shared.map(\.base) ?? saved?.base
                self.frame = frame; self.film = film
                remembersRoll = true
                stage = .ready
                rememberRoll()
                if isRoll { measureRoll() }
                renderInverted()
            } catch {
                guard !Task.isCancelled else { return }
                stage = .failed(error.localizedDescription)
                if request.assets.count == 1 { close(with: Failure(L10n.tr("Couldn’t Convert the Negatives"), error)) }
            }
        }
    }
    /// The only photo couldn't be read: there is nothing to work with, so the tool closes and says why. With several,
    /// the failure stays on that photo and the others can still be used.
    private func close(with failure: Failure) {
        guard let catalog else { return }
        stop(); catalog.negative = nil; catalog.failure = failure
    }

    /// Shows the scan inverted again after its film or base changed, or the roll's inversion once it is measured anew.
    private func rebalance() { if isRoll { balanceRoll() } else { renderInverted() } }

    private func renderInverted() {
        renderTask?.cancel()
        guard invert else { rendering = false; return }
        guard let previewer, frame.isValid else { return }
        let roll = isRoll ? rollInversions?[asset.id] : nil
        // A roll still being measured keeps the preview it has.
        guard !isRoll || roll != nil else { rendering = true; return }
        let frame = self.frame, film = self.film, base = self.base, print = self.print
        rendering = true
        renderTask = Task {
            // Dragging a corner moves it many times a second; only where it rests is rendered.
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            let image = await Task.detached(priority: .userInitiated) {
                try? roll.map { try previewer.inverted($0, print: print) } ?? previewer.inverted(frame, film: film, base: base, print: print)
            }.value
            guard !Task.isCancelled else { return }
            if let image { inverted = image }
            rendering = false
        }
    }
}

// MARK: Roll

extension NegativeModel {
    /// The frame a scan is converted in, if it was looked at here.
    private func knownFrame(_ asset: CatalogAsset) -> FrameQuad? {
        asset.id == self.asset.id && stage == .ready ? frame : choices[asset.id]?.frame
    }

    /// Measures the scans to convert that have no sample in their frame yet, one after another, then balances the roll.
    fileprivate func measureRoll() {
        rollTask?.cancel()
        guard isRoll, let catalog else { return }
        let missing = included.filter { NegativeRoll.needsSample(samples[$0.id], frame: knownFrame($0)) }
        guard !missing.isEmpty else { measuring = nil; if keepsRestored { refreshPositives() } else { balanceRoll() }; return }
        // Saved inversions stand while the scans are measured for the strip.
        if !keepsRestored { rollInversions = nil }
        rollTask = Task {
            for (number, asset) in missing.enumerated() {
                measuring = (number, missing.count)
                let frame = knownFrame(asset)
                do {
                    let sample: NegativeSample
                    if asset.id == self.asset.id, stage == .ready, let previewer {
                        let frame = frame ?? previewer.detected
                        sample = await Task.detached(priority: .userInitiated) { previewer.rollSample(frame) }.value
                    } else {
                        let url = try await catalog.resolveOriginal(asset)
                        let access = url.startAccessingSecurityScopedResource()
                        defer { if access { url.stopAccessingSecurityScopedResource() } }
                        sample = try await Task.detached(priority: .userInitiated) { try autoreleasepool { try NegativeConverter.rollSample(url, frame: frame) } }.value
                        if sessions[asset.id] == nil { sessions[asset.id] = await Task.detached(priority: .userInitiated) { NegativeRollScan.session(url) }.value }
                    }
                    guard !Task.isCancelled else { return }
                    samples[asset.id] = sample
                } catch {
                    // A scan that can't be read is left out of the measurement; converting reports it.
                    if Task.isCancelled { return }
                }
            }
            measuring = nil
            if keepsRestored { refreshPositives() } else { balanceRoll() }
        }
    }

    /// One inversion from every measured scan to convert, with the roll's film and base.
    fileprivate func balanceRoll() {
        balanceTask?.cancel()
        guard isRoll, measuring == nil, !keepsRestored else { return }
        rollInversions = nil
        // Each roll on its own, with the film and base set on it; a roll never looked at is measured as it comes.
        let groups = NegativeRoll.groups(rolls.map { $0.map(\.id) }, samples: samples, shared: rollShared)
        guard !groups.isEmpty else { return }
        let scans = included.compactMap { asset -> (id: String, scan: NegativeRollScan)? in
            guard let sample = samples[asset.id], let session = sessions[asset.id] else { return nil }
            return (asset.id, NegativeRoll.rollScan(sample, session: session))
        }
        balanceTask = Task {
            let result = await Task.detached(priority: .userInitiated) { NegativeRoll.balance(groups, scans: scans) }.value
            guard !Task.isCancelled else { return }
            rollInversions = result.inversions; apart = result.apart; proposedRolls = result.proposed
            renderInverted(); refreshPositives()
        }
    }

    /// The orientation a scan converts in: its roll's, else its own.
    private func orientation(of id: String) -> NegativeOrientation {
        if id == asset.id, stage == .ready { return orientation }
        return rollShared(rollKey(id))?.orientation ?? choices[id]?.orientation ?? NegativeOrientation()
    }

    /// Renders every measured scan's positive for the strip, with its roll's inversion, orientation and paper.
    fileprivate func refreshPositives() {
        positivesTask?.cancel()
        guard isRoll, let inversions = rollInversions else { return }
        let work = included.compactMap { asset -> (String, NegativeThumbnail, NegativeInversion, NegativeOrientation)? in
            guard let thumbnail = samples[asset.id]?.thumbnail, let inversion = inversions[asset.id] else { return nil }
            return (asset.id, thumbnail, inversion, orientation(of: asset.id))
        }
        guard !work.isEmpty else { return }
        let print = self.print
        positivesTask = Task {
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled else { return }
            let made = await Task.detached(priority: .utility) {
                Dictionary(work.compactMap { id, thumbnail, inversion, orientation in
                    thumbnail.positive(inversion, orientation: orientation, print: print).map { (id, $0) }
                }, uniquingKeysWith: { a, _ in a })
            }.value
            guard !Task.isCancelled else { return }
            positives.merge(made) { _, new in new }
        }
    }

    /// What the shown scan looks like on each of `prints` (nil: inverted, no paper), in order, as each is made.
    /// Nil while the scan's inversion is still being measured.
    func printPreviews(_ prints: [NegativePrint?]) -> AsyncStream<(Int, CGImage)>? {
        guard stage == .ready, let previewer, frame.isValid else { return nil }
        let roll = isRoll ? rollInversions?[asset.id] : nil
        guard !isRoll || roll != nil else { return nil }
        let frame = self.frame, film = self.film, base = self.base, orientation = self.orientation
        let thumbnail = isRoll ? samples[asset.id]?.thumbnail : nil
        return AsyncStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                let small = thumbnail ?? previewer.thumbnail(frame)
                let inversion = roll ?? previewer.inversion(frame, film: film, base: base)
                for (i, print) in prints.enumerated() {
                    guard !Task.isCancelled else { break }
                    if let image = small.positive(inversion, orientation: orientation, print: print) { continuation.yield((i, image)) }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    /// Changes whenever the pictures of papers and stocks would.
    var printPreviewKey: String {
        "\(asset.id) \(stage == .ready) \(frame) \(film) \(orientation) \(String(describing: base)) \(String(describing: isRoll ? rollInversions?[asset.id] : nil))"
    }

    /// Shows the next scan converted apart from its roll.
    func showNextApart() {
        let ids = request.assets.map(\.id)
        let order = Array(ids[(index + 1)...]) + Array(ids[...index])
        if let next = order.first(where: { apart.contains($0) && !excluded.contains($0) }), let position = ids.firstIndex(of: next) { index = position }
    }
}

// MARK: Latent image

extension NegativeModel {
    /// The session as a latent image keeps it: every scan's choices as converting would take them.
    func latentState() -> NegativeLatent {
        let all = allChoices()
        let frames = request.assets.map { asset -> NegativeLatent.Frame in
            var frame = NegativeLatent.Frame(assetID: asset.id)
            let choice = all[asset.id]
            frame.excluded = excluded.contains(asset.id)
            frame.frame = choice?.frame; frame.film = choice?.film; frame.base = choice?.base
            frame.orientation = choice?.orientation ?? NegativeOrientation()
            frame.inversion = isRoll ? rollInversions?[asset.id] : nil
            frame.apart = isRoll && apart.contains(asset.id)
            frame.frameSet = framesSet.contains(asset.id); frame.filmSet = filmsSet.contains(asset.id)
            return frame
        }
        // A roll can't start at the first scan to convert, which leaving scans out may have made one.
        let starts = rollStarts.map { starts in included.dropFirst().map(\.id).filter(starts.contains) }
        return NegativeLatent(frames: frames, roll: roll, rollStarts: starts?.isEmpty == false ? starts : nil,
                              rollsDecided: rollsDecided, proposedRolls: proposedRolls, print: print, shown: index)
    }

    /// Keeps the session in its latent image: a new one only for a conversion with Keep Latent Image ticked, which
    /// closing updates. It is kept before the conversion runs, so a stopped or failed conversion can be taken up again.
    func keepLatent(catalog: CatalogModel, output: Bool) {
        guard output && LatentPreference.keeps(LatentImage.negative) || latentAssetID != nil, stage != .loading, let store = catalog.store else { return }
        let state = latentState()
        guard state != savedLatent, let picture = inverted ?? positives[asset.id] ?? scan else { return }
        savedLatent = state
        let sources = request.assets, into = latentAssetID
        let stem = ((included.first ?? sources[0]).filename as NSString).deletingPathExtension
        Task {
            do {
                var references: [LatentImage.Source] = []
                for asset in sources { references.append(try await catalog.latentSource(asset)) }
                let latent = try LatentImage(catalogID: store.manifest.id, sources: references, negative: state, width: picture.width, height: picture.height)
                latentAssetID = try await catalog.storeLatent(latent, pictures: try LatentImage.pictures(picture), name: "\(stem)-Negatives",
                                                              sources: sources, into: latentAssetID ?? into, store: store)
            } catch is CancellationError {
            } catch { savedLatent = nil; catalog.failure = Failure(L10n.tr("Couldn’t Keep It Editable"), error) }
        }
    }

    /// Originals changed since the session was saved lose their saved choices and the roll is measured again; one
    /// that can't be found fails on its own when shown or converted.
    fileprivate func checkSources(_ sources: [LatentImage.Source], catalog: CatalogModel) {
        Task {
            var changed: [String] = []
            for (source, asset) in zip(sources, request.assets) {
                guard let url = try? await catalog.resolveOriginal(asset) else { continue }
                let unchanged = await Task.detached(priority: .utility) { () -> Bool in
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    return (try? source.validate(url)) != nil || !FileManager.default.fileExists(atPath: url.path)
                }.value
                if !unchanged { changed.append(asset.id) }
            }
            guard !changed.isEmpty, !Task.isCancelled else { return }
            for id in changed { choices[id] = nil; histories[id] = nil; framesSet.remove(id); filmsSet.remove(id); samples[id] = nil }
            changedSources = request.assets.filter { changed.contains($0.id) }.map(\.filename); changedIDs = Set(changed)
            keepsRestored = false
            if changed.contains(asset.id) { load() } else if isRoll { measureRoll() }
        }
    }
}

/// Edit › Undo and Redo while the Convert Negative dialog is open.
struct NegativeUndoCommands: View {
    @ObservedObject var model: NegativeModel
    var body: some View {
        Button(L10n.tr("Undo"), action: model.undo).keyboardShortcut("z").disabled(model.undoStack.isEmpty)
        Button(L10n.tr("Redo"), action: model.redo).keyboardShortcut("z", modifiers: [.command, .shift]).disabled(model.redoStack.isEmpty)
    }
}

struct NegativeDialog: View {
    @ObservedObject var catalog: CatalogModel
    @StateObject private var model: NegativeModel
    /// The scan strip's height, kept across launches.
    @AppStorage("negativeStripHeight") private var stripHeight = 112.0
    private static var stripHeights: ClosedRange<Double> { 84...240 }
    init(catalog: CatalogModel, request: NegativeRequest) {
        self.catalog = catalog
        _model = StateObject(wrappedValue: NegativeModel(request: request))
    }

    var body: some View {
        let count = model.included.count
        ToolWorkspace(title: L10n.tr("Convert Negative"), status: summary, statusIsWarning: !model.changedSources.isEmpty,
                      primary: L10n.tr("Convert"),
                      primaryDisabled: !catalog.canStartJob || !model.canConvert, cancel: close,
                      action: {
                          // Kept first, so a conversion stopped or failing partway leaves the session to take up again.
                          model.keepLatent(catalog: catalog, output: true)
                          catalog.startNegative(model.included, choices: model.allChoices()); model.stop(); catalog.negative = nil
                      },
                      escape: { if model.pickingBase { model.pickingBase = false } else { close() } },
                      // A session opened from its latent image keeps what was changed, so the button doesn't say Cancel.
                      cancelTitle: model.request.latent == nil ? nil : L10n.tr("Close")) {
            controls
        } content: {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    Group {
                        switch model.stage {
                        case .loading:
                            VStack(spacing: 10) {
                                ProgressView().controlSize(.small)
                                Text(L10n.tr("Developing \(model.asset.filename)…")).font(.system(size: 12)).foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity, maxHeight: .infinity)
                        case .failed(let message):
                            Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                        case .ready:
                            cropPane.padding(16)
                                .overlay(alignment: .topTrailing) { if model.invert && model.rendering { ProgressView().controlSize(.small).padding(16) } }
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    if model.request.assets.count > 1 { Rule(); strip.padding(.horizontal, 16).padding(.vertical, 8).background(Theme.panel) }
                }
                // Always there, so the preview keeps its size; black and white film only inverts.
                ToolSidePanel { NegativePrintPanel(model: model).disabled(model.film != .color || model.stage != .ready).opacity(model.film == .color ? 1 : 0.4) }
            }
        }
        .onAppear { model.start(catalog: catalog) }
        .onDisappear { model.stop() }
    }

    private func close() { model.keepLatent(catalog: catalog, output: false); model.stop(); catalog.negative = nil }

    private var summary: String {
        if !model.changedSources.isEmpty { return L10n.tr("Changed since saved: \(model.changedSources.formatted(.list(type: .and)))") }
        let photos = model.request.assets
        // The scan shown, and where it is in the strip.
        return photos.count == 1 ? photos[0].filename : L10n.tr("\((model.index + 1).formatted()) of \(photos.count.formatted()) - \(model.asset.filename)")
    }

    // MARK: Crop

    /// The negative with the frame's corners, each dragged on its own.
    private var cropPane: some View {
        fitted(model.shown) { size in
            let corners = model.frame.corners.map { model.orientation.displayPoint($0) }
                .map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) }
            ZStack(alignment: .topLeading) {
                // A click on unexposed film while picking the base.
                Color.clear.contentShape(Rectangle())
                    .gesture(SpatialTapGesture(coordinateSpace: .named("scan")).onEnded {
                        model.pickBase(at: model.orientation.scanPoint(CGPoint(x: $0.location.x / size.width, y: $0.location.y / size.height)))
                    }, including: model.pickingBase ? .all : .none)
                    .onContinuousHover { phase in
                        guard model.pickingBase else { return }
                        if case .active = phase { NSCursor.crosshair.set() } else { NSCursor.arrow.set() }
                    }
                // Outside the frame dimmed. Drawn only: the film base is picked on the unexposed film out there.
                Path { path in
                    path.addRect(CGRect(origin: .zero, size: size))
                    path.addLines(corners); path.closeSubpath()
                }.fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true)).allowsHitTesting(false)
                Path { path in path.addLines(corners); path.closeSubpath() }
                    .stroke(Color.white, lineWidth: 1.5).shadow(radius: 1).allowsHitTesting(false)
                ForEach(0..<4, id: \.self) { corner in
                    Circle().fill(Color.white).frame(width: 12, height: 12)
                        .overlay(Circle().stroke(Color.black.opacity(0.5), lineWidth: 1))
                        .frame(width: 28, height: 28).contentShape(Circle())
                        .position(corners[corner])
                        .gesture(DragGesture(coordinateSpace: .named("scan"))
                            .onChanged { model.drag(corner: corner, to: model.orientation.scanPoint(CGPoint(x: $0.location.x / size.width, y: $0.location.y / size.height))) }
                            .onEnded { _ in model.endDrag() })
                        // Corners sit on the film's edge, where the base is picked.
                        .allowsHitTesting(!model.pickingBase)
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .coordinateSpace(name: "scan")
        }
    }

    /// `image` as large as fits, with `overlay` laid over it in its own size.
    private func fitted(_ image: CGImage?, @ViewBuilder overlay: @escaping (CGSize) -> some View) -> some View {
        let swaps = model.orientation.swapsDimensions
        let aspect = image.map { swaps ? CGFloat($0.height) / CGFloat(max(1, $0.width)) : CGFloat($0.width) / CGFloat(max(1, $0.height)) } ?? 1.5
        return GeometryReader { geometry in
            if let image {
                Image(decorative: image, scale: 1).resizable()
                    .frame(width: swaps ? geometry.size.height : geometry.size.width, height: swaps ? geometry.size.width : geometry.size.height)
                    .rotationEffect(.degrees(Double(model.orientation.quarterTurns) * 90))
                    .scaleEffect(x: model.orientation.mirrored ? -1 : 1, y: 1)
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .overlay(alignment: .topLeading) { overlay(geometry.size) }
            }
        }
        .aspectRatio(aspect, contentMode: .fit)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Controls

    /// The tool's options in the shared options bar: history, how the scan is read, the roll, then framing.
    private var controls: some View {
        HStack(spacing: 14) {
            HStack(spacing: 2) {
                ToolIconButton(icon: "arrow.uturn.backward", label: L10n.tr("Undo")) { model.undo() }.disabled(model.undoStack.isEmpty).help(L10n.tr("Undo (⌘Z)"))
                ToolIconButton(icon: "arrow.uturn.forward", label: L10n.tr("Redo")) { model.redo() }.disabled(model.redoStack.isEmpty).help(L10n.tr("Redo (⇧⌘Z)"))
            }
            ToolbarDivider()
            ToolIconButton(icon: "circle.lefthalf.filled", label: L10n.tr("Invert"), on: model.invert) { model.invert.toggle() }.help(L10n.tr("Invert"))
            FormSegments(title: L10n.tr("Film"), selection: Binding(get: { model.film }, set: { model.setFilm($0) }), options: NegativeFilm.allCases,
                         label: { $0.localizedTitle }).labelsHidden().fixedSize().disabled(model.stage != .ready)
            HStack(spacing: 6) {
                ToolIconButton(icon: "eyedropper", label: L10n.tr("Pick film base"), on: model.pickingBase) { model.pickingBase.toggle() }.help(L10n.tr("Pick film base"))
                if let picked = model.base {
                    // The picked color at full brightness; its level depends on the exposure it is given at.
                    let base = picked / max(1e-6, picked.max())
                    Button { model.clearBase() } label: {
                        RoundedRectangle(cornerRadius: Theme.Radius.tag)
                            .fill(Color(.sRGBLinear, red: Double(base.x), green: Double(base.y), blue: Double(base.z)))
                            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.tag).strokeBorder(Color.white.opacity(0.4), lineWidth: 1))
                            .frame(width: 14, height: 14)
                    }
                    .buttonStyle(.plain).help(L10n.tr("Film base - click to measure it again")).accessibilityLabel(L10n.tr("Film base - click to measure it again"))
                }
            }.disabled(model.stage != .ready)
            if model.request.assets.count > 1 {
                ToolbarDivider()
                rollControls
            }
            ToolbarDivider()
            HStack(spacing: 2) {
                ToolIconButton(icon: "viewfinder", label: L10n.tr("Auto Frame")) { model.resetFrame() }.help(L10n.tr("Auto Frame"))
                    .disabled(model.detected == nil || model.detected == model.frame)
                ToolIconButton(icon: "rotate.left", label: L10n.tr("Rotate left")) { model.rotate(clockwise: false) }.help(L10n.tr("Rotate left") + " (⌘[)")
                ToolIconButton(icon: "rotate.right", label: L10n.tr("Rotate right")) { model.rotate(clockwise: true) }.help(L10n.tr("Rotate right") + " (⌘])")
                ToolIconButton(icon: "arrow.left.and.right.righttriangle.left.righttriangle.right", label: L10n.tr("Flip horizontal")) { model.flip(horizontal: true) }.help(L10n.tr("Flip horizontal"))
                ToolIconButton(icon: "arrow.up.and.down.righttriangle.up.righttriangle.down", label: L10n.tr("Flip vertical")) { model.flip(horizontal: false) }.help(L10n.tr("Flip vertical"))
            }.disabled(model.stage != .ready)
            Spacer(minLength: 0)
            if model.request.latent == nil { LatentCheckbox(type: LatentImage.negative) }
        }
    }

    /// Same Roll balances the scans together, as frames of one roll; while they are measured a bar shows how far it is,
    /// then a proposal to split them when they look like several rolls, or a count of scans whose film base didn't match.
    @ViewBuilder private var rollControls: some View {
        Toggle(L10n.tr("Same Roll"), isOn: $model.roll)
            .help(L10n.tr("Balance the scans together, as frames of one roll, instead of each on its own"))
        if let measuring = model.measuring {
            ProgressView(value: Double(measuring.done), total: Double(max(1, measuring.total))).controlSize(.small).frame(width: 60)
                .help(L10n.tr("Measuring \(measuring.done + 1) of \(measuring.total)"))
        } else if model.isRoll, !model.rollsDecided, model.proposedRolls.count > 1 {
            // The scans look like several rolls: offered, never applied unasked.
            HStack(spacing: 6) {
                Button(L10n.tr("Split into \(model.proposedRolls.count) Rolls")) { model.decideRolls(split: true) }
                    .buttonStyle(.secondaryAction).controlSize(.small)
                    .help(L10n.tr("Balance each roll on its own. Rolls are told apart by capture order, camera settings and film base."))
                ToolIconButton(icon: "xmark", label: L10n.tr("Keep the scans as one roll")) { model.decideRolls(split: false) }
                    .help(L10n.tr("Keep the scans as one roll"))
            }
        } else if model.isRoll, case let apart = model.apart.subtracting(model.excluded), !apart.isEmpty {
            // The split proposal already points at these scans while it is offered.
            Button { model.showNextApart() } label: {
                Label("\(apart.count)", systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning).monospacedDigit()
            }
            .buttonStyle(.plain).help(L10n.tr("Different film base - converted on its own"))
        }
    }

    // MARK: Scans

    /// Every scan under the preview: a click previews it, ← and → step through them, and the checkbox leaves one out of
    /// the conversion. A dot marks the scans whose frame, film or orientation was changed here.
    private var strip: some View {
        let height = min(Self.stripHeights.upperBound, max(Self.stripHeights.lowerBound, stripHeight))
        return VStack(spacing: 0) {
            FilmstripResizeHandle(height: $stripHeight, range: Self.stripHeights, defaultHeight: 112).zIndex(1)
            ScrollViewReader { reader in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 8) {
                        ForEach(Array(model.request.assets.enumerated()), id: \.element.id) { index, asset in
                            if model.isRoll, model.startsRoll(asset.id) { Rule(.vertical).frame(height: height - 30).padding(.horizontal, 4) }
                            scanCell(asset, index: index, side: height - 30).id(asset.id)
                        }
                    }.padding(.vertical, 6)
                }
                .onChange(of: model.index) { _, index in
                    withAnimation(.easeOut(duration: 0.2)) { reader.scrollTo(model.request.assets[index].id, anchor: .center) }
                }
            }.frame(height: height)
        }
        .background {
            // ← and → step through the scans wherever the focus is.
            Button("") { model.step(-1) }.keyboardShortcut(.leftArrow, modifiers: []).opacity(0)
            Button("") { model.step(1) }.keyboardShortcut(.rightArrow, modifiers: []).opacity(0)
        }
    }

    private func scanCell(_ asset: CatalogAsset, index: Int, side: CGFloat) -> some View {
        let shown = index == model.index, included = !model.excluded.contains(asset.id)
        return VStack(alignment: .leading, spacing: 4) {
            Group {
                // The positive once the roll is balanced, while the preview shows positives.
                // A scan left out isn't balanced with the roll, so it stays a negative.
                if model.invert, model.isRoll, included, let positive = model.positives[asset.id] {
                    Image(decorative: positive, scale: 1).resizable().aspectRatio(contentMode: .fill)
                } else {
                    CatalogThumbnail(asset: asset, previews: catalog.previews)
                }
            }
                .frame(width: side * 1.5, height: side).background(Color.black.opacity(0.22))
                .clipped()
                .selectionRing(shown ? Theme.accent : nil)
                .opacity(included ? 1 : 0.35)
                .overlay(alignment: .bottomTrailing) {
                    if model.changedIDs.contains(asset.id) {
                        Image(systemName: "exclamationmark.arrow.triangle.2.circlepath").font(.system(size: 9)).foregroundStyle(Theme.warning)
                            .padding(3).background(.black.opacity(0.5), in: RoundedRectangle(cornerRadius: Theme.Radius.tag)).environment(\.colorScheme, .dark).padding(3)
                            .help(L10n.tr("Changed since saved: \(asset.filename)"))
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if model.changed(asset.id) {
                        Circle().fill(Theme.accent).frame(width: 7, height: 7).padding(5)
                            .help(L10n.tr("Changed here"))
                    }
                }
                .overlay(alignment: .topLeading) {
                    if model.isRoll, model.apart.contains(asset.id) {
                        Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 9)).foregroundStyle(Theme.warning)
                            .padding(3).background(.black.opacity(0.5), in: RoundedRectangle(cornerRadius: Theme.Radius.tag)).environment(\.colorScheme, .dark).padding(3)
                            .help(L10n.tr("Different film base - converted on its own"))
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { model.index = index }
                .accessibilityElement(children: .ignore).accessibilityAddTraits(shown ? [.isButton, .isSelected] : .isButton)
                .accessibilityLabel(asset.filename)
                .contextMenu {
                    Button(included ? L10n.tr("Leave Out") : L10n.tr("Include")) { model.toggle(asset.id) }
                        .disabled(included && model.included.count == 1)
                    if model.isRoll, included, model.included.first?.id != asset.id {
                        Button(model.startsRoll(asset.id) ? L10n.tr("Join Previous Roll") : L10n.tr("Start New Roll Here")) { model.toggleRollStart(asset.id) }
                    }
                }
                .help(model.isRoll && model.rollStarts != nil ? L10n.tr("\(asset.filename) - roll \(model.rollNumber(asset.id) ?? 1)") : asset.filename)
            HStack(spacing: 4) {
                Toggle(isOn: Binding(get: { included }, set: { _ in model.toggle(asset.id) })) { EmptyView() }
                    .labelsHidden().toggleStyle(.formCheckbox).controlSize(.small)
                    .disabled(included && model.included.count == 1).help(L10n.tr("Convert this scan"))
                Text(asset.filename).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }.frame(width: side * 1.5, alignment: .leading)
        }
    }
}

/// The side panel of papers, or of stocks on the chosen paper, each a picture of the shown scan as it would print.
struct NegativePrintPanel: View {
    @ObservedObject var model: NegativeModel
    @State private var showsStocks = false
    @State private var pictures: [Int: CGImage] = [:]

    private var catalog: FilmCatalog { .shared }
    private var stock: String { model.print?.stock ?? NegativePrint.defaultStock }
    private var stocks: [FilmProfile] { catalog.films.filter { !$0.isPositive && !$0.isMonochrome } }
    /// What the grid shows, with what each prints on: no paper and every paper, or every stock on the paper chosen.
    private var choices: [(id: String, name: String, print: NegativePrint?)] {
        if showsStocks, let print = model.print {
            return stocks.map { ($0.id, $0.name, NegativePrint(stock: $0.id, paper: print.paper)) }
        }
        return [("", L10n.tr("None"), nil)] + catalog.printMedia(for: stock).map { ($0.id, $0.name, NegativePrint(stock: stock, paper: $0.id)) }
    }
    private func isChosen(_ choice: NegativePrint?) -> Bool {
        showsStocks ? choice?.stock == model.print?.stock : choice?.paper == model.print?.paper
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("", selection: $showsStocks) {
                Text(L10n.tr("Paper")).tag(false)
                Text(L10n.tr("Stock")).tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().disabled(model.print == nil && !showsStocks)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible())], spacing: 12) {
                ForEach(Array(choices.enumerated()), id: \.element.id) { index, choice in
                    let chosen = isChosen(choice.print)
                    Button { model.print = choice.print } label: {
                        VStack(spacing: 4) {
                            Color.black.opacity(0.25).aspectRatio(3 / 2, contentMode: .fit)
                                .overlay {
                                    if let image = pictures[index] { Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fit) }
                                    else { ProgressView().controlSize(.small) }
                                }
                                .clipped()
                                .overlay { Rectangle().strokeBorder(chosen ? Theme.accent : .clear, lineWidth: 2) }
                            Text(choice.name).font(.system(size: 10)).foregroundStyle(chosen ? .primary : .secondary)
                                .lineLimit(2, reservesSpace: true).multilineTextAlignment(.center).frame(maxWidth: .infinity)
                        }.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).help(choice.name).accessibilityLabel(choice.name).accessibilityAddTraits(chosen ? .isSelected : [])
                }
            }
        }
        // Pictures follow the scan, its frame and the choice the grid doesn't show.
        .task(id: "\(model.printPreviewKey) \(showsStocks) \(showsStocks ? model.print?.paper ?? "" : stock)") {
            pictures = [:]
            guard let stream = model.printPreviews(choices.map(\.print)) else { return }
            for await (index, image) in stream { pictures[index] = image }
        }
        .onChange(of: model.print == nil) { _, none in if none { showsStocks = false } }
    }
}
