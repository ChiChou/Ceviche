import SwiftUI
import AppKit
import CevicheCore

/// Balances the `NSCursor` stack across hover enter/exit and view disappearance.
private struct ResizeCursorModifier: ViewModifier {
    let cursor: NSCursor
    let enabled: Bool
    @Binding var hovering: Bool

    func body(content: Content) -> some View {
        content
            .onHover { inside in if enabled { setHovering(inside) } }
            .onChange(of: enabled) { _, on in if !on { setHovering(false) } }
            .onDisappear { setHovering(false) }
    }

    private func setHovering(_ inside: Bool) {
        guard inside != hovering else { return }
        hovering = inside
        if inside { cursor.push() } else { NSCursor.pop() }
    }
}

/// A thin vertical divider that widens the sidebar on its left (or right when `panelOnRight`) when dragged.
struct SidebarResizeHandle: View {
    @Binding var width: Double
    let range: ClosedRange<Double>
    var enabled = true
    /// What a double-click restores.
    var defaultWidth = CatalogModel.defaultSidebarWidth
    /// For a panel on the handle's right, which widens as the handle moves left.
    var panelOnRight = false
    @State private var start: Double?
    @State private var hovering = false

    var body: some View {
        // A real 5-point strip, so the grab area is not hidden under the AppKit-backed views beside it.
        Rectangle().fill(Theme.ink.opacity(enabled && (hovering || start != nil) ? 0.2 : 0.08)).frame(width: 1)
            .frame(width: enabled ? 5 : 1).background(Theme.panel).contentShape(Rectangle())
            .modifier(ResizeCursorModifier(cursor: .resizeLeftRight, enabled: enabled, hovering: $hovering))
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global).onChanged { value in
                guard enabled else { return }
                let origin = start ?? width
                start = origin
                width = min(range.upperBound, max(range.lowerBound, origin + (panelOnRight ? -1 : 1) * value.translation.width))
            }.onEnded { _ in start = nil })
            .onTapGesture(count: 2) { if enabled { width = defaultWidth } }
            .help(enabled ? L10n.tr("Drag to resize - double-click to reset") : "")
            .accessibilityHidden(true)
    }
}

/// A horizontal divider for a bottom filmstrip. Dragging moves only a line over the photo; the strip takes the new
/// height, and reflows its cells once, when the drag ends. Double-click restores the default height.
struct FilmstripResizeHandle: View {
    @Binding var height: Double
    var range = EditorModel.filmstripHeights
    /// What a double-click restores.
    var defaultHeight = EditorModel.defaultFilmstripHeight
    /// How far the pointer has moved up since the drag began.
    @State private var lift: CGFloat?
    @State private var hovering = false

    private func target(_ lift: CGFloat) -> Double {
        min(range.upperBound, max(range.lowerBound, height + Double(lift)))
    }

    var body: some View {
        // The strip's own background marks its edge; the line only shows where to grab it.
        Rectangle().fill(Theme.ink.opacity(hovering || lift != nil ? 0.2 : 0)).frame(height: 1)
            .frame(maxWidth: .infinity).frame(height: 5).background(Theme.panel).contentShape(Rectangle())
            .overlay(alignment: .top) {
                if let lift {
                    Rectangle().fill(Theme.accent).frame(height: 2)
                        .offset(y: CGFloat(height - target(lift))).allowsHitTesting(false)
                }
            }
            .modifier(ResizeCursorModifier(cursor: .resizeUpDown, enabled: true, hovering: $hovering))
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { lift = -$0.translation.height }
                .onEnded { height = target(-$0.translation.height); lift = nil })
            .onTapGesture(count: 2) { height = defaultHeight }
            .help(L10n.tr("Drag to resize the filmstrip - double-click to reset"))
            .accessibilityHidden(true)
    }
}
