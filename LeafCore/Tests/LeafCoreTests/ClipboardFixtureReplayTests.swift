import Foundation
import Testing
@testable import LeafCore

@Suite("Clipboard Fixture Replay (Offline Samples, Controls & Cross-Block Replacement)")
struct ClipboardFixtureReplayTests {
    @Test("semantic diff reports fixture ID and concrete mismatch details while ignoring random BlockIDs")
    func semanticDiffReportsFixtureAndSpecificMismatch() {
        let blockA = Block(id: BlockID(), kind: .heading(level: 1), runs: [InlineRun(text: "Title")])
        let blockB = Block(id: BlockID(), kind: .heading(level: 1), runs: [InlineRun(text: "Title")], isDirty: true)
        #expect(blockA.id != blockB.id)
        #expect(
            ClipboardFixtureDiff.compare(
                expected: ClipboardFixtureReplay.snapshot(of: [blockA]),
                actual: ClipboardFixtureReplay.snapshot(of: [blockB]),
                context: "ignore-block-id"
            ).isEmpty
        )

        let expected: [SemanticBlock] = [
            .heading(level: 2, runs: [SemanticInlineRun(text: "Summary", styles: ["bold"])]),
            .codeBlock(language: "python", code: "def f():\n    return 1"),
            .table(
                SemanticTableData(
                    alignments: [.left, .right],
                    headers: [[SemanticInlineRun(text: "Key")], [SemanticInlineRun(text: "Value")]],
                    rows: [[[SemanticInlineRun(text: "a")], [SemanticInlineRun(text: "1", styles: ["code"])]]]
                )
            )
        ]
        let actual: [SemanticBlock] = [
            .heading(level: 2, runs: [SemanticInlineRun(text: "Summary")]),
            .codeBlock(language: "swift", code: "def f():\n    return 2"),
            .table(
                SemanticTableData(
                    alignments: [.left, .left],
                    headers: [[SemanticInlineRun(text: "Key")], [SemanticInlineRun(text: "Value")]],
                    rows: [[[SemanticInlineRun(text: "a")], [SemanticInlineRun(text: "1")]]]
                )
            )
        ]

