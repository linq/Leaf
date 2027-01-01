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
            let converted = ClipboardHTMLConverter().convert(html)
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
}
