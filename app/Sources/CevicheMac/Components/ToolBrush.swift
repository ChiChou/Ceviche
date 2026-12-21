import AppKit
import SwiftUI
import CevicheCore

/// One circular dab laid by `BrushCanvas`, in normalized preview coordinates (`x`, `y` in `0…1`) with radius as a
/// fraction of the preview's width.
typealias BrushDab = (x: Double, y: Double, radius: Double)

/// Shared painting overlay for full-window tools (Focus Stack, HDR Merge, Photo Stack, Night Sky).
/// Each drag lays dabs half a radius apart and commits once on drag end; cancelled drags and mode switches drop
/// uncommitted dabs instead of merging them into the next stroke.
struct BrushCanvas<Mode: Equatable>: View {
    let mode: Mode?
    /// The brush's width on screen in points, whatever the zoom, so a zoomed preview paints finer.
    let diameter: CGFloat
    /// Fill color for the live stroke (and any `existing` dabs shown beneath it).
    let fillColor: Color
    /// Optional already-committed dabs to keep visible beneath the live stroke (e.g. Night Sky's deghost photo strokes).
    var existing: [BrushDab] = []
    /// Committed dabs of one completed drag.
    let commit: ([BrushDab]) -> Void

    @State private var pending: [BrushDab] = []
    /// Where the stroke being drawn began; a drag starting elsewhere is a new stroke, so dabs a cancelled drag left
    /// behind are dropped rather than committed with it.
    @State private var strokeStart: CGPoint?
    @State private var pointer: CGPoint?

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            Canvas { context, size in
                guard mode != nil else { return }
                // One shape, so overlapping dabs don't darken where they meet.
                var path = Path()
                for dab in existing {
                    let r = dab.radius * size.width
                    path.addEllipse(in: CGRect(x: dab.x * size.width - r, y: dab.y * size.height - r, width: 2 * r, height: 2 * r))
                }
                for dab in pending {
                    let r = dab.radius * size.width
                    path.addEllipse(in: CGRect(x: dab.x * size.width - r, y: dab.y * size.height - r, width: 2 * r, height: 2 * r))
                }
                context.fill(path, with: .color(fillColor))
                if let pointer {
                    // A dark ring under a light one, so the outline shows on dark and bright areas alike.
                    let ring = Path(ellipseIn: CGRect(x: pointer.x - diameter / 2, y: pointer.y - diameter / 2, width: diameter, height: diameter))
                    context.stroke(ring, with: .color(.black.opacity(0.6)), lineWidth: 3)
                    context.stroke(ring, with: .color(.white.opacity(0.9)), lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in if case .active(let location) = phase { pointer = location } else { pointer = nil } }
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    pointer = value.location
                    if strokeStart != value.startLocation { strokeStart = value.startLocation; pending = [] }
                    let radius = Double(diameter / 2 / max(1, size.width))
                    let point: BrushDab = (x: Double(max(0, min(1, value.location.x / size.width))),
                                           y: Double(max(0, min(1, value.location.y / size.height))),
                                           radius: radius)
                    guard let last = pending.last else { pending.append(point); return }
                    let step = radius * size.width / 2
                    let distance = hypot((point.x - last.x) * size.width, (point.y - last.y) * size.height)
                    guard distance >= step else { return }
                    let count = Int((distance / step).rounded(.up))
                    for i in 1...count {
                        let t = Double(i) / Double(count)
                        pending.append((x: last.x + (point.x - last.x) * t, y: last.y + (point.y - last.y) * t, radius: radius))
                    }
                }
                .onEnded { _ in
                    let finished = pending
                    pending = []
                    strokeStart = nil
                    if !finished.isEmpty { commit(finished) }
                })
            .allowsHitTesting(mode != nil)
            // Putting the brush down or switching it cancels a drag without ending it; its dabs aren't a stroke.
            .onChange(of: mode) { pending = []; strokeStart = nil }
        }
    }
}

