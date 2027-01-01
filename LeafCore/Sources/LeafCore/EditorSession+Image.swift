import Foundation

extension EditorSession {
    // MARK: - Image Heavy Block Operations

    @discardableResult
    public func insertImage(
        source: String,
        altText: String = "",
        title: String? = nil,
        scale: Double = 1.0,
        after blockID: BlockID? = nil
    ) -> BlockID {
        recordUndoMutation {
            insertImageUnrecorded(source: source, altText: altText, title: title, scale: scale, after: blockID)
        }
    }

    private func insertImageUnrecorded(
        source: String,
        altText: String = "",
        title: String? = nil,
        scale: Double = 1.0,
        after blockID: BlockID? = nil
    ) -> BlockID {
        let imageData = ImageData(
            source: source.trimmingCharacters(in: .whitespacesAndNewlines),
            altText: altText,
            title: title,
            scale: scale
        )
        pendingTypingStyle = nil
        activeTableCellSelection = nil

        let targetIndex: Int?
        if let blockID {
            targetIndex = blockIndex(for: blockID)
        } else if let selectedID = selection?.focus.blockID {
            targetIndex = blockIndex(for: selectedID)
        } else {
            targetIndex = storedBlocks.isEmpty ? nil : storedBlocks.count - 1
        }

        let createdBlockID: BlockID
        if let idx = targetIndex,
           storedBlocks[idx].block.kind == .paragraph,
           storedBlocks[idx].block.plainText.isEmpty {
            let oldKind = storedBlocks[idx].block.kind
            storedBlocks[idx].markDirty(kind: .image(imageData), runs: [InlineRun(text: "")])
            resetBoundarySeparatorsIfNeeded(at: idx, oldKind: oldKind, newKind: .image(imageData))
            createdBlockID = storedBlocks[idx].block.id
        } else {
            let newBlock = StoredBlock(
                block: Block(kind: .image(imageData), runs: [InlineRun(text: "")], isDirty: true),
                rawMarkdown: nil,
                separatorBefore: nil
            )
            let insertionIndex = targetIndex.map { $0 + 1 } ?? storedBlocks.count
            storedBlocks.insert(newBlock, at: insertionIndex)
            if insertionIndex + 1 < storedBlocks.count {
                storedBlocks[insertionIndex + 1].separatorBefore = nil
            }
            createdBlockID = newBlock.block.id
        }

        hasStructuralChanges = true
        syncFlowSegmentIDs()
        let caret = DocumentPosition(blockID: createdBlockID, utf16Offset: 0)
        self.selection = .collapsed(at: caret)
        return createdBlockID
    }

    @discardableResult
    public func insertPastedImage(
        data: Data,
        suggestedFilename: String = "screenshot.png",
        altText: String = "",
        after blockID: BlockID? = nil
    ) throws -> BlockID {
        let relativePath = try assetStore.storeAsset(
            data: data,
            suggestedFilename: suggestedFilename,
            relativeTo: documentURL
        )
        return insertImage(source: relativePath, altText: altText, after: blockID)
    }

    @discardableResult
    public func insertDroppedImage(
        fileURL: URL,
        altText: String = "",
        after blockID: BlockID? = nil
    ) throws -> BlockID {
        let effectiveRoot = workspaceURL ?? documentURL?.deletingLastPathComponent()
        if let root = effectiveRoot, Self.isFileURL(fileURL, insideDirectory: root) {
            let baseDirectory = documentURL?.deletingLastPathComponent() ?? root
            let relativePath = Self.relativePath(fromDirectory: baseDirectory, toFile: fileURL)
            return insertImage(source: relativePath, altText: altText, after: blockID)
        }

        let payload = try assetStore.readExternalFile(at: fileURL)
        let suggestedName = fileURL.lastPathComponent.isEmpty ? "image.png" : fileURL.lastPathComponent
        let relativePath = try assetStore.storeAsset(
            data: payload,
            suggestedFilename: suggestedName,
            relativeTo: documentURL
        )
        return insertImage(source: relativePath, altText: altText, after: blockID)
    }

    @discardableResult
    public func updateImage(
        at blockID: BlockID,
        altText: String? = nil,
        source: String? = nil,
        title: String?? = nil,
        scale: Double? = nil
    ) -> Bool {
        recordUndoMutation {
            updateImageUnrecorded(at: blockID, altText: altText, source: source, title: title, scale: scale)
        }
    }

    private func updateImageUnrecorded(
        at blockID: BlockID,
        altText: String? = nil,
        source: String? = nil,
        title: String?? = nil,
        scale: Double? = nil
    ) -> Bool {
        guard let index = blockIndex(for: blockID),
              case .image(var imageData) = storedBlocks[index].block.kind else {
            return false
        }

        var markdownChanged = false
        if let altText, altText != imageData.altText {
            imageData.altText = altText
            markdownChanged = true
        }
        if let source {
            let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed != imageData.source {
                imageData.source = trimmed
                markdownChanged = true
            }
        }
        if let title, title != imageData.title {
            imageData.title = title
            markdownChanged = true
        }

        var scaleChanged = false
        if let scale {
            let clamped = ImageData.clampedScale(scale)
            if abs(clamped - imageData.scale) > 0.0001 {
                imageData.scale = clamped
                scaleChanged = true
            }
        }

        if markdownChanged {
            storedBlocks[index].markDirty(kind: .image(imageData))
        } else if scaleChanged {
            storedBlocks[index].block.kind = .image(imageData)
        }
        return true
    }

    // MARK: - Local Image Reference Inspection

    /// Returns deduplicated, normalized local relative image paths currently referenced by this
    /// EditorSession (reflecting live unsaved edits in both Rendered Mode and Source Mode).
    public func localImageRelativePaths() -> [String] {
        MarkdownImageReferenceExtractor.extractLocalRelativePaths(from: sourceText)
    }

    // MARK: - Path Resolution Helpers

    internal static func isFileURL(_ fileURL: URL, insideDirectory directoryURL: URL) -> Bool {
        let fileComponents = canonicalPathComponents(for: fileURL)
        let dirComponents = canonicalPathComponents(for: directoryURL)
        guard !dirComponents.isEmpty, fileComponents.count > dirComponents.count else {
            return false
        }
        return Array(fileComponents.prefix(dirComponents.count)) == dirComponents
    }

    internal static func relativePath(fromDirectory baseDirectory: URL, toFile fileURL: URL) -> String {
        let baseComponents = canonicalPathComponents(for: baseDirectory)
        let targetComponents = canonicalPathComponents(for: fileURL)

        var commonCount = 0
        let limit = min(baseComponents.count, targetComponents.count)
        while commonCount < limit && baseComponents[commonCount] == targetComponents[commonCount] {
            commonCount += 1
        }

        let upwardSteps = Array(repeating: "..", count: max(0, baseComponents.count - commonCount))
        let downwardSteps = Array(targetComponents.dropFirst(commonCount))
        let combined = upwardSteps + downwardSteps
        return combined.joined(separator: "/")
    }

    private static func canonicalPathComponents(for url: URL) -> [String] {
        url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
    }
}
