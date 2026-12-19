import AppKit
import SwiftUI
import CevicheCore

/// Collect every decision before starting the import. Keep one sheet up as the comparison advances.
struct DuplicatePhotoSheet: View {
    typealias Choices = [String: CatalogDuplicateChoice]
    let plan: CatalogImportPlan
    let store: CatalogStore
    let finish: (Choices?) -> Void

    @State private var index = 0
    @State private var choices: Choices = [:]
    @State private var remaining = false
    private var conflict: CatalogImportPlan.Conflict { plan.conflicts[index] }

    static func resolve(_ plan: CatalogImportPlan, store: CatalogStore) async -> Choices? {
        guard !plan.conflicts.isEmpty else { return [:] }
        guard let parent = NSApp.keyWindow ?? NSApp.mainWindow else { return nil }
        return await withCheckedContinuation { continuation in
            let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
            var result: Choices?
            let view = DuplicatePhotoSheet(plan: plan, store: store) { [weak window] choices in
                guard let window, let parent = window.sheetParent else { return }
                result = choices
                parent.endSheet(window)
            }
            let controller = NSHostingController(rootView: view)
            window.contentViewController = controller
            window.setContentSize(controller.view.fittingSize)
            parent.beginSheet(window) { _ in continuation.resume(returning: result) }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(verbatim: conflict.filename)
                    .font(.title3.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(L10n.tr("\(index + 1) of \(plan.conflicts.count)"))
                    .monospacedDigit().foregroundStyle(.secondary).fixedSize()
            }
            .frame(height: 54)
            .padding(.horizontal, 20)

            HStack(spacing: 12) {
                comparison(incoming: false)
                comparison(incoming: true)
            }
            .id(conflict.id)
            .padding(.horizontal, 20)

            Divider()
            HStack(spacing: 8) {
                if index + 1 < plan.conflicts.count {
                    Toggle(L10n.tr("Apply to All"), isOn: $remaining)
                        .toggleStyle(.checkbox).fixedSize()
                }
                Spacer()
                action(.keep, L10n.tr("Skip")).keyboardShortcut(.defaultAction)
                Button { finish(nil) } label: { Text(L10n.tr("Stop")).frame(minWidth: 62) }
                    .buttonStyle(.secondaryAction).keyboardShortcut(.cancelAction)
                action(.replace, L10n.tr("Replace"))
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
        .frame(width: 812)
        .background(Theme.panel)
        .themed()
    }

    private func comparison(incoming: Bool) -> some View {
        VStack(spacing: 0) {
            ComparisonImage(plan: plan, store: store, conflict: conflict, incoming: incoming)
            HStack(spacing: 8) {
                Text(incoming ? L10n.tr("Incoming") : L10n.tr("Current")).font(.headline).fixedSize()
                if conflict.current != conflict.filename {
                    Text(verbatim: incoming ? conflict.filename : conflict.current)
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
            }.frame(height: 42)
        }.frame(maxWidth: .infinity)
    }

    private func action(_ choice: CatalogDuplicateChoice, _ title: String) -> some View {
        Button {
            choices[conflict.id] = choice
            if remaining {
                for item in plan.conflicts.dropFirst(index + 1) { choices[item.id] = choice }
            }
            if remaining || index + 1 == plan.conflicts.count { finish(choices) }
            else { index += 1 }
        } label: {
            Text(title).frame(minWidth: 62)
        }
        .buttonStyle(choice == .keep ? ActionButtonStyle.primaryAction : .secondaryAction)
    }
}

private struct ComparisonImage: View {
    let plan: CatalogImportPlan
    let store: CatalogStore
    let conflict: CatalogImportPlan.Conflict
    let incoming: Bool
    @State private var image: NSImage?
    @State private var unavailable = false

    var body: some View {
        Theme.imageSurround
            .frame(height: 254)
            .overlay {
                if let image { Image(nsImage: image).resizable().scaledToFit() }
                else if unavailable {
                    Label(L10n.tr("Preview unavailable"), systemImage: "photo").foregroundStyle(.secondary)
                } else { ProgressView().controlSize(.small) }
            }
            .clipped()
            .task {
                let data = try? await plan.preview(for: conflict, incoming: incoming, store: store)
                guard !Task.isCancelled else { return }
                image = data.flatMap(NSImage.init(data:))
                unavailable = image == nil
            }
    }
}
