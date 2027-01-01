import Foundation

extension EditorSession {
    /// Whether this Document currently has a YAML Front Matter block.
    public var hasFrontMatter: Bool {
        frontMatterStorage != nil
    }

    /// Structured snapshot of this Document's YAML Front Matter, or `nil` when absent.
    public var frontMatter: FrontMatterDocument? {
        frontMatterStorage?.documentSnapshot
    }

    /// Top-level YAML Front Matter properties in original document order.
    public var frontMatterProperties: [FrontMatterProperty] {
        frontMatterStorage?.entries.map(\.property) ?? []
    }

    /// Exact raw YAML string inside the `---` delimiters, or `nil` when the Document has no Front Matter.
    public var frontMatterRawYAML: String? {
        frontMatterStorage?.rawYAML
    }

    /// Sets an existing Front Matter property's value or adds a new property at the end of Front Matter.
    /// Creates a new `---` Front Matter block at the top of the Document if none exists yet.
    @discardableResult
    public func setFrontMatterProperty(key: String, value: FrontMatterValue) -> Bool {
        guard mode == .rendered, !isComposing else { return false }
        return recordUndoMutation {
            if var storage = frontMatterStorage {
                guard FrontMatterRewriter.setProperty(in: &storage, key: key, value: value) else {
                    return false
                }
                frontMatterStorage = storage
                hasFrontMatterChanges = true
                return true
            }

            absorbLeadingBOMIfNeeded()
            guard let created = FrontMatterRewriter.createStorage(
                key: key,
                value: value,
                lineEnding: lineEnding,
                bodyHasContent: documentBodyHasContent
            ) else {
                return false
            }
            frontMatterStorage = created
            hasFrontMatterChanges = true
            return true
        }
    }

    /// Appends an item to a list property (smoothly promoting single-value `tags`/`aliases` or text properties to a list).
    @discardableResult
    public func appendFrontMatterListItem(_ item: String, forKey key: String) -> Bool {
        guard mode == .rendered, !isComposing else { return false }
        let trimmedItem = item.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedItem.isEmpty else { return false }

        if let existing = frontMatterStorage?.entries.first(where: { $0.key == key }) {
            switch existing.value {
            case .list(var items):
                items.append(trimmedItem)
                return setFrontMatterProperty(key: key, value: .list(items))
            case .text(let current):
                let trimmedCurrent = current.trimmingCharacters(in: .whitespacesAndNewlines)
                let updated = trimmedCurrent.isEmpty ? [trimmedItem] : [trimmedCurrent, trimmedItem]
                return setFrontMatterProperty(key: key, value: .list(updated))
            default:
                return false
            }
        }
        return setFrontMatterProperty(key: key, value: .list([trimmedItem]))
    }

    /// Removes a single item at `index` from a list property.
    @discardableResult
    public func removeFrontMatterListItem(at index: Int, forKey key: String) -> Bool {
        guard mode == .rendered, !isComposing else { return false }
        guard let existing = frontMatterStorage?.entries.first(where: { $0.key == key }),
              case .list(var items) = existing.value,
              index >= 0 && index < items.count else {
            return false
        }
        items.remove(at: index)
        return setFrontMatterProperty(key: key, value: .list(items))
    }

    /// Renames a Front Matter property in place, modifying only its key token on its opening line.
    @discardableResult
    public func renameFrontMatterProperty(from oldKey: String, to newKey: String) -> Bool {
        guard mode == .rendered, !isComposing else { return false }
        guard frontMatterStorage != nil else { return false }
        return recordUndoMutation {
            guard var storage = frontMatterStorage else { return false }
            guard FrontMatterRewriter.renameProperty(in: &storage, from: oldKey, to: newKey) else {
                return false
            }
            frontMatterStorage = storage
            hasFrontMatterChanges = true
            return true
        }
    }

    /// Converts a non-complex Front Matter property to another controlled type and rewrites only its line range.
    /// Built-in list-compatible keys (`tags`, `aliases`) always remain lists and reject non-list conversions.
    @discardableResult
    public func convertFrontMatterPropertyType(
        key: String,
        to kind: FrontMatterValueKind
    ) -> Bool {
        guard mode == .rendered, !isComposing else { return false }
        if FrontMatterParser.isListCompatibleKey(key) && kind != .list {
            return false
        }
        guard let existing = frontMatterStorage?.entries.first(where: { $0.key == key }),
              let converted = FrontMatterRewriter.convertValue(existing.value, to: kind) else {
            return false
        }
        guard converted != existing.value else { return false }
        return setFrontMatterProperty(key: key, value: converted)
    }

    /// Removes a Front Matter property. Removing the final property also removes the `---` delimiters
    /// and any blank-line separator that immediately followed them.
    @discardableResult
    public func removeFrontMatterProperty(key: String) -> Bool {
        guard mode == .rendered, !isComposing else { return false }
        guard frontMatterStorage != nil else { return false }
        return recordUndoMutation {
            guard var storage = frontMatterStorage else { return false }
            let outcome = FrontMatterRewriter.removeProperty(from: &storage, key: key)
            guard outcome.removed else { return false }
            if outcome.isEmptyAfterRemoval {
                frontMatterStorage = nil
            } else {
                frontMatterStorage = storage
            }
            hasFrontMatterChanges = true
            return true
        }
    }

    /// Replaces the entire raw YAML content inside Front Matter (used by the inline YAML source editor).
    /// Passing whitespace-only text cleanly removes the Front Matter block and its `---` delimiters.
    /// Returns `true` when the YAML is valid (including no-op unchanged text, which does not dirty the Document).
    @discardableResult
    public func replaceFrontMatterRawYAML(_ rawYAML: String) -> Bool {
        guard mode == .rendered, !isComposing else { return false }
        return recordUndoMutation {
            let outcome = FrontMatterRewriter.replaceRawYAML(
                in: frontMatterStorage,
                with: rawYAML,
                defaultLineEnding: lineEnding,
                bodyHasContent: documentBodyHasContent
            )
            guard outcome.success else { return false }
            guard outcome.didChange else { return true }
            if frontMatterStorage == nil && outcome.updated != nil {
                absorbLeadingBOMIfNeeded()
            }
            frontMatterStorage = outcome.updated
            hasFrontMatterChanges = true
            return true
        }
    }

    // MARK: - Internal Helpers

    internal var documentBodyHasContent: Bool {
        if storedBlocks.count > 1 { return true }
        if let first = storedBlocks.first {
            if first.block.kind != .paragraph || !first.block.plainText.isEmpty {
                return true
            }
            if let sep = first.separatorBefore, !sep.isEmpty {
                return true
            }
            if let raw = first.rawMarkdown, !raw.isEmpty {
                return true
            }
        }
        return !trailingTrivia.isEmpty || !referenceLinkDefinitions.isEmpty
    }

    private func absorbLeadingBOMIfNeeded() {
        guard documentLeadingBOM.isEmpty,
              let first = storedBlocks.first else {
            return
        }
        if let sep = first.separatorBefore, sep.hasPrefix("\u{FEFF}") {
            documentLeadingBOM = "\u{FEFF}"
            storedBlocks[0].separatorBefore = String(sep.dropFirst())
        } else if let raw = first.rawMarkdown, raw.hasPrefix("\u{FEFF}") {
            documentLeadingBOM = "\u{FEFF}"
            storedBlocks[0].rawMarkdown = String(raw.dropFirst())
            if let firstRun = storedBlocks[0].block.runs.first, firstRun.text.hasPrefix("\u{FEFF}") {
                storedBlocks[0].block.runs[0].text = String(firstRun.text.dropFirst())
            }
        }
    }
}
