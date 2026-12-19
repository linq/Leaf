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
    var onOpen: ((URL) -> Void)?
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

    var resolvedURL: URL? {
        Self.resolveURL(from: destination, relativeTo: documentURL)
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
        guard let url = resolvedURL else { return }
        onOpen?(url)
    }

    func cancel() {
        onCancel?()
    }

    static func resolveURL(from raw: String, relativeTo documentURL: URL? = nil) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else {
            return nil
        }

        // Local relative or absolute filesystem paths
        if trimmed.hasPrefix("/") {
            return URL(fileURLWithPath: trimmed).standardizedFileURL
        }
        if trimmed.hasPrefix("./") || trimmed.hasPrefix("../") {
            guard let baseDir = documentURL?.deletingLastPathComponent() else { return nil }
            return URL(fileURLWithPath: trimmed, relativeTo: baseDir).standardizedFileURL
        }

        // Explicit scheme (https://, mailto:, file://, etc.)
        if let url = URL(string: trimmed), let scheme = url.scheme, !scheme.isEmpty {
            return url
        }

        // Bare domain like `leaf.app` or `docs.example.com/guide`
        let hostPart = trimmed.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        let looksLikeDomain = hostPart.contains(".")
            && !hostPart.hasPrefix(".")
            && !hostPart.hasSuffix(".")
            && hostPart.split(separator: ".").allSatisfy { label in
                !label.isEmpty && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
            }
        if looksLikeDomain {
            return URL(string: "https://\(trimmed)")
        }

        // Fallback for sibling local files like `guide.md` when document has a URL
        if let baseDir = documentURL?.deletingLastPathComponent() {
            return URL(fileURLWithPath: trimmed, relativeTo: baseDir).standardizedFileURL
        }
        return nil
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
                    .disabled(model.resolvedURL == nil)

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
