import Foundation
import LeafCore
import Observation
import SwiftUI

@MainActor
@Observable
final class ImagePropertiesPopoverModel {
    let blockID: BlockID
    private let title: String?
    var altText: String
    var source: String
    var scale: Double

    var onSave: ((ImageData) -> Void)?
    var onDelete: (() -> Void)?
    var onCancel: (() -> Void)?

    init(blockID: BlockID, imageData: ImageData) {
        self.blockID = blockID
        self.title = imageData.title
        self.altText = imageData.altText
        self.source = imageData.source
        self.scale = imageData.scale
    }

    var scalePercentLabel: String {
        ImageData.scalePercentLabel(for: scale)
    }

    func save() {
        let updated = ImageData(
            source: source.trimmingCharacters(in: .whitespacesAndNewlines),
            altText: altText,
            title: title,
            scale: scale
        )
        onSave?(updated)
    }

    func deleteImage() {
        onDelete?()
    }

    func cancel() {
        onCancel?()
    }
}

struct ImagePropertiesPopoverView: View {
    @Bindable var model: ImagePropertiesPopoverModel
    var appearanceStore: AppearanceSettingsStore = .shared
    @FocusState private var focusedField: Field?

    private var palette: LeafThemePalette {
        appearanceStore.palette
    }

    private enum Field {
        case alt
        case source
    }

    var body: some View {
        VStack(spacing: 9) {
            let secondary = Color(nsColor: palette.secondaryText)
            let accent = Color(nsColor: palette.accent)
            HStack(spacing: 8) {
                Image(systemName: "text.below.photo")
                    .foregroundStyle(secondary)
                    .frame(width: 15)
                TextField("Alt text", text: $model.altText)
                    .textFieldStyle(.roundedBorder)
                    .focused($focusedField, equals: .alt)
                    .onSubmit { model.save() }
            }

            HStack(spacing: 8) {
                Image(systemName: "photo")
                    .foregroundStyle(secondary)
                    .frame(width: 15)
                TextField("assets/image.png or https://…", text: $model.source)
                    .textFieldStyle(.roundedBorder)
                    .focused($focusedField, equals: .source)
                    .onSubmit { model.save() }
            }

            HStack(spacing: 6) {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .foregroundStyle(secondary)
                    .frame(width: 15)

                ForEach(ImageData.scalePresets, id: \.self) { preset in
                    let isSelected = ImageData.matchesPreset(model.scale, preset: preset)
                    Button(ImageData.scalePercentLabel(for: preset)) {
                        model.scale = preset
                    }
                    .buttonStyle(.bordered)
                    .tint(isSelected ? accent : nil)
                    .controlSize(.small)
                }

                Spacer(minLength: 4)

                Text(model.scalePercentLabel)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(secondary)
            }

            HStack(spacing: 6) {
                Button(role: .destructive, action: model.deleteImage) {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("Delete Image")

                Spacer()

                Button("Save") {
                    model.save()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 2)
        }
        .padding(12)
        .frame(width: 320)
        .tint(Color(nsColor: palette.accent))
        .onAppear {
            focusedField = model.source.isEmpty ? .source : .alt
        }
        .onExitCommand {
            model.cancel()
        }
    }
}
