import SwiftUI

/// Choices shown as small pictures of the photo, two to a row, under a heading when there are kinds to tell apart:
/// the Darkroom's stocks and print media, Convert Negative's papers and stocks.
struct PreviewGroup<Content: View>: View {
    var title: String?
    @ViewBuilder let content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title {
                Text(title).textCase(.uppercase).font(.system(size: 9, weight: .semibold)).tracking(1).foregroundStyle(.tertiary)
                    .padding(.top, 8).padding(.bottom, 5)
            }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], alignment: .leading, spacing: 8, content: content)
        }
    }
}

/// One choice in a `PreviewGroup`: the photo as the choice would make it, with its name; ringed when it is the one
/// chosen, outlined faintly under the pointer. The picture stays blank until it is made.
struct PreviewTile: View {
    let name: String
    let image: CGImage?
    let chosen: Bool
    /// The tooltip, when it says more than the name.
    var help: String?
    let choose: () -> Void
    /// The pointer entering (true) or leaving the tile, for a full-size preview while it rests there.
    var hover: ((Bool) -> Void)?
    @State private var hovered = false
    var body: some View {
        Button(action: choose) {
            VStack(alignment: .leading, spacing: 3) {
                Theme.ink.opacity(0.06)
                    .aspectRatio(1.5, contentMode: .fit)
                    .overlay { if let image { Image(decorative: image, scale: 2).resizable().scaledToFill() } }
                    .clipped()
                    .selectionRing(chosen ? Theme.accent : hovered ? Theme.ink.opacity(0.35) : nil)
                Text(name).font(.system(size: 10, weight: chosen ? .semibold : .regular)).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(chosen ? .primary : .secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help ?? name)
        .onHover { inside in hovered = inside; hover?(inside) }
        .accessibilityLabel(name).accessibilityAddTraits(chosen ? .isSelected : [])
    }
}
