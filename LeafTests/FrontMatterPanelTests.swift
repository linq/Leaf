import AppKit
import XCTest
@testable import Leaf
import LeafCore

@MainActor
final class FrontMatterPanelTests: XCTestCase {
    private func makeIsolatedStore() throws -> (AppearanceSettingsStore, UserDefaults, String) {
        let suiteName = "dev.leaf.tests.frontmatter.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let store = AppearanceSettingsStore(userDefaults: defaults)
        return (store, defaults, suiteName)
    }

    private func makeWindowController(
        markdown: String,
        store: AppearanceSettingsStore,
        onUserEdit: @escaping () -> Void = {}
    ) throws -> (LeafWindowController, NSWindow, EditorCanvasHost, EditorSession) {
        let session = EditorSession()
        session.load(markdown: markdown)
        let controller = LeafWindowController(
            session: session,
            appearanceStore: store,
            onUserEdit: onUserEdit
        )
        let window = try XCTUnwrap(controller.window)
        window.setContentSize(NSSize(width: 960, height: 640))
        controller.canvasHost.reduceMotionOverride = true
        window.layoutIfNeeded()
        controller.canvasHost.layoutSubtreeIfNeeded()
        return (controller, window, controller.canvasHost, session)
    }

    func testNoFrontMatterKeepsZeroVisualBurdenAndEditMenuAddsFirstPropertyAlignedWithBody() throws {
        let (store, defaults, suiteName) = try makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var editCount = 0
        let (controller, window, host, session) = try makeWindowController(
            markdown: "# Clean Canvas\n\nBody text.\n",
            store: store,
            onUserEdit: { editCount += 1 }
        )
        defer { controller.close() }

        // Without Front Matter, the panel is absent and body starts at standard topPadding.
        XCTAssertFalse(session.hasFrontMatter)
        XCTAssertFalse(host.isFrontMatterPanelVisible)
        XCTAssertNil(host.frontMatterView)
        let initialFlowFrame = try XCTUnwrap(host.flowTextViews.first?.frame)
        XCTAssertEqual(initialFlowFrame.minY, host.topPadding, accuracy: 0.5)

        // Verify Edit -> Add Property menu item exists and validates properly across modes.
        let editMenu = try XCTUnwrap(
            NSApplication.shared.mainMenu?.items.first(where: { $0.submenu?.title == "Edit" })?.submenu
        )
        let addPropItem = try XCTUnwrap(
            editMenu.items.first(where: { $0.action == #selector(EditorCanvasHost.addFrontMatterProperty(_:)) })
        )
        XCTAssertTrue(controller.validateMenuItem(addPropItem))

        // Invoking Add Property mounts the Properties panel aligned to the body reading width.
        controller.addFrontMatterProperty(addPropItem)
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()

        XCTAssertTrue(session.hasFrontMatter)
        XCTAssertTrue(host.isFrontMatterPanelVisible)
        XCTAssertEqual(editCount, 1)

        let fmView = try XCTUnwrap(host.frontMatterView)
        let updatedFlowFrame = try XCTUnwrap(host.flowTextViews.first?.frame)
        XCTAssertEqual(fmView.frame.minX, updatedFlowFrame.minX, accuracy: 0.5)
        XCTAssertEqual(fmView.frame.width, updatedFlowFrame.width, accuracy: 0.5)
        XCTAssertGreaterThan(updatedFlowFrame.minY, fmView.frame.maxY)

        // Switching to Source Mode disables the menu item; switching back re-enables it.
        host.setEditorMode(.source, animated: false)
        XCTAssertFalse(controller.validateMenuItem(addPropItem))
        host.setEditorMode(.rendered, animated: false)
        XCTAssertTrue(controller.validateMenuItem(addPropItem))
    }

    func testCollapseExpandIsSessionOnlyAndNeverDirtiesDocument() throws {
        let (store, defaults, suiteName) = try makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let markdown = """
        ---
        # Keep comment
        title: "Spec"
        draft: false
        tags:
          - swift
          - macos
        ---

        # Heading

        Paragraph
        """ + "\n"

        var editCount = 0
        let (controller, window, host, session) = try makeWindowController(
            markdown: markdown,
            store: store,
            onUserEdit: { editCount += 1 }
        )
        defer { controller.close() }

        let fmView = try XCTUnwrap(host.frontMatterView)
        XCTAssertTrue(host.isFrontMatterPanelVisible)
        XCTAssertFalse(host.isFrontMatterCollapsed)
        XCTAssertEqual(session.outline.items.map(\.title), ["Heading"])

        let expandedHeight = fmView.frame.height
        let expandedBodyTop = try XCTUnwrap(host.flowTextViews.first?.frame.minY)

        // Click collapse toggle button
        fmView.collapseButton.performClick(nil)
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()

        XCTAssertTrue(host.isFrontMatterCollapsed)
        XCTAssertLessThan(fmView.frame.height, expandedHeight)
        XCTAssertLessThan(try XCTUnwrap(host.flowTextViews.first?.frame.minY), expandedBodyTop)
        XCTAssertEqual(editCount, 0)
        XCTAssertFalse(session.hasDirtyBlocks)
        XCTAssertEqual(session.serializeMarkdown(), markdown)

        // Expand again restores original expanded height.
        fmView.collapseButton.performClick(nil)
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()

        XCTAssertFalse(host.isFrontMatterCollapsed)
        XCTAssertEqual(fmView.frame.height, expandedHeight, accuracy: 0.5)
        XCTAssertEqual(editCount, 0)
    }

    func testInlineEditingAllSixTypesListChipsKeyMenuAndComplexReadOnlyYAML() throws {
        let (store, defaults, suiteName) = try makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let markdown = """
        ---
        # Preserve this comment
        title: 'Original'
        count: 10
        draft: true
        date: 2026-04-12
        updated: 2026-04-12T08:00:00
        tags: swift
        nested:
          owner: linq
        ---

        Body
        """ + "\n"

        let (controller, window, host, session) = try makeWindowController(
            markdown: markdown,
            store: store
        )
        defer { controller.close() }

        let fmView = try XCTUnwrap(host.frontMatterView)
        XCTAssertEqual(fmView.rowViews.count, 7)

        // 1. Edit text property
        let titleRow = try XCTUnwrap(fmView.rowView(forKey: "title"))
        let titleField = try XCTUnwrap(titleRow.textValueField)
        titleField.stringValue = "Updated Title"
        titleField.commitCurrentValue()
        XCTAssertEqual(session.frontMatterProperties.first(where: { $0.key == "title" })?.value, .text("Updated Title"))

        // 2. Edit number property (valid & invalid revert)
        let countRow = try XCTUnwrap(fmView.rowView(forKey: "count"))
        let countField = try XCTUnwrap(countRow.textValueField)
        countField.stringValue = "not-a-number"
        countField.commitCurrentValue()
        XCTAssertEqual(session.frontMatterProperties.first(where: { $0.key == "count" })?.value, .number(10))
        countField.stringValue = "25.5"
        countField.commitCurrentValue()
        XCTAssertEqual(session.frontMatterProperties.first(where: { $0.key == "count" })?.value, .number(25.5))

        // 3. Toggle checkbox property
        let draftRow = try XCTUnwrap(fmView.rowView(forKey: "draft"))
        let draftCheckbox = try XCTUnwrap(draftRow.checkboxButton)
        XCTAssertEqual(draftCheckbox.state, .on)
        draftCheckbox.performClick(nil)
        XCTAssertEqual(session.frontMatterProperties.first(where: { $0.key == "draft" })?.value, .checkbox(false))

        // 4. Edit date and dateTime properties
        let dateRow = try XCTUnwrap(fmView.rowView(forKey: "date"))
        let dateField = try XCTUnwrap(dateRow.textValueField)
        dateField.stringValue = "2026-05-01"
        dateField.commitCurrentValue()
        XCTAssertEqual(session.frontMatterProperties.first(where: { $0.key == "date" })?.value, .date("2026-05-01"))

        let updatedRow = try XCTUnwrap(fmView.rowView(forKey: "updated"))
        let updatedField = try XCTUnwrap(updatedRow.textValueField)
        updatedField.stringValue = "2026-05-01T14:20:00+08:00"
        updatedField.commitCurrentValue()
        XCTAssertEqual(
            session.frontMatterProperties.first(where: { $0.key == "updated" })?.value,
            .dateTime("2026-05-01T14:20:00+08:00")
        )

        // 5. Append & remove list tag chips (promoting single-value `tags: swift` to YAML list)
        let tagsRow = try XCTUnwrap(fmView.rowView(forKey: "tags"))
        let tagList = try XCTUnwrap(tagsRow.tagListView)
        XCTAssertEqual(tagList.chips.map(\.text), ["swift"])
        tagList.addField.stringValue = "macos"
        tagList.addField.commitCurrentValue()
        XCTAssertEqual(session.frontMatterProperties.first(where: { $0.key == "tags" })?.value, .list(["swift", "macos"]))
        XCTAssertEqual(fmView.rowView(forKey: "tags")?.tagListView?.chips.map(\.text), ["swift", "macos"])

        // Remove first chip via its remove button
        fmView.rowView(forKey: "tags")?.tagListView?.chips.first?.removeButton.performClick(nil)
        XCTAssertEqual(session.frontMatterProperties.first(where: { $0.key == "tags" })?.value, .list(["macos"]))

        // 6. Complex nested YAML displays as read-only monospace label without Type conversion menu
        let nestedRow = try XCTUnwrap(fmView.rowView(forKey: "nested"))
        let rawLabel = try XCTUnwrap(nestedRow.rawValueLabel)
        XCTAssertFalse(rawLabel.isEditable)
        XCTAssertTrue(rawLabel.stringValue.contains("owner: linq"))
        let nestedMenu = nestedRow.buildKeyMenu()
        XCTAssertNil(nestedMenu.items.first(where: { $0.title == "Type" }))

        // 7. Key menu on non-complex property offers Rename, Type submenu, and Delete
        let countMenu = try XCTUnwrap(fmView.rowView(forKey: "count")).buildKeyMenu()
        let typeItem = try XCTUnwrap(countMenu.items.first(where: { $0.title == "Type" }))
        let textTypeChoice = try XCTUnwrap(typeItem.submenu?.items.first(where: { $0.title == "Text" }))
        _ = textTypeChoice.target?.perform(textTypeChoice.action, with: textTypeChoice)
        XCTAssertEqual(session.frontMatterProperties.first(where: { $0.key == "count" })?.value, .text("25.5"))

        // Rename `count` -> `score`
        let renamedTarget = try XCTUnwrap(fmView.rowView(forKey: "count"))
        renamedTarget.beginKeyRename()
        renamedTarget.keyRenameField.stringValue = "score"
        renamedTarget.keyRenameField.commitCurrentValue()
        XCTAssertNotNil(fmView.rowView(forKey: "score"))
        XCTAssertNil(fmView.rowView(forKey: "count"))

        // Comment and complex nested YAML stayed intact throughout all edits.
        let serialized = session.serializeMarkdown()
        XCTAssertTrue(serialized.contains("# Preserve this comment\n"))
        XCTAssertTrue(serialized.contains("nested:\n  owner: linq\n"))
        window.layoutIfNeeded()
    }

    func testRawYAMLEditorSupportsEscapeDiscardValidationCommitUndoRedoSourceModeAndLastPropertyRemoval() throws {
        let (store, defaults, suiteName) = try makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let original = "---\ntitle: Initial\n---\n\nBody\n"
        let (controller, window, host, session) = try makeWindowController(
            markdown: original,
            store: store
        )
        defer { controller.close() }

        let fmView = try XCTUnwrap(host.frontMatterView)

        // Enter raw YAML editing
        fmView.sourceToggleButton.performClick(nil)
        XCTAssertTrue(fmView.isRawYAMLEditing)
        XCTAssertEqual(fmView.rawYAMLTextView.string, "title: Initial\n")

        // Edit draft and press Esc -> discards without mutating session
        fmView.rawYAMLTextView.string = "title: Discarded\n"
        fmView.rawYAMLTextView.cancelOperation(nil)
        XCTAssertFalse(fmView.isRawYAMLEditing)
        XCTAssertEqual(session.serializeMarkdown(), original)

        // Enter raw YAML again, try invalid YAML -> stays open with error flag
        fmView.beginRawYAMLEditing()
        fmView.rawYAMLTextView.string = "invalid line without colon"
        XCTAssertFalse(fmView.commitRawYAMLEditing())
        XCTAssertTrue(fmView.isRawYAMLEditing)
        XCTAssertTrue(fmView.hasRawYAMLValidationError)

        // Fix YAML and commit
        fmView.rawYAMLTextView.string = "# Custom\ntitle: Saved From Raw\ndraft: true\n"
        XCTAssertTrue(fmView.commitRawYAMLEditing())
        XCTAssertFalse(fmView.isRawYAMLEditing)
        XCTAssertFalse(fmView.hasRawYAMLValidationError)
        XCTAssertEqual(session.frontMatterProperties.map(\.key), ["title", "draft"])

        // Undo reverts raw YAML commit and updates panel rows; Redo restores it.
        XCTAssertTrue(host.performUndo())
        XCTAssertEqual(session.serializeMarkdown(), original)
        XCTAssertEqual(host.frontMatterView?.rowViews.map(\.property.key), ["title"])

        XCTAssertTrue(host.performRedo())
        XCTAssertEqual(host.frontMatterView?.rowViews.map(\.property.key), ["title", "draft"])

        // Source Mode bidirectional sync
        host.setEditorMode(.source, animated: false)
        XCTAssertTrue(host.sourceEditorView.textView.string.contains("title: Saved From Raw"))
        _ = session.updateSourceText("---\ntitle: From Source\n---\n\nBody\n")
        host.sourceEditorView.loadSourceText(session.sourceText, preservingScrollAndSelection: false)
        host.setEditorMode(.rendered, animated: false)
        XCTAssertEqual(host.frontMatterView?.rowViews.map(\.property.key), ["title"])

        // Deleting the last property via key menu removes Front Matter and hides panel completely.
        let lastRow = try XCTUnwrap(host.frontMatterView?.rowView(forKey: "title"))
        let deleteItem = try XCTUnwrap(lastRow.buildKeyMenu().items.first(where: { $0.title == "Delete Property" }))
        _ = deleteItem.target?.perform(deleteItem.action, with: deleteItem)
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()

        XCTAssertFalse(session.hasFrontMatter)
        XCTAssertFalse(host.isFrontMatterPanelVisible)
        XCTAssertEqual(session.serializeMarkdown(), "Body\n")
        let flowFrame = try XCTUnwrap(host.flowTextViews.first?.frame)
        XCTAssertEqual(flowFrame.minY, host.topPadding, accuracy: 0.5)
    }

    func testReviewRegressionsUnchangedKeyRenameLatestValueRevertNoOpRawYAMLBuiltInListMenuAndLeadingCodeBlockSpacing() throws {
        let (store, defaults, suiteName) = try makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let markdown = """
        ---
        title: Doc
        count: 10
        date: 2026-04-12
        updated: 2026-04-12T08:00:00
        tags: swift
        ---

        ```swift
        let x = 1
        ```
        """ + "\n"

        var editCount = 0
        let (controller, window, host, session) = try makeWindowController(
            markdown: markdown,
            store: store,
            onUserEdit: { editCount += 1 }
        )
        defer { controller.close() }

        let fmView = try XCTUnwrap(host.frontMatterView)
        let codeBlockView = try XCTUnwrap(host.codeBlockViews.first)

        // 1. Leading code block never overlaps the bottom of the Front Matter panel.
        XCTAssertGreaterThanOrEqual(codeBlockView.frame.minY, fmView.frame.maxY)

        // 2. Built-in list key `tags` omits the Type conversion submenu.
        let tagsRow = try XCTUnwrap(fmView.rowView(forKey: "tags"))
        XCTAssertNil(tagsRow.buildKeyMenu().items.first(where: { $0.title == "Type" }))

        // 3. No-op Raw YAML commit does not dirty the document, increment editCount, or push undo.
        fmView.beginRawYAMLEditing()
        XCTAssertTrue(fmView.commitRawYAMLEditing())
        XCTAssertFalse(fmView.isRawYAMLEditing)
        XCTAssertEqual(editCount, 0)
        XCTAssertFalse(session.hasDirtyBlocks)
        XCTAssertFalse(session.canUndo)

        // 4. Key rename committed unchanged exits rename state cleanly and restores keyButton.
        let titleRow = try XCTUnwrap(fmView.rowView(forKey: "title"))
        titleRow.beginKeyRename()
        XCTAssertTrue(titleRow.isRenamingKey)
        titleRow.keyRenameField.commitCurrentValue()
        XCTAssertFalse(titleRow.isRenamingKey)
        XCTAssertTrue(titleRow.keyRenameField.isHidden)
        XCTAssertFalse(titleRow.keyButton.isHidden)

        // 5. Invalid edits on number/date/dateTime revert to the latest valid value, not initial load-time value.
        let countField = try XCTUnwrap(fmView.rowView(forKey: "count")?.textValueField)
        countField.stringValue = "42"
        countField.commitCurrentValue()
        countField.stringValue = "abc"
        countField.commitCurrentValue()
        XCTAssertEqual(countField.stringValue, "42")

        let dateField = try XCTUnwrap(fmView.rowView(forKey: "date")?.textValueField)
        dateField.stringValue = "2026-06-01"
        dateField.commitCurrentValue()
        dateField.stringValue = "bad-date"
        dateField.commitCurrentValue()
        XCTAssertEqual(dateField.stringValue, "2026-06-01")

        let updatedField = try XCTUnwrap(fmView.rowView(forKey: "updated")?.textValueField)
        updatedField.stringValue = "2026-06-01T12:30:00"
        updatedField.commitCurrentValue()
        updatedField.stringValue = "not-a-timestamp"
        updatedField.commitCurrentValue()
        XCTAssertEqual(updatedField.stringValue, "2026-06-01T12:30:00")
        window.layoutIfNeeded()
    }
}
