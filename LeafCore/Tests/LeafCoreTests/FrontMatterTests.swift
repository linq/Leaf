import Foundation
import Testing
@testable import LeafCore

@Suite("YAML Front Matter Parsing, Minimal Line Rewriting, and EditorSession Integration")
struct FrontMatterTests {
    @Test("parses leading YAML Front Matter with optional UTF-8 BOM without polluting body Blocks or Outline")
    func parsesLeadingFrontMatterWithOptionalBOM() {
        let source = "\u{FEFF}---\n"
            + "title: 'Leaf Architecture'\n"
            + "count: 42\n"
            + "draft: false\n"
            + "date: 2026-04-12\n"
            + "updated: 2026-04-12T09:30:00+08:00\n"
            + "tags: swift\n"
            + "aliases: \"Main Doc\"\n"
            + "items:\n"
            + "  - alpha\n"
            + "  - beta\n"
            + "nested:\n"
            + "  owner: linq\n"
            + "  flags: [a, b]\n"
            + "summary: |\n"
            + "  First line\n"
            + "  Second line\n"
            + "---\n\n"
            + "# Real Heading\n\n"
            + "Body paragraph.\n"

        let session = EditorSession()
        session.load(markdown: source)

        #expect(session.hasFrontMatter)
        #expect(session.blocks.count == 2)
        #expect(session.blocks[0].kind == .heading(level: 1))
        #expect(session.blocks[0].plainText == "Real Heading")
        #expect(session.blocks[1].kind == .paragraph)
        #expect(session.blocks[1].plainText == "Body paragraph.")
        #expect(session.outline.items.map(\.title) == ["Real Heading"])

        let props = session.frontMatterProperties
        #expect(props.map(\.key) == [
            "title", "count", "draft", "date", "updated", "tags", "aliases", "items", "nested", "summary"
        ])
        #expect(props[0].value == .text("Leaf Architecture"))
        #expect(props[1].value == .number(42))
        #expect(props[2].value == .checkbox(false))
        #expect(props[3].value == .date("2026-04-12"))
        #expect(props[4].value == .dateTime("2026-04-12T09:30:00+08:00"))
        #expect(props[5].value == .list(["swift"]))
        #expect(props[6].value == .list(["Main Doc"]))
        #expect(props[7].value == .list(["alpha", "beta"]))
        #expect(props[8].isComplex)
        if case .rawYAML(let rawNested) = props[8].value {
            #expect(rawNested.contains("owner: linq"))
        } else {
            Issue.record("Expected nested mapping to parse as .rawYAML")
        }
        #expect(props[9].isComplex)
        if case .rawYAML(let rawSummary) = props[9].value {
            #expect(rawSummary.contains("First line"))
            #expect(rawSummary.contains("Second line"))
        } else {
            Issue.record("Expected block scalar to parse as .rawYAML")
        }

        // Untouched document must serialize byte-for-byte identically (including BOM).
        #expect(session.serializeMarkdown() == source)
        #expect(!session.hasDirtyBlocks)
    }

    @Test("does not misclassify thematic breaks or heading-framed horizontal rules as Front Matter")
    func ignoresNonFrontMatterThematicBreaks() {
        let thematicOnly = "---\n\n# Heading\n\nParagraph\n\n---\n"
        let session = EditorSession()
        session.load(markdown: thematicOnly)

        #expect(!session.hasFrontMatter)
        #expect(session.frontMatter == nil)
        #expect(session.blocks.first?.kind == .thematicBreak)
        #expect(session.outline.items.map(\.title) == ["Heading"])
        #expect(session.serializeMarkdown() == thematicOnly)

        let unclosed = "---\ntitle: Not Closed\n\nBody\n"
        session.load(markdown: unclosed)
        #expect(!session.hasFrontMatter)
        #expect(session.blocks.first?.kind == .thematicBreak)
        #expect(session.serializeMarkdown() == unclosed)

        let leadingBlankLine = "\n---\ntitle: IndentedStart\n---\n"
        session.load(markdown: leadingBlankLine)
        #expect(!session.hasFrontMatter)
        #expect(session.serializeMarkdown() == leadingBlankLine)
    }

    @Test("minimal line rewrite preserves untouched properties, comments, blank lines, quotes, CRLF, and complex YAML verbatim")
    func minimalLineRewritePreservesUntouchedLinesVerbatim() {
        let original = "---\r\n"
            + "# Publication metadata\r\n"
            + "title: 'Keep Single Quotes'\r\n"
            + "\r\n"
            + "draft: true # toggle before publish\r\n"
            + "defaults: &base\r\n"
            + "  theme: midnight\r\n"
            + "override:\r\n"
            + "  <<: *base\r\n"
            + "notes: >-\r\n"
            + "  Folded block text\r\n"
            + "  stays untouched\r\n"
            + "---\r\n\r\n"
            + "#   Non-canonical Heading  ###\r\n\r\n"
            + "* untouched *body*\r\n"

        let session = EditorSession()
        session.load(markdown: original)

        // Modify only `draft`
        #expect(session.setFrontMatterProperty(key: "draft", value: .checkbox(false)))
        #expect(session.hasDirtyBlocks)
        // Body blocks must remain clean (Dirty Block preservation unaffected).
        #expect(session.blocks.allSatisfy { !$0.isDirty })

        let expectedAfterEdit = "---\r\n"
            + "# Publication metadata\r\n"
            + "title: 'Keep Single Quotes'\r\n"
            + "\r\n"
            + "draft: false # toggle before publish\r\n"
            + "defaults: &base\r\n"
            + "  theme: midnight\r\n"
            + "override:\r\n"
            + "  <<: *base\r\n"
            + "notes: >-\r\n"
            + "  Folded block text\r\n"
            + "  stays untouched\r\n"
            + "---\r\n\r\n"
            + "#   Non-canonical Heading  ###\r\n\r\n"
            + "* untouched *body*\r\n"
        #expect(session.serializeMarkdown() == expectedAfterEdit)

        // Rename complex property key: only its key token changes; nested lines stay intact.
        #expect(session.renameFrontMatterProperty(from: "override", to: "custom"))
        let afterRename = session.serializeMarkdown()
        #expect(afterRename.contains("custom:\r\n  <<: *base\r\n"))
        #expect(afterRename.contains("title: 'Keep Single Quotes'\r\n"))
        #expect(afterRename.contains("# Publication metadata\r\n"))
        // Duplicate rename target must be rejected.
        #expect(!session.renameFrontMatterProperty(from: "custom", to: "title"))
    }

    @Test("tags and aliases support single-value syntax and smoothly promote to lists when appending items")
    func tagsAndAliasesPromoteToListOnAppend() {
        let original = """
        ---
        title: "Post"
        tags: swift
        aliases: First Alias
        keywords: [alpha, beta]
        ---

        Body
        """ + "\n"

        let session = EditorSession()
        session.load(markdown: original)
        #expect(session.serializeMarkdown() == original)

        // Append to single-value `tags` -> becomes YAML block list while other lines stay untouched.
        #expect(session.appendFrontMatterListItem("macos", forKey: "tags"))
        let afterTagAppend = session.serializeMarkdown()
        #expect(afterTagAppend == """
        ---
        title: "Post"
        tags:
          - swift
          - macos
        aliases: First Alias
        keywords: [alpha, beta]
        ---

        Body
        """ + "\n")

        // Append to flow list `keywords` -> preserves flow style.
        #expect(session.appendFrontMatterListItem("gamma", forKey: "keywords"))
        #expect(session.serializeMarkdown().contains("keywords: [alpha, beta, gamma]\n"))

        // Remove item from `tags` -> updates only `tags`.
        #expect(session.removeFrontMatterListItem(at: 0, forKey: "tags"))
        #expect(session.frontMatterProperties.first(where: { $0.key == "tags" })?.value == .list(["macos"]))
        #expect(session.serializeMarkdown().contains("aliases: First Alias\n"))
    }

    @Test("auto-quotes YAML-ambiguous text values and supports controlled type conversions")
    func autoQuotesAmbiguousTextAndTypeConversions() {
        let original = """
        ---
        title: Plain
        count: 42
        published: true
        date: 2026-04-12
        ---

        Body
        """ + "\n"

        let session = EditorSession()
        session.load(markdown: original)

        // Converting number `42` -> `.text("42")` must double-quote so re-parse keeps `.text("42")`.
        #expect(session.convertFrontMatterPropertyType(key: "count", to: .text))
        #expect(session.serializeMarkdown().contains("count: \"42\"\n"))

        // Text that looks like YAML bool, date, mapping, comment, or spaced value gets double-quoted.
        for ambiguous in ["true", "yes", "null", "2026-05-01", "a: b", "hello # not comment", "  padded  ", ""] {
            #expect(session.setFrontMatterProperty(key: "title", value: .text(ambiguous)))
            let reloaded = EditorSession()
            reloaded.load(markdown: session.serializeMarkdown())
            #expect(reloaded.frontMatterProperties.first(where: { $0.key == "title" })?.value == .text(ambiguous))
        }

        // Convert date -> dateTime and back.
        #expect(session.convertFrontMatterPropertyType(key: "date", to: .dateTime))
        #expect(session.frontMatterProperties.first(where: { $0.key == "date" })?.value == .dateTime("2026-04-12T00:00:00"))
        #expect(session.convertFrontMatterPropertyType(key: "date", to: .date))
        #expect(session.frontMatterProperties.first(where: { $0.key == "date" })?.value == .date("2026-04-12"))
    }

    @Test("adding first property creates clean Front Matter block and removing last property strips delimiters and blank lines")
    func addFirstPropertyAndDeleteLastProperty() {
        let body = "#   Heading  ###\n\nParagraph text.\n"
        let session = EditorSession()
        session.load(markdown: body)
        #expect(!session.hasFrontMatter)

        // Add first property
        #expect(session.setFrontMatterProperty(key: "title", value: .text("Hello")))
        #expect(session.hasFrontMatter)
        #expect(session.blocks.allSatisfy { !$0.isDirty })
        #expect(session.serializeMarkdown() == "---\ntitle: Hello\n---\n\n#   Heading  ###\n\nParagraph text.\n")

        // Delete the only property -> strips `---` delimiters and trailing blank line cleanly.
        #expect(session.removeFrontMatterProperty(key: "title"))
        #expect(!session.hasFrontMatter)
        #expect(session.frontMatter == nil)
        #expect(session.serializeMarkdown() == body)

        // Front-matter-only document without trailing newline: editing body safely inserts line breaks.
        let fmOnlyNoEOFNewline = "---\ntitle: Only\n---"
        session.load(markdown: fmOnlyNoEOFNewline)
        #expect(session.hasFrontMatter)
        #expect(session.blocks.count == 1)
        #expect(session.blocks[0].plainText == "")
        #expect(session.serializeMarkdown() == fmOnlyNoEOFNewline)

        let firstBlockID = session.blocks[0].id
        _ = session.replaceText(
            in: .collapsed(at: DocumentPosition(blockID: firstBlockID, utf16Offset: 0)),
            with: "New body"
        )
        let serialized = session.serializeMarkdown()
        let reparsed = EditorSession()
        reparsed.load(markdown: serialized)
        #expect(reparsed.frontMatterProperties.first?.value == .text("Only"))
        #expect(reparsed.blocks.count == 1)
        #expect(reparsed.blocks[0].plainText == "New body")
    }

    @Test("replaceFrontMatterRawYAML validates input, supports comments/nested YAML, and removes block when emptied")
    func replaceRawYAMLValidationAndRemoval() {
        let session = EditorSession()
        session.load(markdown: "---\ntitle: Old\n---\n\nBody\n")

        // Reject raw YAML with bare delimiter or no mapping keys.
        #expect(!session.replaceFrontMatterRawYAML("not a mapping at all"))
        #expect(!session.replaceFrontMatterRawYAML("title: Bad\n---\nother: 1"))
        #expect(session.frontMatterProperties.first?.value == .text("Old"))

        // Accept valid raw YAML with comments and nested map.
        let replacement = "# Edited directly\ntitle: New\nmeta:\n  author: linq\n"
        #expect(session.replaceFrontMatterRawYAML(replacement))
        #expect(session.frontMatterProperties.map(\.key) == ["title", "meta"])
        #expect(session.serializeMarkdown() == "---\n# Edited directly\ntitle: New\nmeta:\n  author: linq\n---\n\nBody\n")

        // Emptying raw YAML removes the Front Matter block completely.
        #expect(session.replaceFrontMatterRawYAML("   \n  "))
        #expect(!session.hasFrontMatter)
        #expect(session.serializeMarkdown() == "Body\n")
    }

    @Test("review regressions: tags/aliases reject non-list conversions and unchanged replaceFrontMatterRawYAML is a clean no-op")
    func reviewRegressionsBuiltInListKeysAndNoOpRawYAML() {
        let original = "---\ntitle: Doc\ntags: swift\naliases: Main\n---\n\nBody\n"
        let session = EditorSession()
        session.load(markdown: original)

        // Built-in list keys reject non-list type conversions without dirtying or pushing undo.
        #expect(!session.convertFrontMatterPropertyType(key: "tags", to: .number))
        #expect(!session.convertFrontMatterPropertyType(key: "aliases", to: .text))
        #expect(!session.hasDirtyBlocks)
        #expect(!session.canUndo)
        #expect(session.serializeMarkdown() == original)

        // Committing identical raw YAML succeeds cleanly without dirtying or pushing a no-op undo.
        let unchanged = session.frontMatterRawYAML ?? ""
        #expect(session.replaceFrontMatterRawYAML(unchanged))
        #expect(!session.hasDirtyBlocks)
        #expect(!session.canUndo)
        #expect(session.serializeMarkdown() == original)
    }

    @Test("Front Matter edits participate in unified Undo/Redo, markSaved, Source Mode sync, and Outline source offsets")
    func undoRedoSourceModeSyncAndDirtyBlockFidelity() {
        let original = """
        ---
        # keep comment
        title: 'Initial'
        draft: true
        ---

        # First Section

        Body paragraph.

        ## Second Section
        """ + "\n"

        let session = EditorSession()
        session.load(markdown: original)
        #expect(!session.hasDirtyBlocks)

        // 1. Edit Front Matter
        #expect(session.setFrontMatterProperty(key: "draft", value: .checkbox(false)))
        // 2. Edit body paragraph
        let bodyID = session.blocks[1].id
        _ = session.replaceText(
            in: .collapsed(at: DocumentPosition(blockID: bodyID, utf16Offset: 15)),
            with: " Edited."
        )
        // 3. Remove `draft`, then remove `title` (deletes whole Front Matter)
        #expect(session.removeFrontMatterProperty(key: "draft"))
        #expect(session.removeFrontMatterProperty(key: "title"))
        #expect(!session.hasFrontMatter)

        // Undo 1: restores `title` Front Matter block
        #expect(session.undo())
        #expect(session.hasFrontMatter)
        #expect(session.frontMatterProperties.map(\.key) == ["title"])

        // Undo 2: restores `draft: false`
        #expect(session.undo())
        #expect(session.frontMatterProperties.first(where: { $0.key == "draft" })?.value == .checkbox(false))

        // Undo 3: reverts body edit while keeping `draft: false`
        #expect(session.undo())
        #expect(session.blocks[1].plainText == "Body paragraph.")
        #expect(session.frontMatterProperties.first(where: { $0.key == "draft" })?.value == .checkbox(false))

        // Undo 4: reverts to exact original document
        #expect(session.undo())
        #expect(session.serializeMarkdown() == original)
        #expect(!session.hasDirtyBlocks)

        // Redo restores `draft: false`
        #expect(session.redo())
        #expect(session.frontMatterProperties.first(where: { $0.key == "draft" })?.value == .checkbox(false))
        #expect(session.hasDirtyBlocks)

        // markSaved clears dirty flags; undoing after save marks dirty again.
        session.markSaved()
        #expect(!session.hasDirtyBlocks)
        #expect(session.undo())
        #expect(session.hasDirtyBlocks)
        #expect(session.redo())

        // Source Mode bidirectional sync & Outline UTF-16 offset accuracy
        session.setMode(.source)
        #expect(session.sourceText.contains("draft: false"))
        let firstHeadingOffset = session.sourceHeadingUTF16Offset(atOutlineIndex: 0)
        let expectedOffset = (session.sourceText as NSString).range(of: "# First Section").location
        #expect(firstHeadingOffset == expectedOffset)

        let editedInSource = session.sourceText.replacingOccurrences(of: "draft: false", with: "draft: true\nauthor: linq")
        #expect(session.updateSourceText(editedInSource))
        session.setMode(.rendered)
        #expect(!session.hasDirtyBlocks)
        #expect(session.frontMatterProperties.map(\.key) == ["title", "draft", "author"])
        #expect(session.frontMatterProperties[1].value == .checkbox(true))
        #expect(session.frontMatterProperties[2].value == .text("linq"))

        // Body-only edit preserves Front Matter verbatim.
        let secondHeadingID = session.blocks[2].id
        _ = session.replaceText(
            in: .collapsed(at: DocumentPosition(blockID: secondHeadingID, utf16Offset: 14)),
            with: " Updated"
        )
        let afterBodyEdit = session.serializeMarkdown()
        #expect(afterBodyEdit.hasPrefix("---\n# keep comment\ntitle: 'Initial'\ndraft: true\nauthor: linq\n---\n\n"))
        #expect(afterBodyEdit.contains("## Second Section Updated"))
    }
}