        let diffs = ClipboardFixtureDiff.compare(expected: expected, actual: actual, context: "sample-diff-check")
        #expect(diffs.count >= 4)
        #expect(diffs.allSatisfy { $0.contains("[sample-diff-check]") })
        #expect(diffs.contains { $0.contains("styles expected [\"bold\"] got []") })
        #expect(diffs.contains { $0.contains("language mismatch") && $0.contains("\"python\"") && $0.contains("\"swift\"") })
        #expect(diffs.contains { $0.contains("code mismatch at line 2") })
        #expect(diffs.contains { $0.contains("alignments mismatch") })
        #expect(diffs.contains { $0.contains("cell[0,1]") && $0.contains("styles expected [\"code\"]") })
    }

    @Test("DeepSeek multi-level lists pair (button vs select) preserves missing formats, matches expected structure, and round-trips identically")
    func deepSeekMultiLevelListsPairMatches() throws {
        let buttonFixture = try ClipboardFixture.load(id: "deepseek-live-lists-button")
        #expect(buttonFixture.plainText != nil)
        #expect(buttonFixture.html == nil, "Button copy fixture must keep missing HTML absent")

        let selectFixture = try ClipboardFixture.load(id: "deepseek-live-lists-select")
        #expect(selectFixture.plainText != nil)
        #expect(selectFixture.html != nil)

        try ClipboardFixtureReplay.assertPairEquivalent(
            buttonFixtureID: "deepseek-live-lists-button",
            selectFixtureID: "deepseek-live-lists-select"
        )
    }

    @Test("Release Notes Menlo/color HTML control continues routing to Markdown heading and bold list")
    func releaseNotesMenloColorControl() throws {
        let (fixture, _) = try ClipboardFixtureReplay.replayAndVerify(fixtureID: "release-notes-menlo-control")
        #expect(fixture.html != nil)
        #expect(fixture.plainText != nil)
    }

    @Test("single-format HTML-only and plain-text-only fixtures keep missing formats absent and replay cleanly")
    func singleFormatControls() throws {
        let htmlOnly = try ClipboardFixture.load(id: "html-only-article")
        #expect(htmlOnly.html != nil)
        #expect(htmlOnly.plainText == nil, "HTML-only fixture must not synthesize input.txt")
        _ = try ClipboardFixtureReplay.replayAndVerify(fixtureID: "html-only-article")

        let plainOnly = try ClipboardFixture.load(id: "plain-text-only-markdown")
        #expect(plainOnly.plainText != nil)
        #expect(plainOnly.html == nil, "Plain-text-only fixture must not synthesize input.html")
        _ = try ClipboardFixtureReplay.replayAndVerify(fixtureID: "plain-text-only-markdown")
    }

    @Test("Leaf internal copy fixture and live copySelection roundtrip preserve headings, task items, tables, and code blocks")
    func leafInternalCopyControlAndLiveRoundtrip() throws {
        let (_, fixtureResult) = try ClipboardFixtureReplay.replayAndVerify(fixtureID: "leaf-internal-copy")

        // Also verify live EditorSession.copySelection() -> paste() produces the exact same semantic structure.
        let source = EditorSession(assetStore: InMemoryAssetStore())
        source.load(markdown: fixtureResult.serializedMarkdown)
        _ = source.selectAll()
        let copied = try #require(source.copySelection())

        let liveResult = ClipboardFixtureReplay.replay(
            ClipboardContent(plainText: copied.markdown, html: copied.html)
        )
        #expect(liveResult.didPaste == true)
        ClipboardFixtureReplay.assertMatches(
            expected: fixtureResult.blocks,
            actual: liveResult.blocks,
            context: "leaf-internal-copy [live copySelection -> paste]"
        )
        ClipboardFixtureReplay.assertMatches(
            expected: fixtureResult.blocks,
            actual: liveResult.reloadedBlocks,
            context: "leaf-internal-copy [live copySelection -> save/reload]"
        )
    }

    @Test("normal web page, links, and tables controls sanitize unsafe markup while preserving semantics")
    func webPageLinksAndTablesControls() throws {
        let (_, webResult) = try ClipboardFixtureReplay.replayAndVerify(fixtureID: "web-page-sanitized")
        #expect(!webResult.serializedMarkdown.contains("alert"))
        #expect(!webResult.serializedMarkdown.contains("javascript:"))
        #expect(!webResult.serializedMarkdown.contains("icon"))

        let (_, linksResult) = try ClipboardFixtureReplay.replayAndVerify(fixtureID: "web-links-safe-and-unsafe")
        #expect(!linksResult.serializedMarkdown.contains("javascript:"))
        #expect(!linksResult.serializedMarkdown.contains("data:"))

        _ = try ClipboardFixtureReplay.replayAndVerify(fixtureID: "web-table-aligned")
    }

    @Test("cross-block selection starting at offset 0 of a heading replaces cleanly with no orphan, preserves untouched Markdown, and undoes/redoes atomically")
    func crossBlockSelectionStartingAtHeadingLeavesNoOrphanPreservesUntouchedAndUndoesAtomically() throws {
        let fixture = try ClipboardFixture.load(id: "leaf-internal-copy")
        let expectedPasted = try #require(fixture.expected)

        let leadingRaw = "#   Untouched   ###"
        let trailingRaw = "*kept* trailing **slice**"
        let original = "\(leadingRaw)\n\n## Replace Me\n\nOld paragraph body\n\n\(trailingRaw)\n"

        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: original)
        #expect(session.blocks.count == 4)

        let startBlock = session.blocks[1]
        let endBlock = session.blocks[2]
        let crossSelection = DocumentSelection(
            anchor: DocumentPosition(blockID: startBlock.id, utf16Offset: 0),
            focus: DocumentPosition(blockID: endBlock.id, utf16Offset: (endBlock.plainText as NSString).length)
        )
        session.setSelection(crossSelection)
        let originalSnapshot = session.captureSelectionSnapshot()

        #expect(session.paste(fixture.clipboardContent) == true)

        let expectedCombined: [SemanticBlock] =
            [.heading(1, "Untouched")]
            + expectedPasted
            + [
                .paragraph(runs: [
                    SemanticInlineRun(text: "kept", styles: ["italic"]),
                    SemanticInlineRun(text: " trailing "),
                    SemanticInlineRun(text: "slice", styles: ["bold"])
                ])
            ]

        let afterPasteBlocks = ClipboardFixtureReplay.snapshot(of: session.blocks)
        ClipboardFixtureReplay.assertMatches(
            expected: expectedCombined,
            actual: afterPasteBlocks,
            context: "cross-block-heading-replace [after paste]"
        )

        let savedAfterPaste = session.serializeMarkdown()
        #expect(savedAfterPaste.hasPrefix("\(leadingRaw)\n\n"), "Leading untouched block raw Markdown must be preserved byte-for-byte")
        #expect(savedAfterPaste.hasSuffix("\n\n\(trailingRaw)\n"), "Trailing untouched block raw Markdown must be preserved byte-for-byte")

        let reloaded = EditorSession(assetStore: InMemoryAssetStore())
        reloaded.load(markdown: savedAfterPaste)
        ClipboardFixtureReplay.assertMatches(
            expected: expectedCombined,
            actual: ClipboardFixtureReplay.snapshot(of: reloaded.blocks),
            context: "cross-block-heading-replace [after save/reload]"
        )

        // Single Undo restores original Markdown, clean state, and exact original cross-block selection.
        #expect(session.undo() == true)
        #expect(session.serializeMarkdown() == original)
        #expect(session.hasDirtyBlocks == false)
        #expect(session.selection == crossSelection)
        #expect(session.captureSelectionSnapshot() == originalSnapshot)

        // Single Redo restores the exact pasted structure and survives save/reload identically.
        #expect(session.redo() == true)
        ClipboardFixtureReplay.assertMatches(
            expected: expectedCombined,
            actual: ClipboardFixtureReplay.snapshot(of: session.blocks),
            context: "cross-block-heading-replace [after redo]"
        )
        let reloadedAfterRedo = EditorSession(assetStore: InMemoryAssetStore())
        reloadedAfterRedo.load(markdown: session.serializeMarkdown())
        ClipboardFixtureReplay.assertMatches(
            expected: expectedCombined,
            actual: ClipboardFixtureReplay.snapshot(of: reloadedAfterRedo.blocks),
            context: "cross-block-heading-replace [after redo save/reload]"
        )
    }

    @Test("cross-block selection spanning a Heavy Block preserves untouched siblings, avoids extra empty paragraphs, and undoes/redoes atomically")
    func crossBlockSelectionSpanningHeavyBlockPreservesUntouchedAndUndoesAtomically() throws {
        let fixture = try ClipboardFixture.load(id: "release-notes-menlo-control")

        let leadingRaw = "#   Keep Top   ###"
        let trailingRaw = "*preserved* footer __verbatim__"
        let original = """
        \(leadingRaw)

        Prefix keep OLD START

        | OldA | OldB |
        | --- | --- |
        | 1 | 2 |

        OLD END suffix keep

        \(trailingRaw)
        """ + "\n"

        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: original)
        #expect(session.blocks.count == 5)

        let startBlock = session.blocks[1]
        let endBlock = session.blocks[3]
        let crossSelection = DocumentSelection(
            anchor: DocumentPosition(blockID: startBlock.id, utf16Offset: ("Prefix keep " as NSString).length),
            focus: DocumentPosition(blockID: endBlock.id, utf16Offset: ("OLD END" as NSString).length)
        )
        session.setSelection(crossSelection)
        let originalSnapshot = session.captureSelectionSnapshot()

        #expect(session.paste(fixture.clipboardContent) == true)

        let expectedCombined: [SemanticBlock] = [
            .heading(1, "Keep Top"),
            .paragraph("Prefix keep "),
            .heading(1, "Release Notes"),
            .listItem(listKind: .unordered, depth: 0, runs: [SemanticInlineRun(text: "Fast", styles: ["bold"])]),
            .paragraph(" suffix keep"),
            .paragraph(runs: [
                SemanticInlineRun(text: "preserved", styles: ["italic"]),
                SemanticInlineRun(text: " footer "),
                SemanticInlineRun(text: "verbatim", styles: ["bold"])
            ])
        ]

        // No extra empty paragraphs anywhere in the document.
        let hasEmptyParagraph = session.blocks.contains { block in
            block.kind == .paragraph && block.plainText.isEmpty
        }
        #expect(!hasEmptyParagraph, "Cross-block replacement must not leave extra empty paragraphs")

        ClipboardFixtureReplay.assertMatches(
            expected: expectedCombined,
            actual: ClipboardFixtureReplay.snapshot(of: session.blocks),
            context: "cross-block-heavy-span [after paste]"
        )

        let saved = session.serializeMarkdown()
        #expect(saved.hasPrefix("\(leadingRaw)\n\n"))
        #expect(saved.hasSuffix("\n\n\(trailingRaw)\n"))

        // Single Undo restores original Markdown, clean state, and exact original selection.
        #expect(session.undo() == true)
        #expect(session.serializeMarkdown() == original)
        #expect(session.hasDirtyBlocks == false)
        #expect(session.selection == crossSelection)
        #expect(session.captureSelectionSnapshot() == originalSnapshot)

        // Single Redo restores exact structure and survives save/reload.
        #expect(session.redo() == true)
        ClipboardFixtureReplay.assertMatches(
            expected: expectedCombined,
            actual: ClipboardFixtureReplay.snapshot(of: session.blocks),
            context: "cross-block-heavy-span [after redo]"
        )
        let reloaded = EditorSession(assetStore: InMemoryAssetStore())
        reloaded.load(markdown: session.serializeMarkdown())
        #expect(reloaded.blocks.map(\.kind) == session.blocks.map(\.kind))
    }
}
