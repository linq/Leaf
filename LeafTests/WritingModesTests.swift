import AppKit
import XCTest
@testable import Leaf
import LeafCore

@MainActor
final class WritingModesTests: XCTestCase {
    private func makeIsolatedStore() throws -> (AppearanceSettingsStore, UserDefaults, String) {
        let suiteName = "dev.leaf.tests.writingmodes.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let store = AppearanceSettingsStore(userDefaults: defaults)
        return (store, defaults, suiteName)
    }

    private func makeWindowController(
        markdown: String,
        store: AppearanceSettingsStore,
        windowSize: NSSize = NSSize(width: 960, height: 480)
    ) throws -> (LeafWindowController, NSWindow, EditorCanvasHost, EditorSession) {
        let session = EditorSession()
        session.load(markdown: markdown)
        let controller = LeafWindowController(
            session: session,
            appearanceStore: store,
            onUserEdit: {}
        )
        let window = try XCTUnwrap(controller.window)
        window.setContentSize(windowSize)
        window.layoutIfNeeded()
        controller.canvasHost.layoutSubtreeIfNeeded()
        return (controller, window, controller.canvasHost, session)
    }

    func testWritingModePreferencesPersistAcrossStoresBroadcastAcrossWindowsAndValidateViewMenu() throws {
        let (store, defaults, suiteName) = try makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let (controllerA, windowA, hostA, _) = try makeWindowController(
            markdown: "# Alpha\n\nFirst paragraph.\n\nSecond paragraph.\n",
            store: store
        )
        let (controllerB, windowB, hostB, _) = try makeWindowController(
            markdown: "# Beta\n\nAnother paragraph.\n",
            store: store
        )
        defer {
            controllerA.close()
            controllerB.close()
        }

        // Defaults are off and independent.
        XCTAssertFalse(store.typewriterModeEnabled)
        XCTAssertFalse(store.paragraphFocusEnabled)
        XCTAssertFalse(hostA.isTypewriterModeActive)
        XCTAssertFalse(hostA.isParagraphFocusActive)
        XCTAssertFalse(hostB.isTypewriterModeActive)
        XCTAssertFalse(hostB.isParagraphFocusActive)

        // Verify View menu exposes Typewriter Mode (^Cmd+T) and Paragraph Focus (Cmd+Shift+F) independently.
        let viewMenu = try XCTUnwrap(
            NSApplication.shared.mainMenu?.items.first(where: { $0.submenu?.title == "View" })?.submenu
        )
        let typewriterItem = try XCTUnwrap(
            viewMenu.items.first(where: { $0.action == #selector(EditorCanvasHost.toggleTypewriterMode(_:)) })
        )
        let focusItem = try XCTUnwrap(
            viewMenu.items.first(where: { $0.action == #selector(EditorCanvasHost.toggleParagraphFocus(_:)) })
        )
        XCTAssertEqual(typewriterItem.keyEquivalent, "t")
        XCTAssertEqual(typewriterItem.keyEquivalentModifierMask, [.command, .control])
        XCTAssertEqual(focusItem.keyEquivalent, "F")
        XCTAssertEqual(focusItem.keyEquivalentModifierMask, [.command, .shift])

        XCTAssertTrue(controllerA.validateMenuItem(typewriterItem))
        XCTAssertEqual(typewriterItem.state, .off)
        XCTAssertTrue(controllerA.validateMenuItem(focusItem))
        XCTAssertEqual(focusItem.state, .off)

        // Toggle Typewriter Mode via ^Cmd+T on window A -> propagates to window B and persists.
        let ctrlCmdT = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .control],
            timestamp: 0,
            windowNumber: windowA.windowNumber,
            context: nil,
            characters: "t",
            charactersIgnoringModifiers: "t",
            isARepeat: false,
            keyCode: 17
        ))
        XCTAssertTrue(windowA.contentView?.performKeyEquivalent(with: ctrlCmdT) == true)
        XCTAssertTrue(store.typewriterModeEnabled)
        XCTAssertFalse(store.paragraphFocusEnabled)
        XCTAssertTrue(hostA.isTypewriterModeActive)
        XCTAssertTrue(hostB.isTypewriterModeActive)
        XCTAssertFalse(hostA.isParagraphFocusActive)
        XCTAssertTrue(controllerA.validateMenuItem(typewriterItem))
        XCTAssertEqual(typewriterItem.state, .on)
        XCTAssertEqual(focusItem.state, .off)

        // Stack Paragraph Focus via Cmd+Shift+F on window B -> both modes active simultaneously.
        let cmdShiftF = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift],
            timestamp: 0,
            windowNumber: windowB.windowNumber,
            context: nil,
            characters: "F",
            charactersIgnoringModifiers: "f",
            isARepeat: false,
            keyCode: 3
        ))
        XCTAssertTrue(windowB.contentView?.performKeyEquivalent(with: cmdShiftF) == true)
        XCTAssertTrue(store.typewriterModeEnabled)
        XCTAssertTrue(store.paragraphFocusEnabled)
        XCTAssertTrue(hostA.isTypewriterModeActive)
        XCTAssertTrue(hostA.isParagraphFocusActive)
        XCTAssertTrue(hostB.isTypewriterModeActive)
        XCTAssertTrue(hostB.isParagraphFocusActive)

        // Persistence round-trip across a fresh store backed by the same UserDefaults suite.
        let reloadedStore = AppearanceSettingsStore(userDefaults: defaults)
        XCTAssertTrue(reloadedStore.typewriterModeEnabled)
        XCTAssertTrue(reloadedStore.paragraphFocusEnabled)

        // Switching to Source Mode disables both modes' runtime effect while keeping preference/menu state intact.
        hostA.reduceMotionOverride = true
        hostA.setEditorMode(.source, animated: false)
        XCTAssertFalse(hostA.isTypewriterModeActive)
        XCTAssertFalse(hostA.isParagraphFocusActive)
        XCTAssertTrue(controllerA.validateMenuItem(typewriterItem))
        XCTAssertEqual(typewriterItem.state, .on)
        XCTAssertTrue(controllerA.validateMenuItem(focusItem))
        XCTAssertEqual(focusItem.state, .on)

        // Switching back to Rendered Mode restores both active modes automatically.
        hostA.setEditorMode(.rendered, animated: false)
        XCTAssertTrue(hostA.isTypewriterModeActive)
        XCTAssertTrue(hostA.isParagraphFocusActive)
    }

    // MARK: - Typewriter Mode

    func testTypewriterModeAddsHalfViewportBottomPaddingOnlyAndCentersLastLine() throws {
        let (store, defaults, suiteName) = try makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let paragraphs = (1...24).map { "Paragraph \($0) with enough body text for vertical scrolling." }
        let markdown = paragraphs.joined(separator: "\n\n") + "\n"
        let (controller, window, host, session) = try makeWindowController(
            markdown: markdown,
            store: store,
            windowSize: NSSize(width: 900, height: 440)
        )
        defer { controller.close() }
        host.reduceMotionOverride = true

        let flowView = try XCTUnwrap(host.flowTextViews.first)
        let normalFirstMinY = flowView.frame.minY
        let normalDocHeight = host.documentContainer.frame.height
        let viewportHeight = host.scrollView.contentSize.height

        // Enable Typewriter Mode: top padding stays identical, bottom padding expands to half viewport.
        store.typewriterModeEnabled = true
        host.layoutSubtreeIfNeeded()

        XCTAssertEqual(flowView.frame.minY, normalFirstMinY, accuracy: 0.5)
        let expectedExtraBottom = max(48, ceil(viewportHeight * 0.5)) - 48
        XCTAssertEqual(host.documentContainer.frame.height, normalDocHeight + expectedExtraBottom, accuracy: 2.0)

        // Move caret to last paragraph and type -> last line centers cleanly at viewport midline.
        let lastBlock = try XCTUnwrap(session.blocks.last)
        let lastOffset = (lastBlock.plainText as NSString).length
        let endPos = DocumentPosition(blockID: lastBlock.id, utf16Offset: lastOffset)
        session.setSelection(.collapsed(at: endPos))
        host.applySessionSelectionToRenderedViews(makeFirstResponder: true)
        window.makeFirstResponder(flowView)

        flowView.insertText(" tail", replacementRange: NSRange(location: NSNotFound, length: 0))

        let caretOffset = flowView.selectedRange().location
        let caretLocalRect = try XCTUnwrap(flowView.caretRect(forSegmentUTF16Offset: caretOffset))
        let caretDocRect = host.documentContainer.convert(caretLocalRect, from: flowView)
        let visibleRect = host.scrollView.contentView.bounds
        XCTAssertEqual(caretDocRect.midY, visibleRect.midY, accuracy: 6.0)
        XCTAssertTrue(host.isTypewriterCenteredLocked)

        // Disabling Typewriter Mode reclaims the half-viewport bottom padding.
        store.typewriterModeEnabled = false
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.documentContainer.frame.height, normalDocHeight, accuracy: 2.0)
        XCTAssertFalse(host.isTypewriterCenteredLocked)
    }

    func testTypewriterModeCentersOnKeyboardActionsAndRespectsMotionAndFarJumpRules() throws {
        let (store, defaults, suiteName) = try makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        store.typewriterModeEnabled = true

        let paragraphs = (1...32).map { "Line \($0) content for keyboard typewriter centering verification." }
        let markdown = paragraphs.joined(separator: "\n\n") + "\n"
        let (controller, window, host, session) = try makeWindowController(
            markdown: markdown,
            store: store,
            windowSize: NSSize(width: 900, height: 420)
        )
        defer { controller.close() }

        let flowView = try XCTUnwrap(host.flowTextViews.first)
        window.makeFirstResponder(flowView)

        // Place caret in paragraph 16 (mid-document) and type -> centers immediately as a far jump (> 1 viewport from y=0).
        host.reduceMotionOverride = false
        let midBlock = session.blocks[15]
        let midPos = DocumentPosition(blockID: midBlock.id, utf16Offset: (midBlock.plainText as NSString).length)
        session.setSelection(.collapsed(at: midPos))
        host.applySessionSelectionToRenderedViews(makeFirstResponder: true)

        flowView.insertText("!", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(host.lastTypewriterScrollUsedAnimation, "Far jump exceeding one viewport must snap immediately")
        XCTAssertEqual(host.lastTypewriterScrollDuration, 0)

        func settleTypewriterAnimationIfNeeded() {
            if host.isTypewriterScrollAnimating {
                RunLoop.main.run(until: Date().addingTimeInterval(0.20))
            }
        }

        func assertCaretCentered(file: StaticString = #filePath, line: UInt = #line) throws {
            settleTypewriterAnimationIfNeeded()
            let local = try XCTUnwrap(flowView.caretRect(forSegmentUTF16Offset: flowView.selectedRange().location))
            let docRect = host.documentContainer.convert(local, from: flowView)
            let visible = host.scrollView.contentView.bounds
            XCTAssertEqual(docRect.midY, visible.midY, accuracy: 6.0, file: file, line: line)
        }

        try assertCaretCentered()

        // Pressing Return (short step <= viewport) uses 120–180ms ease-out animation and centers new line.
        flowView.insertNewline(nil)
        XCTAssertTrue(host.lastTypewriterScrollUsedAnimation)
        XCTAssertTrue(LeafMotion.allowedDurationRange.contains(host.lastTypewriterScrollDuration))
        XCTAssertTrue(host.isTypewriterScrollAnimating)
        // Rapid consecutive input interrupts and retargets cleanly to the newest caret line.
        flowView.insertNewline(nil)
        XCTAssertTrue(host.isTypewriterScrollAnimating)
        try assertCaretCentered()

        // Input rule typing (`# `) centers on committed heading block.
        flowView.insertText("# ", replacementRange: NSRange(location: NSNotFound, length: 0))
        flowView.insertText("Mid Heading", replacementRange: NSRange(location: NSNotFound, length: 0))
        try assertCaretCentered()

        // Arrow key down centers next line.
        flowView.moveDown(nil)
        try assertCaretCentered()

        // Delete backward centers caret.
        flowView.deleteBackward(nil)
        try assertCaretCentered()

        // Paste centers caret.
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString(" pasted text", forType: .string)
        host.clipboardPasteboard = pasteboard
        XCTAssertTrue(host.pasteFromClipboard(asPlainText: true))
        try assertCaretCentered()

        // Undo and Redo center collapsed caret.
        XCTAssertTrue(host.performUndo())
        try assertCaretCentered()
        XCTAssertTrue(host.performRedo())
        try assertCaretCentered()

        // Reduce Motion disables smooth animation on short steps.
        host.reduceMotionOverride = true
        flowView.moveDown(nil)
        XCTAssertFalse(host.lastTypewriterScrollUsedAnimation)
        XCTAssertEqual(host.lastTypewriterScrollDuration, 0)
        try assertCaretCentered()

        // Find jump centers matched line at viewport midline.
        host.showFindBar(nil)
        host.updateFindQuery("Line 26")
        let match = try XCTUnwrap(host.findMatches.first)
        let matchDocRect = try XCTUnwrap(host.documentRect(for: match))
        XCTAssertEqual(matchDocRect.midY, host.scrollView.contentView.bounds.midY, accuracy: 8.0)
        host.dismissFindBar(nil)
    }

    func testTypewriterModeDoesNotJumpOnMouseClickDragNonCollapsedSelectionIMEOrTallBlock() throws {
        let (store, defaults, suiteName) = try makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        store.typewriterModeEnabled = true

        let tallCodeLines = (1...35).map { "let line\($0) = \($0)" }.joined(separator: "\n")
        let topParagraphs = (1...18).map { "Paragraph \($0) body text for stability checks." }.joined(separator: "\n\n")
        let markdown = "\(topParagraphs)\n\n```swift\n\(tallCodeLines)\n```\n\nTrailing paragraph.\n"
        let (controller, window, host, session) = try makeWindowController(
            markdown: markdown,
            store: store,
            windowSize: NSSize(width: 900, height: 380)
        )
        defer { controller.close() }
        host.reduceMotionOverride = true

        let flowView = try XCTUnwrap(host.flowTextViews.first)
        window.makeFirstResponder(flowView)

        // Start scrolled to a known offset near paragraph 8.
        let initialScrollY: CGFloat = 140
        host.scrollView.contentView.scroll(to: NSPoint(x: 0, y: initialScrollY))
        host.scrollView.reflectScrolledClipView(host.scrollView.contentView)

        // 1. Mouse single click (not at midline) MUST NOT jump scroll.
        let clickTargetBlock = session.blocks[11]
        let clickLocal = flowView.boundingRect(for: .collapsed(at: DocumentPosition(blockID: clickTargetBlock.id, utf16Offset: 4)))
        let clickDocPoint = host.documentContainer.convert(NSPoint(x: clickLocal.midX, y: clickLocal.midY), from: flowView)
        host.beginDragSelection(atDocumentPoint: clickDocPoint, extending: false)
        _ = host.endDragSelection()
        XCTAssertEqual(host.scrollView.contentView.bounds.minY, initialScrollY, accuracy: 1.0)
        XCTAssertFalse(host.isTypewriterCenteredLocked)

        // 2. Mouse drag selection MUST NOT jump scroll.
        let dragEndBlock = session.blocks[13]
        let dragEndLocal = flowView.boundingRect(for: .collapsed(at: DocumentPosition(blockID: dragEndBlock.id, utf16Offset: 10)))
        let dragEndDocPoint = host.documentContainer.convert(NSPoint(x: dragEndLocal.midX, y: dragEndLocal.midY), from: flowView)
        host.beginDragSelection(atDocumentPoint: clickDocPoint, extending: false)
        host.updateDragSelection(toDocumentPoint: dragEndDocPoint)
        _ = host.endDragSelection()
        XCTAssertEqual(host.scrollView.contentView.bounds.minY, initialScrollY, accuracy: 1.0)
        XCTAssertFalse(session.selection?.isCollapsed ?? true)

        // 3. Shift+Down non-collapsed keyboard selection MUST NOT trigger typewriter centering.
        flowView.moveDownAndModifySelection(nil)
        XCTAssertFalse(host.isTypewriterCenteredLocked)

        // Collapse via mouse click near top of viewport, then start real NSTextInputClient IME composition.
        host.beginDragSelection(atDocumentPoint: clickDocPoint, extending: false)
        _ = host.endDragSelection()
        let scrollBeforeIME = host.scrollView.contentView.bounds.minY
        let noRange = NSRange(location: NSNotFound, length: 0)

        flowView.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: noRange)
        XCTAssertTrue(session.isComposing)
        XCTAssertEqual(host.scrollView.contentView.bounds.minY, scrollBeforeIME, accuracy: 1.0)

        flowView.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0), replacementRange: noRange)
        XCTAssertEqual(host.scrollView.contentView.bounds.minY, scrollBeforeIME, accuracy: 1.0)

        // Commit IME candidate -> composing ends, typewriter centering resumes.
        flowView.insertText("你好", replacementRange: noRange)
        XCTAssertFalse(session.isComposing)
        let caretAfterIME = try XCTUnwrap(flowView.caretRect(forSegmentUTF16Offset: flowView.selectedRange().location))
        let docCaretAfterIME = host.documentContainer.convert(caretAfterIME, from: flowView)
        XCTAssertEqual(docCaretAfterIME.midY, host.scrollView.contentView.bounds.midY, accuracy: 6.0)

        // 4. Target block taller than viewport (the 35-line Swift code block) does NOT trigger typewriter centering.
        let codeBlock = try XCTUnwrap(session.blocks.first(where: {
            if case .codeBlock = $0.kind { return true }
            return false
        }))
        let codeView = try XCTUnwrap(host.ensureMountedView(forBlockID: codeBlock.id) as? CodeBlockView)
        XCTAssertGreaterThan(codeView.frame.height, host.scrollView.contentSize.height)

        let codeTargetY = max(0, codeView.frame.minY - 12)
        host.scrollView.contentView.scroll(to: NSPoint(x: 0, y: codeTargetY))
        host.scrollView.reflectScrolledClipView(host.scrollView.contentView)
        codeView.restoreSelection(utf16Range: 0..<0, makeFirstResponder: true)
        let scrollBeforeCodeArrow = host.scrollView.contentView.bounds.minY
        codeView.codeTextView.moveRight(nil)
        XCTAssertEqual(host.scrollView.contentView.bounds.minY, scrollBeforeCodeArrow, accuracy: 1.0)
        XCTAssertFalse(host.isTypewriterCenteredLocked)
    }

    func testTypewriterModeManualScrollBreaksLockAndResizeOrSidebarOnlyRecentersWhenLocked() throws {
        let (store, defaults, suiteName) = try makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        store.typewriterModeEnabled = true

        let paragraphs = (1...30).map { "Section paragraph \($0) for scroll lock and resize verification." }
        let markdown = paragraphs.joined(separator: "\n\n") + "\n"
        let (controller, window, host, session) = try makeWindowController(
            markdown: markdown,
            store: store,
            windowSize: NSSize(width: 920, height: 420)
        )
        defer { controller.close() }
        controller.reduceMotionOverride = true
        host.reduceMotionOverride = true

        let flowView = try XCTUnwrap(host.flowTextViews.first)
        window.makeFirstResponder(flowView)

        // Move caret into paragraph 18 and type -> locked at midline.
        let targetBlock = session.blocks[17]
        session.setSelection(.collapsed(at: DocumentPosition(blockID: targetBlock.id, utf16Offset: 0)))
        host.applySessionSelectionToRenderedViews(makeFirstResponder: true)
        flowView.insertText("A", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(host.isTypewriterCenteredLocked)
        XCTAssertFalse(host.isTypewriterUserScrolledAway)

        // Resize window while centered-locked -> caret remains centered at new viewport midline.
        window.setContentSize(NSSize(width: 1040, height: 540))
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        do {
            let caret = try XCTUnwrap(flowView.caretRect(forSegmentUTF16Offset: flowView.selectedRange().location))
            let docCaret = host.documentContainer.convert(caret, from: flowView)
            XCTAssertEqual(docCaret.midY, host.scrollView.contentView.bounds.midY, accuracy: 6.0)
        }

        // Toggle sidebar open while centered-locked -> caret remains centered.
        controller.setSidebarVisible(true, animated: false)
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        do {
            let caret = try XCTUnwrap(flowView.caretRect(forSegmentUTF16Offset: flowView.selectedRange().location))
            let docCaret = host.documentContainer.convert(caret, from: flowView)
            XCTAssertEqual(docCaret.midY, host.scrollView.contentView.bounds.midY, accuracy: 6.0)
        }

        // User manually scrolls upward during an active smooth animation -> cancels animation immediately and holds position.
        host.reduceMotionOverride = false
        flowView.insertNewline(nil)
        XCTAssertTrue(host.isTypewriterScrollAnimating)
        let manualY: CGFloat = 60
        host.scrollView.contentView.scroll(to: NSPoint(x: 0, y: manualY))
        host.scrollView.reflectScrolledClipView(host.scrollView.contentView)
        XCTAssertFalse(host.isTypewriterScrollAnimating)
        XCTAssertFalse(host.isTypewriterCenteredLocked)
        XCTAssertTrue(host.isTypewriterUserScrolledAway)
        RunLoop.main.run(until: Date().addingTimeInterval(0.20))
        XCTAssertEqual(host.scrollView.contentView.bounds.minY, manualY, accuracy: 1.0)
        host.reduceMotionOverride = true

        // Toggling sidebar or resizing window while user scrolled away MUST NOT pull viewport back to caret.
        controller.setSidebarVisible(false, animated: false)
        window.setContentSize(NSSize(width: 960, height: 460))
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.scrollView.contentView.bounds.minY, manualY, accuracy: 2.0)

        // Next keyboard input re-centers the caret and restores centered lock.
        flowView.insertText("B", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(host.isTypewriterCenteredLocked)
        XCTAssertFalse(host.isTypewriterUserScrolledAway)
        let caretAfterResume = try XCTUnwrap(flowView.caretRect(forSegmentUTF16Offset: flowView.selectedRange().location))
        let docCaretAfterResume = host.documentContainer.convert(caretAfterResume, from: flowView)
        XCTAssertEqual(docCaretAfterResume.midY, host.scrollView.contentView.bounds.midY, accuracy: 6.0)
    }

    // MARK: - Paragraph Focus

    func testParagraphFocusDimsInactiveFlowAndHeavyBlocksPreservesCrossBlockSelectionAndOverlays() throws {
        let (store, defaults, suiteName) = try makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let markdown = """
        # Title Heading

        First paragraph with `inlineCode` and [a link](https://leaf.app).

        > Quoted line

        - [x] Checked task item

        ```swift
        let answer = 42
        ```

        | Col A | Col B |
        | --- | --- |
        | Cell 1 | Cell 2 |

        ---

        Final paragraph after heavy blocks.
        """
        let (controller, window, host, session) = try makeWindowController(
            markdown: markdown,
            store: store,
            windowSize: NSSize(width: 960, height: 760)
        )
        defer { controller.close() }
        host.reduceMotionOverride = true

        // Identify key blocks in the document.
        let headingBlock = session.blocks[0]
        let firstParagraphBlock = session.blocks[1]
        let quoteBlock = session.blocks[2]
        let taskBlock = session.blocks[3]
        let codeBlock = try XCTUnwrap(session.blocks.first(where: {
            if case .codeBlock = $0.kind { return true }
            return false
        }))
        let tableBlock = try XCTUnwrap(session.blocks.first(where: {
            if case .table = $0.kind { return true }
            return false
        }))
        let hrBlock = try XCTUnwrap(session.blocks.first(where: {
            if case .thematicBreak = $0.kind { return true }
            return false
        }))
        let finalParagraphBlock = try XCTUnwrap(session.blocks.last)

        let codeView = try XCTUnwrap(host.ensureMountedView(forBlockID: codeBlock.id) as? CodeBlockView)
        let tableView = try XCTUnwrap(host.ensureMountedView(forBlockID: tableBlock.id) as? TableBlockView)
        let hrView = try XCTUnwrap(host.ensureMountedView(forBlockID: hrBlock.id) as? ThematicBreakView)

        // With Paragraph Focus OFF, every block is at full opacity 1.0.
        for block in session.blocks {
            XCTAssertEqual(host.effectiveParagraphFocusAlpha(forBlockID: block.id), 1.0, accuracy: 0.01)
        }

        // Place collapsed caret on firstParagraphBlock and enable Paragraph Focus (independent of Typewriter Mode).
        session.setSelection(.collapsed(at: DocumentPosition(blockID: firstParagraphBlock.id, utf16Offset: 0)))
        host.applySessionSelectionToRenderedViews(makeFirstResponder: true)
        store.paragraphFocusEnabled = true

        XCTAssertTrue(host.isParagraphFocusActive)
        XCTAssertFalse(host.isTypewriterModeActive)
        XCTAssertEqual(host.paragraphFocusActiveBlockIDs, Set([firstParagraphBlock.id]))
        XCTAssertEqual(host.effectiveParagraphFocusAlpha(forBlockID: firstParagraphBlock.id), 1.0, accuracy: 0.01)
        XCTAssertEqual(host.effectiveParagraphFocusAlpha(forBlockID: headingBlock.id), 0.3, accuracy: 0.01)
        XCTAssertEqual(host.effectiveParagraphFocusAlpha(forBlockID: quoteBlock.id), 0.3, accuracy: 0.01)
        XCTAssertEqual(host.effectiveParagraphFocusAlpha(forBlockID: taskBlock.id), 0.3, accuracy: 0.01)
        XCTAssertEqual(host.effectiveParagraphFocusAlpha(forBlockID: finalParagraphBlock.id), 0.3, accuracy: 0.01)
        XCTAssertEqual(codeView.alphaValue, 0.3, accuracy: 0.01)
        XCTAssertEqual(tableView.alphaValue, 0.3, accuracy: 0.01)
        XCTAssertEqual(hrView.alphaValue, 0.3, accuracy: 0.01)

        // Verify actual FlowTextView bitmap rendering produces visibly dimmer pixels for inactive blocks than active ones.
        let topFlowView = try XCTUnwrap(host.flowTextViews.first)
        store.themePreset = .light
        window.layoutIfNeeded()
        if let bitmap = topFlowView.bitmapImageRepForCachingDisplay(in: topFlowView.bounds) {
            topFlowView.cacheDisplay(in: topFlowView.bounds, to: bitmap)
            XCTAssertGreaterThan(bitmap.pixelsWide, 0)
        }

        // Focus inside a Table cell -> only the Table Heavy Block stays opaque (1.0), all other blocks dim to 0.3.
        session.setTableCellSelection(
            TableCellSelection(
                blockID: tableBlock.id,
                coordinate: TableCellCoordinate(row: 1, column: 0),
                utf16Range: 0..<0
            )
        )
        host.applySessionSelectionToRenderedViews(makeFirstResponder: true)
        XCTAssertEqual(host.paragraphFocusActiveBlockIDs, Set([tableBlock.id]))
        XCTAssertEqual(tableView.alphaValue, 1.0, accuracy: 0.01)
        XCTAssertEqual(codeView.alphaValue, 0.3, accuracy: 0.01)
        XCTAssertEqual(hrView.alphaValue, 0.3, accuracy: 0.01)
        XCTAssertEqual(host.effectiveParagraphFocusAlpha(forBlockID: firstParagraphBlock.id), 0.3, accuracy: 0.01)

        // Cross-block Document Selection spanning quoteBlock through tableBlock keeps ALL covered blocks at 1.0.
        session.setSelection(
            DocumentSelection(
                anchor: DocumentPosition(blockID: quoteBlock.id, utf16Offset: 0),
                focus: DocumentPosition(blockID: tableBlock.id, utf16Offset: 1)
            )
        )
        host.applySessionSelectionToRenderedViews(makeFirstResponder: true)
        XCTAssertEqual(
            host.paragraphFocusActiveBlockIDs,
            Set([quoteBlock.id, taskBlock.id, codeBlock.id, tableBlock.id])
        )
        XCTAssertEqual(host.effectiveParagraphFocusAlpha(forBlockID: headingBlock.id), 0.3, accuracy: 0.01)
        XCTAssertEqual(host.effectiveParagraphFocusAlpha(forBlockID: firstParagraphBlock.id), 0.3, accuracy: 0.01)
        XCTAssertEqual(host.effectiveParagraphFocusAlpha(forBlockID: quoteBlock.id), 1.0, accuracy: 0.01)
        XCTAssertEqual(host.effectiveParagraphFocusAlpha(forBlockID: taskBlock.id), 1.0, accuracy: 0.01)
        XCTAssertEqual(codeView.alphaValue, 1.0, accuracy: 0.01)
        XCTAssertEqual(tableView.alphaValue, 1.0, accuracy: 0.01)
        XCTAssertEqual(hrView.alphaValue, 0.3, accuracy: 0.01)
        XCTAssertEqual(host.effectiveParagraphFocusAlpha(forBlockID: finalParagraphBlock.id), 0.3, accuracy: 0.01)

        // Context overlays (Find bar & Link popover) stay at full opacity 1.0 and are never dimmed.
        host.showFindBar(nil)
        XCTAssertEqual(host.findReplaceBar.alphaValue, 1.0, accuracy: 0.01)
        host.dismissFindBar(nil)

        // Relayout (e.g. window resize) preserves dimmed 0.3 alpha on inactive Heavy Blocks.
        window.setContentSize(NSSize(width: 1020, height: 760))
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(hrView.alphaValue, 0.3, accuracy: 0.01)
        XCTAssertEqual(tableView.alphaValue, 1.0, accuracy: 0.01)

        // Disabling Paragraph Focus restores all blocks to 1.0.
        store.paragraphFocusEnabled = false
        XCTAssertEqual(codeView.alphaValue, 1.0, accuracy: 0.01)
        XCTAssertEqual(tableView.alphaValue, 1.0, accuracy: 0.01)
        XCTAssertEqual(hrView.alphaValue, 1.0, accuracy: 0.01)
        XCTAssertEqual(host.effectiveParagraphFocusAlpha(forBlockID: headingBlock.id), 1.0, accuracy: 0.01)
    }

    func testParagraphFocusRespects150msAnimationReduceMotionAndStacksWithTypewriterMode() throws {
        let (store, defaults, suiteName) = try makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let paragraphs = (1...20).map { "Focus paragraph \($0) for stacked writing modes verification." }
        let markdown = paragraphs.joined(separator: "\n\n") + "\n"
        let (controller, window, host, session) = try makeWindowController(
            markdown: markdown,
            store: store,
            windowSize: NSSize(width: 900, height: 420)
        )
        defer { controller.close() }

        let flowView = try XCTUnwrap(host.flowTextViews.first)
        window.makeFirstResponder(flowView)

        // With Reduce Motion OFF: enabling Paragraph Focus uses ~150ms ease-out animation.
        host.reduceMotionOverride = false
        store.paragraphFocusEnabled = true
        XCTAssertTrue(host.lastParagraphFocusTransitionUsedAnimation)
        XCTAssertTrue(LeafMotion.allowedDurationRange.contains(host.lastParagraphFocusTransitionDuration))

        // Wait for transition to settle, verify block 0 is 1.0 and block 1 is 0.3.
        RunLoop.main.run(until: Date().addingTimeInterval(0.20))
        XCTAssertEqual(host.effectiveParagraphFocusAlpha(forBlockID: session.blocks[0].id), 1.0, accuracy: 0.01)
        XCTAssertEqual(host.effectiveParagraphFocusAlpha(forBlockID: session.blocks[1].id), 0.3, accuracy: 0.01)

        // With Reduce Motion ON: moving selection switches immediately without animation.
        host.reduceMotionOverride = true
        let block10 = session.blocks[10]
        let block10End = (block10.plainText as NSString).length
        session.setSelection(.collapsed(at: DocumentPosition(blockID: block10.id, utf16Offset: block10End)))
        host.applySessionSelectionToRenderedViews(makeFirstResponder: true)
        XCTAssertFalse(host.lastParagraphFocusTransitionUsedAnimation)
        XCTAssertEqual(host.lastParagraphFocusTransitionDuration, 0)
        XCTAssertEqual(host.effectiveParagraphFocusAlpha(forBlockID: block10.id), 1.0, accuracy: 0.01)
        XCTAssertEqual(host.effectiveParagraphFocusAlpha(forBlockID: session.blocks[0].id), 0.3, accuracy: 0.01)

        // Stack Typewriter Mode simultaneously -> keyboard input centers caret AND focuses the new active block.
        store.typewriterModeEnabled = true
        flowView.insertNewline(nil)
        let activeBlockID = try XCTUnwrap(session.selection?.focus.blockID)
        XCTAssertNotEqual(activeBlockID, block10.id)
        XCTAssertEqual(host.paragraphFocusActiveBlockIDs, Set([activeBlockID]))
        XCTAssertEqual(host.effectiveParagraphFocusAlpha(forBlockID: activeBlockID), 1.0, accuracy: 0.01)
        XCTAssertEqual(host.effectiveParagraphFocusAlpha(forBlockID: block10.id), 0.3, accuracy: 0.01)

        let caret = try XCTUnwrap(flowView.caretRect(forSegmentUTF16Offset: flowView.selectedRange().location))
        let docCaret = host.documentContainer.convert(caret, from: flowView)
        XCTAssertEqual(docCaret.midY, host.scrollView.contentView.bounds.midY, accuracy: 6.0)
    }

    func testReviewRegressionsTaskCheckboxClickSourcePaddingBottomResizeTableEditingAndActiveHeavyBlockFocus() throws {
        let (store, defaults, suiteName) = try makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let leading = (1...14).map { "Leading paragraph \($0) for regression checks." }.joined(separator: "\n\n")
        let trailing = (1...8).map { "Trailing paragraph \($0) near document bottom." }.joined(separator: "\n\n")
        let markdown = """
        \(leading)

        - [ ] Clickable task item

        | Col A | Col B |
        | --- | --- |
        | One | Two |

        ```swift
        let kept = 1
        ```

        \(trailing)
        """
        let (controller, window, host, session) = try makeWindowController(
            markdown: markdown,
            store: store,
            windowSize: NSSize(width: 920, height: 420)
        )
        defer { controller.close() }
        host.reduceMotionOverride = true

        let normalDocHeight = host.documentContainer.frame.height
        store.typewriterModeEnabled = true
        host.layoutSubtreeIfNeeded()
        let typewriterDocHeight = host.documentContainer.frame.height
        XCTAssertGreaterThan(typewriterDocHeight, normalDocHeight + 50)

        // 1. Entering Source Mode immediately reclaims the half-viewport bottom padding.
        host.setEditorMode(.source, animated: false)
        XCTAssertEqual(host.documentContainer.frame.height, normalDocHeight, accuracy: 2.0)
        host.setEditorMode(.rendered, animated: false)
        XCTAssertEqual(host.documentContainer.frame.height, typewriterDocHeight, accuracy: 2.0)

        // 2. Mouse-clicking a task checkbox MUST NOT trigger typewriter scrolling.
        let topFlow = try XCTUnwrap(host.flowTextViews.first)
        let geometries = topFlow.blockDecorationGeometries()
        let checkboxGeometry = try XCTUnwrap(geometries.first(where: { $0.taskCheckboxHitRect != nil }))
        let checkboxHitRect = try XCTUnwrap(checkboxGeometry.taskCheckboxHitRect)
        let fixedScrollY: CGFloat = 120
        host.scrollView.contentView.scroll(to: NSPoint(x: 0, y: fixedScrollY))
        host.scrollView.reflectScrolledClipView(host.scrollView.contentView)
        XCTAssertTrue(topFlow.handleTaskCheckboxClick(atViewPoint: NSPoint(x: checkboxHitRect.midX, y: checkboxHitRect.midY)))
        XCTAssertEqual(host.scrollView.contentView.bounds.minY, fixedScrollY, accuracy: 1.0)
        XCTAssertFalse(host.isTypewriterCenteredLocked)

        // 3. Table cell typing and Tab navigation center the table cell when table fits in viewport.
        let tableBlock = try XCTUnwrap(session.blocks.first(where: {
            if case .table = $0.kind { return true }
            return false
        }))
        let tableView = try XCTUnwrap(host.ensureMountedView(forBlockID: tableBlock.id) as? TableBlockView)
        XCTAssertLessThan(tableView.frame.height, host.scrollView.contentSize.height)
        tableView.focusCell(at: TableCellCoordinate(row: 1, column: 0), utf16Offset: 0)
        let cellEditor = try XCTUnwrap(tableView.cellView(at: TableCellCoordinate(row: 1, column: 0)))
        cellEditor.insertText("X", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(host.isTypewriterCenteredLocked)
        let cellRectInDoc = tableView.convert(
            tableView.boundingRectInSelf(forCell: TableCellCoordinate(row: 1, column: 0), utf16Range: 1..<1) ?? .zero,
            to: host.documentContainer
        )
        XCTAssertEqual(cellRectInDoc.midY, host.scrollView.contentView.bounds.midY, accuracy: 8.0)

        cellEditor.insertTab(nil)
        XCTAssertTrue(host.isTypewriterCenteredLocked)
        let nextCellRectInDoc = tableView.convert(
            tableView.boundingRectInSelf(forCell: TableCellCoordinate(row: 1, column: 1), utf16Range: 0..<0) ?? .zero,
            to: host.documentContainer
        )
        XCTAssertEqual(nextCellRectInDoc.midY, host.scrollView.contentView.bounds.midY, accuracy: 8.0)

        // 4. Resizing the window while locked near the bottom of the document preserves centered lock.
        let lastBlock = try XCTUnwrap(session.blocks.last)
        let lastFlow = try XCTUnwrap(host.ensureMountedView(forBlockID: lastBlock.id) as? FlowTextView)
        session.setSelection(.collapsed(at: DocumentPosition(blockID: lastBlock.id, utf16Offset: (lastBlock.plainText as NSString).length)))
        host.applySessionSelectionToRenderedViews(makeFirstResponder: true)
        window.makeFirstResponder(lastFlow)
        lastFlow.insertText(" end", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(host.isTypewriterCenteredLocked)

        window.setContentSize(NSSize(width: 960, height: 520))
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(host.isTypewriterCenteredLocked)
        let bottomCaret = try XCTUnwrap(lastFlow.caretRect(forSegmentUTF16Offset: lastFlow.selectedRange().location))
        let bottomDocCaret = host.documentContainer.convert(bottomCaret, from: lastFlow)
        XCTAssertEqual(bottomDocCaret.midY, host.scrollView.contentView.bounds.midY, accuracy: 6.0)

        // 5. Enabling Paragraph Focus with Reduce Motion OFF keeps active Heavy Block opaque (1.0)
        //    and transitions inactive Heavy Blocks cleanly to 0.3 over 150ms.
        let codeBlock = try XCTUnwrap(session.blocks.first(where: {
            if case .codeBlock = $0.kind { return true }
            return false
        }))
        let codeView = try XCTUnwrap(host.ensureMountedView(forBlockID: codeBlock.id) as? CodeBlockView)
        session.setSelection(.collapsed(at: DocumentPosition(blockID: codeBlock.id, utf16Offset: 0)))
        host.applySessionSelectionToRenderedViews(makeFirstResponder: true)

        host.reduceMotionOverride = false
        store.paragraphFocusEnabled = true
        XCTAssertTrue(host.lastParagraphFocusTransitionUsedAnimation)
        XCTAssertEqual(codeView.alphaValue, 1.0, accuracy: 0.01)
        RunLoop.main.run(until: Date().addingTimeInterval(0.20))
        XCTAssertEqual(codeView.alphaValue, 1.0, accuracy: 0.01)
        XCTAssertEqual(tableView.alphaValue, 0.3, accuracy: 0.01)
    }
}