/// The brush's size: a slider and a number in a popover from the toolbar, and `[` and `]` while the window is open.
struct BrushSizeControl: View {
    @Binding var diameter: Double
    @State private var showing = false
    static let range: ClosedRange<Double> = 4...400
    var body: some View {
        Button { showing.toggle() } label: {
            HStack(spacing: 3) {
                Circle().strokeBorder(lineWidth: 1.2).frame(width: 11, height: 11)
                Text(verbatim: "\(Int(diameter.rounded()))").monospacedDigit()
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
            }
            .frame(height: 22).padding(.horizontal, 5).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L10n.tr("Brush size, in points on screen; [ and ] make it smaller and larger"))
        .accessibilityLabel(L10n.tr("Brush Size"))
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            HStack(spacing: 10) {
                Text(L10n.tr("Size"))
                FormSlider(value: Binding(get: { log(diameter) }, set: { diameter = Self.clamped(exp($0)).rounded() }), in: log(Self.range.lowerBound)...log(Self.range.upperBound))
                    .frame(width: 160)
                TextField(L10n.tr("Size"), value: Binding(get: { Int(diameter.rounded()) }, set: { diameter = Self.clamped(Double($0)) }), format: .number)
                    .textFieldStyle(.formField).labelsHidden().frame(width: 52).multilineTextAlignment(.trailing)
                Text(L10n.tr("pt")).foregroundStyle(.secondary)
            }.padding(12)
        }
    }
    static func clamped(_ value: Double) -> Double { min(range.upperBound, max(range.lowerBound, value)) }
    /// One press of `[` or `]`: about a fifth smaller or larger, and at least a point.
    static func stepped(_ value: Double, larger: Bool) -> Double {
        clamped(larger ? max(value + 1, (value * 1.2).rounded()) : min(value - 1, (value / 1.2).rounded()))
    }
}

typealias NightSkyBrushSize = BrushSizeControl

/// Undo and Redo icon buttons shared by painting tool toolbars.
struct ToolUndoRedoButtons: View {
    let canUndo: Bool
    let canRedo: Bool
    let undo: () -> Void
    let redo: () -> Void
    var undoHelp: String = L10n.tr("Undoes the last brush stroke or reset (⌘Z)")
    var body: some View {
        HStack(spacing: 2) {
            ToolIconButton(icon: "arrow.uturn.backward", label: L10n.tr("Undo"), action: undo).disabled(!canUndo)
                .help(undoHelp)
            ToolIconButton(icon: "arrow.uturn.forward", label: L10n.tr("Redo"), action: redo).disabled(!canRedo)
                .help(L10n.tr("Redoes what Undo took back (⇧⌘Z)"))
        }
    }
}

/// Highlights one layer's mask in `color` and dims the rest of the preview.
struct LayerMaskHighlight: View {
    let mask: CGImage
    let color: Color
    var body: some View {
        ZStack {
            Color.black.opacity(0.55)
                .mask(Image(decorative: mask, scale: 1).resizable().interpolation(.high).colorInvert().luminanceToAlpha())
            color.opacity(0.3)
                .mask(Image(decorative: mask, scale: 1).resizable().interpolation(.high).luminanceToAlpha())
        }.allowsHitTesting(false)
    }
}

/// Monitors `[` and `]` (plus optional tool-specific keys like layer ↑/↓/⌫) strictly for the hosting window, skipping
/// events when a text field is focused or modifier keys are held.
private struct BrushKeysModifier: ViewModifier {
    @Binding var diameter: Double
    let isActive: () -> Bool
    let extra: (NSEvent) -> Bool
    @State private var host = HostWindow()
    @State private var monitor: Any?

    func body(content: Content) -> some View {
        content
            .background(HostWindowReader(host: host))
            .onAppear { install() }
            .onDisappear { remove() }
    }

    private func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard host.owns(event), isActive() else { return event }
            if extra(event) { return nil }
            guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                  let key = event.charactersIgnoringModifiers,
                  key == "[" || key == "]",
                  !(event.window?.firstResponder is NSText) else { return event }
            diameter = BrushSizeControl.stepped(diameter, larger: key == "]")
            return nil
        }
    }

    private func remove() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

extension View {
    func brushSizeKeys(diameter: Binding<Double>,
                       isActive: @escaping () -> Bool = { true },
                       extra: @escaping (NSEvent) -> Bool = { _ in false }) -> some View {
        modifier(BrushKeysModifier(diameter: diameter, isActive: isActive, extra: extra))
    }
}
