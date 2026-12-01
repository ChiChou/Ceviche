import SwiftUI
import CevicheCore

/// The Darkroom tab: the camera's own rendering, or the photo on film after every other edit. The Film section's
/// stocks are small prints of the photo, made in the background as it opens, led by None, the camera's own rendering;
/// resting on one previews it full size, clicking puts it on the photo, on the medium it is made for. The steps a
/// picture on film goes through follow while a film is on: its exposure and development, the print or scan it is
/// finished on, and its texture. The Print step offers each medium as a print of the photo on the film as set, and
/// shows what the chosen one takes: an enlarger's exposure, filtration and head for a paper, the printer's lights for
/// a print film, the levels and grade of a scan. Choosing None keeps the film's settings for when a stock is chosen
/// again. Stock, paper and print film names are the manufacturers' and stay untranslated. ACES and Glow render but
/// are not shown yet.
struct FilmPanel: View {
    @ObservedObject var model: EditorModel
    @State private var hovered: String?
    private var film: FilmSimulation? { model.adjustments.film }
    private var printing: Bool { model.adjustments.rendering == .film }
    /// The photo's film is switched on but not in the catalog, so the stocks stay live to choose another.
    private var unknown: Bool { catalog.isAvailable && film.map { $0.enabled && $0.film == nil } == true }
    private let catalog = FilmCatalog.shared
    var body: some View {
        VStack(spacing: 0) {
            if !catalog.isAvailable { notice(L10n.tr("Film rendering is not in this build")) }
            if unknown, let film { notice(L10n.tr("Film “\(film.stock)” not available")) }
            filmSteps(film ?? FilmSimulation())
        }
        .padding(.top, 6)
        .disabled(!model.hasImage || model.busy || !catalog.isAvailable).opacity(model.hasImage ? 1 : 0.4)
        .onAppear { model.prewarmFilmPreviews(after: .zero); model.preparePaperPreviews(after: .zero) }
        .onChange(of: model.adjustments) { _, _ in
            model.prewarmFilmPreviews(after: .milliseconds(500)); model.preparePaperPreviews(after: .milliseconds(500))
        }
        .onDisappear { if hovered != nil { hovered = nil; model.showLookPreview(nil) } }
    }
    private func notice(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.system(size: 11)).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 24).padding(.vertical, 8)
    }
    @ViewBuilder private func filmSteps(_ film: FilmSimulation) -> some View {
        let stock = film.film, medium = film.output
        EditorSection(key: "Film.Stock", title: L10n.tr("Film"), icon: "film", open: true,
                      reset: { model.edit { a in FilmCatalog.shared.film(FilmSimulation.defaultStock).map { a.film = (a.film ?? FilmSimulation()).with(stock: $0); a.film?.amount = 100; a.aces = false } } }) {
            if printing { adjustment("Amount", \.amount, 0...100, unit: "%") }
            VStack(alignment: .leading, spacing: 2) {
                PreviewGroup { noFilmTile }
                group(L10n.tr("Negative"), .negative)
                group(L10n.tr("Slide"), .slide)
                group(L10n.tr("B&W"), .monochrome)
                group(L10n.tr("Cine"), .cine)
                group(L10n.tr("Creative"), .creative)
                group(L10n.tr("Instant"), .instant)
            }
            .padding(.top, printing ? 4 : 0)
        }
        if printing {
            EditorSection(key: "Film.Develop", title: L10n.tr("Develop", context: "film"), icon: "flask", open: true,
                          reset: { model.editFilm { let d = FilmSimulation(stock: $0.stock); $0.format = d.format; $0.light = d.light; $0.push = 0; $0.bleachBypass = 0; $0.expired = 0 } },
                          isEnabled: part(.develop)) {
                VStack(spacing: 7) {
                    row(L10n.tr("Format")) { picker(L10n.tr("Format"), \.format, FilmGauge.allCases, \.localizedTitle) }
                    row(L10n.tr("Light")) { picker(L10n.tr("Light"), \.light, SceneLight.allCases, \.localizedTitle) }
                    if let stock, stock.pushes.count > 1 {
                        row(L10n.tr("Push")) { picker(L10n.tr("Push"), \.push, stock.pushes, Self.stops) }
                    }
                    if let stock, !stock.isMonochrome, !stock.isPositive { adjustment("Bleach bypass", \.bleachBypass, 0...100, unit: "%") }
                    adjustment("Expired", \.expired, 0...30, unit: "yr")
                }
            }
            EditorSection(key: "Film.Print", title: L10n.tr("Print"), icon: "printer", open: true,
                          reset: { model.editFilm { let d = FilmSimulation(); $0.medium = nil; $0.style = d.style; $0.grade = d.grade; $0.printExposure = 0; $0.yellow = 0; $0.magenta = 0; $0.head = d.head; $0.preflash = 0; $0.dodge = 0; $0.burn = 0 } },
                          isEnabled: part(.print)) {
                if let stock, let medium {
                    VStack(alignment: .leading, spacing: 2) { media(stock, chosen: medium) }
                    VStack(spacing: 7) {
                        if medium.hasStyle { row(L10n.tr("Levels")) { picker(L10n.tr("Levels"), \.style, FilmScanStyle.allCases, \.localizedTitle) } }
                        if medium.hasGrade, film.style != .fixed { adjustment("Grade", \.grade, 0...5) }
                        if medium.hasExposure { adjustment("Exposure", \.printExposure, -3...3, unit: "EV") }
                        if medium.hasBalance {
                            adjustment("Y", \.yellow, -50...50, appearance: .complement(0.15))
                            adjustment("M", \.magenta, -50...50, appearance: .complement(0.83))
                            row(L10n.tr("Neutral")) { EyedropperButton(model: model, target: .printBalance) }
                        }
                        if medium.hasHead {
                            row(L10n.tr("Head")) { picker(L10n.tr("Head"), \.head, FilmHead.allCases, \.localizedTitle) }
                            adjustment("Preflash", \.preflash, 0...10, unit: "%")
                        }
                        if medium.hasDetail {
                            adjustment("Dodge", \.dodge, 0...100, unit: "%")
                            adjustment("Burn", \.burn, 0...100, unit: "%")
                        }
                    }
                    .padding(.top, 4)
                }
            }
            EditorSection(key: "Film.Texture", title: L10n.tr("Texture", context: "film"), icon: "aqi.medium", open: true,
                          reset: { model.editFilm { let d = FilmSimulation(); $0.grain = d.grain; $0.halation = d.halation; $0.couplers = d.couplers } },
                          isEnabled: part(.texture)) {
                VStack(spacing: 7) {
                    adjustment("Grain", \.grain, 0...200, unit: "%")
                    adjustment("Halation", \.halation, 0...200, unit: "%")
                    adjustment("Couplers", \.couplers, 0...200, unit: "%")
                }
            }
        }
    }
    /// "+1", "0", "−1": a development in stops.
    static func stops(_ value: Double) -> String {
        value == 0 ? "0" : (value > 0 ? "+" : "−") + abs(value).formatted(.number.precision(.fractionLength(0...1)).locale(L10n.locale))
    }
    private func group(_ title: String, _ kind: FilmProfile.Kind) -> some View {
        let films = catalog.films(kind)
        return Group {
            if !films.isEmpty { PreviewGroup(title: title) { ForEach(films) { stock in stockTile(stock) } } }
        }
    }
    /// No film: the camera's own rendering, the film's settings kept for when a stock is chosen again.
    private var noFilmTile: some View {
        PreviewTile(name: L10n.tr("None"), image: model.filmPreviews[EditorModel.noFilmPreviewID], chosen: !printing && !unknown,
                    choose: { model.edit { a in a = EditorModel.withoutFilm(a) } },
                    hover: { inside in hover(EditorModel.noFilmPreviewID, inside) { EditorModel.withoutFilm($0) } })
    }
    /// A small print of the photo on the stock, with its name; the maker and medium show in the tooltip.
    private func stockTile(_ stock: FilmProfile) -> some View {
        let settings = (film ?? FilmSimulation()).with(stock: stock)
        return PreviewTile(name: stock.name, image: model.filmPreviews[stock.id], chosen: film?.enabled == true && film?.stock == stock.id,
                           help: ([stock.maker.map { "\($0) \(stock.name)" } ?? stock.name] + [settings.output?.name].compactMap { $0 }).joined(separator: " · "),
                           choose: { model.edit { $0.film = settings; $0.aces = false } },
                           hover: { inside in hover(stock.id, inside) { var a = $0; a.film = settings; a.aces = false; return a } })
    }
    /// The media the film reaches by kind, each a print of the photo on the film as set.
    @ViewBuilder private func media(_ stock: FilmProfile, chosen: FilmMedium) -> some View {
        let kinds: [(String, FilmMedium.Kind)] = [(L10n.tr("Paper"), .paper), (L10n.tr("Print film"), .printFilm), (L10n.tr("Scan"), .scan), (L10n.tr("View", context: "film medium"), .view)]
        ForEach(kinds, id: \.0) { title, kind in
            let media = stock.media.filter { $0.kind == kind }
            if !media.isEmpty {
                PreviewGroup(title: title) {
                    ForEach(media) { medium in
                        let id = medium.id == stock.own ? nil : medium.id
                        PreviewTile(name: medium.name, image: model.paperPreviews[medium.id], chosen: medium.id == chosen.id,
                                    choose: { model.editFilm { $0.medium = id } },
                                    hover: { inside in hover("medium " + medium.id, inside) { var a = $0; a.film?.medium = id; return a } })
                    }
                }
            }
        }
    }
    /// Resting on a tile shows the photo with its choice, full size, until the pointer leaves it.
    private func hover(_ id: String, _ inside: Bool, _ choice: (Adjustments) -> Adjustments) {
        if inside {
            hovered = id; model.showLookPreview(choice(model.adjustments))
        } else if hovered == id {
            hovered = nil; model.showLookPreview(nil)
        }
    }
    /// A section's switch: off renders its settings at their defaults, keeping them for when it is switched back on.
    private func part(_ part: FilmSimulation.Part) -> Binding<Bool> {
        Binding(get: { !(film?.off.contains(part) ?? false) }, set: { on in model.editFilm { if on { $0.off.remove(part) } else { $0.off.insert(part) } } })
    }
    private func row(_ title: String, @ViewBuilder _ control: () -> some View) -> some View {
        HStack { Text(title).foregroundStyle(.secondary).lineLimit(1).fixedSize(); Spacer(minLength: 6); control() }.font(.system(size: 11))
    }
    private func picker<Value: Hashable>(_ title: String, _ key: WritableKeyPath<FilmSimulation, Value>, _ options: [Value], _ label: @escaping (Value) -> String) -> some View {
        PanelPicker(title: title, selection: Binding(get: { (film ?? FilmSimulation())[keyPath: key] }, set: { value in model.editFilm { $0[keyPath: key] = value } }),
                    options: options, label: label).controlSize(.small)
    }
    private func adjustment(_ title: String, _ key: WritableKeyPath<FilmSimulation, Double>, _ range: ClosedRange<Double>, unit: String = "", appearance: SliderAppearance? = nil) -> some View {
        FilmSlider(model: model, title: title, key: key, range: range, unit: unit, appearance: appearance)
    }
}

extension EditorModel {
    /// Edits the film settings, starting from the defaults when the photo has none.
    func editFilm(_ update: (inout FilmSimulation) -> Void) {
        edit { adjustments in
            var film = adjustments.film ?? FilmSimulation()
            update(&film)
            adjustments.film = film
        }
    }
}

/// A slider on one film setting; a drag is one undo step and double-clicking resets it.
struct FilmSlider: View {
    @ObservedObject var model: EditorModel
    let title: String
    let key: WritableKeyPath<FilmSimulation, Double>
    let range: ClosedRange<Double>
    var unit = ""
    var appearance: SliderAppearance?
    var body: some View {
        AdjustmentSlider(title: title, value: Binding(get: { (model.adjustments.film ?? FilmSimulation())[keyPath: key] }, set: { value in model.editFilm { $0[keyPath: key] = value } }),
                         range: range, unit: unit,
                         editing: { active in if active { model.beginGesture() } else { model.endGesture() } },
                         reset: { model.editFilm { $0[keyPath: key] = FilmSimulation()[keyPath: key] } }, appearance: appearance)
    }
}
