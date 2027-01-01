import Foundation
import LeafCore
import Observation
import SwiftUI

@MainActor
@Observable
final class LinkPopoverModel {
    let targetSelection: DocumentSelection
    let isEditingExistingLink: Bool
    let documentURL: URL?
    var text: String
    var destination: String

    var onSave: ((String, String) -> Void)?
    var onRemove: (() -> Void)?
    var onOpen: ((LinkNavigationTarget) -> Void)?
    var onCancel: (() -> Void)?

    init(
        targetSelection: DocumentSelection,
        isEditingExistingLink: Bool,
        text: String,
        destination: String,
        documentURL: URL? = nil
    ) {
        self.targetSelection = targetSelection
        self.isEditingExistingLink = isEditingExistingLink
        self.text = text
        self.destination = destination
        self.documentURL = documentURL
    }

    var resolvedTarget: LinkNavigationTarget? {
        LinkNavigationTarget.resolve(from: destination, relativeTo: documentURL)
    }

    var resolvedURL: URL? {
        resolvedTarget?.resolvedURL
    }

    var canOpen: Bool {
        resolvedTarget?.isNavigable ?? false
    }

    var canSave: Bool {
        !destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func save() {
        guard canSave else { return }
        onSave?(text, destination)
    }

    func remove() {
        onRemove?()
    }

    func openDestination() {
        guard let target = resolvedTarget, target.isNavigable else { return }
        onOpen?(target)
    }

    func cancel() {
        onCancel?()
    }
}

struct LinkPopoverView: View {
    @Bindable var model: LinkPopoverModel
    var appearanceStore: AppearanceSettingsStore = .shared
    @FocusState private var focusedField: Field?

    private var palette: LeafThemePalette {
        appearanceStore.palette
    }

    private enum Field {
        case text
        case destination
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "textformat")
                    .foregroundStyle(Color(nsColor: palette.secondaryText))
                    .frame(width: 14)
                TextField("Text", text: $model.text)
                    .textFieldStyle(.roundedBorder)
                    .focused($focusedField, equals: .text)
                    .onSubmit { model.save() }
            }

            HStack(spacing: 8) {
                Image(systemName: "link")
                    .foregroundStyle(Color(nsColor: palette.secondaryText))
                    .frame(width: 14)
                TextField("https://example.com", text: $model.destination)
                    .textFieldStyle(.roundedBorder)
                    .focused($focusedField, equals: .destination)
                    .onSubmit { model.save() }
            }

            HStack(spacing: 6) {
                if model.isEditingExistingLink {
                    Button(action: model.openDestination) {
                        Image(systemName: "arrow.up.right.square")
                    }
                    .buttonStyle(.borderless)
                    .help("Open Link")
                    .disabled(!model.canOpen)

                    Button(role: .destructive, action: model.remove) {
                        Image(systemName: "link.badge.minus")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove Link")
                }

                Spacer()

                Button(model.isEditingExistingLink ? "Save" : "Add") {
                    model.save()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canSave)
            }
            .padding(.top, 2)
        }
        .padding(12)
        .frame(width: 300)
        .tint(Color(nsColor: palette.accent))
        .onAppear {
            focusedField = model.text.isEmpty ? .text : .destination
        }
        .onExitCommand {
            model.cancel()
        }
    }
}
