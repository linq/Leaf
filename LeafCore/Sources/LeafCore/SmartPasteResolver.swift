import Foundation

/// Resolves dual-format clipboard inputs (`plainText` and `html`) into structured Leaf Blocks
/// for smart paste in Rendered Mode.
///
/// Dedicated stages for code-editor snippets, mixed web code containers, and formula recovery
/// plug into this resolver cleanly so `EditorSession+Clipboard` remains focused on selection
/// splicing, undo transactions, and target routing.
internal struct SmartPasteResolver: Sendable {
    func resolveBlocks(
        plainText: String?,
        html: String?,
        parseMarkdown: (String) -> [StoredBlock]
    ) -> [StoredBlock] {
        let hasPlain = plainText.map { !$0.isEmpty } ?? false
        let hasHTML = html.map { !$0.isEmpty } ?? false

        if let html, hasHTML {
            let converter = ClipboardHTMLConverter()
            let rootNodes = converter.parseDOM(html)
            if let snippet = ClipboardCodeEditorDetector().detectStandaloneCode(plainText: plainText, rootNodes: rootNodes) {
                return [
                    StoredBlock(
                        block: Block(
                            id: BlockID(),
                            kind: .codeBlock(language: snippet.language),
                            runs: [InlineRun(text: snippet.code)],
                            isDirty: true
                        ),
                        rawMarkdown: nil,
                        separatorBefore: nil
                    )
                ]
            }

            let converted = converter.convert(rootNodes: rootNodes)
            if converted.hasSemanticFormatting && !converted.blocks.isEmpty {
                if let plainText, hasPlain {
                    return ClipboardFormulaRecovery().recoverMissingFormulas(
                        htmlBlocks: converted.blocks,
                        plainText: plainText,
                        parseMarkdown: parseMarkdown
                    )
                }
                return converted.blocks
            }
            // Non-semantic HTML (e.g. syntax-colored spans from code editors or plain wrapper divs):
            // prefer Markdown parsing of plainText when available.
            if let plainText, hasPlain {
                return parseMarkdown(plainText)
            }
            return converted.blocks
        }

        if let plainText, hasPlain {
            return parseMarkdown(plainText)
        }
        return []
    }

    /// Resolves raw text for pasting directly inside an existing `.codeBlock` or `.htmlBlock`,
    /// preferring `plainText` (normalized to `\n`) and recovering exact line boundaries, blank
    /// lines, and decoded entities when only HTML is present.
    func resolveLiteralBlockText(plainText: String?, html: String?) -> String {
        if let plainText, !plainText.isEmpty {
            return plainText
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
        }
        if let html, !html.isEmpty {
            let converter = ClipboardHTMLConverter()
            let rootNodes = converter.parseDOM(html)
            if let snippet = ClipboardCodeEditorDetector().detectStandaloneCode(plainText: nil, rootNodes: rootNodes) {
                return snippet.code
            }
            return converter.convert(rootNodes: rootNodes).plainText
        }
        return ""
    }
}
