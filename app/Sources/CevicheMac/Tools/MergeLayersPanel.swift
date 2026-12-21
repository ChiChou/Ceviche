import AppKit
import SwiftUI
import CevicheCore

/// One layer row shown in `MergeLayersPanel` (Focus Stack or HDR Merge).
struct MergeLayerItem: Identifiable {
    let index: Int
    var id: Int { index }
    let filename: String
    let thumbnail: CGImage?
    let subtitle: String?
    let share: Double
    let isBase: Bool
    let isPainted: Bool
    let color: Color
}

/// Shared right-hand Layers sidebar for Focus Stack and HDR Merge: shows each included frame's color bar, thumbnail,
/// share percentage, painted badge, and Leave Out action, with ↑/↓/⌫ keyboard support.
struct MergeLayersPanel: View {
    let items: [MergeLayerItem]
    @Binding var selectedLayer: Int?
    let hasStrokes: Bool
    let dimThreshold: Double
    let leaveOutHelp: String
    let leaveOutMenuTitle: String
    let canLeaveOut: (Int) -> Bool
    let leaveOut: (Int) -> Void
    let resetAll: () -> Void

    @State private var hoveredLayer: Int?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L10n.tr("Layers")).font(.headline)
                Spacer()
                Menu {
                    Button(L10n.tr("Reset All Layers"), action: resetAll).disabled(!hasStrokes)
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            }.padding(.horizontal, 12).frame(height: 36)
            Rule()
            ScrollViewReader { reader in
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(items) { item in row(item).id(item.index) }
                    }.padding(8)
                }
                .onChange(of: selectedLayer) { _, layer in
                    if let layer { withAnimation(.easeOut(duration: 0.15)) { reader.scrollTo(layer) } }
                }
            }
        }
        .frame(width: 260).background(Theme.statusBar)
        .overlay(alignment: .leading) { Rule(.vertical) }
    }

    private func row(_ item: MergeLayerItem) -> some View {
        let selected = selectedLayer == item.index
        return HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: Theme.Radius.tag).fill(item.color).frame(width: 4, height: 38)
            Group {
                if let thumbnail = item.thumbnail { Image(decorative: thumbnail, scale: 1).resizable().scaledToFill() } else { Color.black }
            }
            .frame(width: 56, height: 38).clipped()
            VStack(alignment: .leading, spacing: 2) {
                Text(item.filename).font(.system(size: 11, weight: .medium)).lineLimit(1).truncationMode(.middle)
                HStack(spacing: 4) {
                    if let subtitle = item.subtitle { Text(subtitle).monospacedDigit() }
                    Text(L10n.tr("\(Int((item.share * 100).rounded()))%")).monospacedDigit()
                    if item.isBase { Text(L10n.tr("- Base")) }
                    if item.isPainted { Image(systemName: "paintbrush.pointed.fill").help(L10n.tr("Painted with the layer brushes")) }
                }.font(.system(size: 10)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if selected || hoveredLayer == item.index {
                Button { leaveOut(item.index) } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless).disabled(!canLeaveOut(item.index))
                    .help(leaveOutHelp)
            }
        }
        .padding(5)
        .onHover { hoveredLayer = $0 ? item.index : (hoveredLayer == item.index ? nil : hoveredLayer) }
        .contextMenu {
            Button(leaveOutMenuTitle) { leaveOut(item.index) }.disabled(!canLeaveOut(item.index))
        }
        .background(selected ? Theme.accent.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control).strokeBorder(selected ? Theme.accent : .clear, lineWidth: 1.5))
        .opacity(item.share > dimThreshold || item.isPainted || selected ? 1 : 0.55)
        .contentShape(Rectangle())
        .onTapGesture { selectedLayer = selected ? nil : item.index }
        .help(L10n.tr("Highlight the areas the result takes from \(item.filename)"))
    }

    /// Selects the next remaining layer before toggling `index` out.
    static func leaveOut(_ index: Int, from indices: [Int], selectedLayer: inout Int?, toggle: (Int) -> Void) {
        if selectedLayer == index, let position = indices.firstIndex(of: index) {
            let rest = indices.filter { $0 != index }
            selectedLayer = rest.isEmpty ? nil : rest[min(position, rest.count - 1)]
        }
        toggle(index)
    }

    /// ↑ and ↓ move layer selection; ⌫ leaves the selected layer out (skipped when a text field is focused).
    static func handleKey(_ event: NSEvent, indices: [Int], selectedLayer: inout Int?, leaveOut: (Int) -> Void) -> Bool {
        guard !indices.isEmpty,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              !(event.window?.firstResponder is NSText) else { return false }
        switch event.keyCode {
        case 125, 126:
            let position = selectedLayer.flatMap { indices.firstIndex(of: $0) }
            let next = switch (position, event.keyCode == 125) {
            case (nil, true): 0
            case (nil, false): indices.count - 1
            case (let p?, true): min(indices.count - 1, p + 1)
            case (let p?, false): max(0, p - 1)
            }
            selectedLayer = indices[next]
            return true
        case 51, 117:
            guard let layer = selectedLayer else { return false }
            leaveOut(layer)
            return true
        default: return false
        }
    }
}
