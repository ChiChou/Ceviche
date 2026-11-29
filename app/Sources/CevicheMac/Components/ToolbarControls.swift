import SwiftUI
import CevicheCore

// The parts a tool's options bar (`ToolOptionsBar`) is built from, so every tool's row looks and behaves alike:
// FormSegments for a choice, a form checkbox for an option, ToolIconButton for an action or a mode, and
// ToolbarDivider between groups.

/// A toolbar icon, lit while its mode is on, with an optional small badge such as + or − in its corner.
struct ToolIconButton: View {
    let icon: String
    var badge: String? = nil
    let label: String
    var on = false
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 13))
                .overlay(alignment: .bottomTrailing) {
                    if let badge {
                        Image(systemName: badge).font(.system(size: 7, weight: .black)).padding(1.5)
                            .background(Circle().fill(on ? Theme.accent : Theme.statusBar)).offset(x: 5, y: 4)
                    }
                }
                .frame(width: 28, height: 22)
                .foregroundStyle(on ? Theme.onAccent : Color.primary)
                .background(on ? Theme.accent : Theme.ink.opacity(hovering && isEnabled ? 0.08 : 0), in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).opacity(isEnabled ? 1 : 0.35)
        .onHover { hovering = $0 }
        .accessibilityLabel(label).accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// The thin line between groups of a tool's options.
struct ToolbarDivider: View {
    var body: some View { Rule(.vertical).frame(height: 16) }
}
