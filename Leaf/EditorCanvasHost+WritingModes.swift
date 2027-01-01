import AppKit
import LeafCore
import QuartzCore

extension EditorCanvasHost {
    var isTypewriterModeActive: Bool {
        appearanceStore.typewriterModeEnabled && session.mode == .rendered
    }

    var isParagraphFocusActive: Bool {
        appearanceStore.paragraphFocusEnabled && session.mode == .rendered
    }

    var isTypewriterScrollAnimating: Bool {
        typewriterScrollAnimator.isRunning
    }

    func handleWritingModeKeyEquivalent(_ event: NSEvent) -> Bool {
        if event.isCommandControlT {
            toggleTypewriterMode(nil)
            return true
        }
        if event.isCommandShiftF {
            toggleParagraphFocus(nil)
            return true
        }
        return false
    }

    @objc func toggleTypewriterMode(_ sender: Any?) {
        appearanceStore.typewriterModeEnabled.toggle()
    }

    @objc func toggleParagraphFocus(_ sender: Any?) {
        appearanceStore.paragraphFocusEnabled.toggle()
    }

    // MARK: - Typewriter Mode Layout & Scroll Arbitration

    internal func effectiveBottomPadding(viewportHeight: CGFloat) -> CGFloat {
        guard isTypewriterModeActive else { return bottomPadding }
        return max(bottomPadding, ceil(viewportHeight * 0.5))
    }

    internal func performLayoutOrProgrammaticScroll(toY targetY: CGFloat) {
        let visibleX = scrollView.contentView.bounds.minX
        let previousAdjusting = isAdjustingScrollForLayout
        isAdjustingScrollForLayout = true
        scrollView.contentView.scroll(to: NSPoint(x: visibleX, y: targetY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        lastObservedScrollY = scrollView.contentView.bounds.minY
        isAdjustingScrollForLayout = previousAdjusting
    }

    internal func stopTypewriterAnimation() {
        typewriterScrollAnimator.stop()
        typewriterAnimationTargetY = nil
    }

    internal func handleUserManualScroll() {
        stopTypewriterAnimation()
        isTypewriterCenteredLocked = false
        if isTypewriterModeActive {
            isTypewriterUserScrolledAway = true
        }
    }

    internal func cancelTypewriterScrollAndClearLock() {
        stopTypewriterAnimation()
        isTypewriterCenteredLocked = false
        isTypewriterUserScrolledAway = false
    }

    internal func activeCollapsedCaretBlockID() -> BlockID? {
        if let cellSel = session.activeTableCellSelection {
            return cellSel.isCollapsed ? cellSel.blockID : nil
        }
        if let sel = session.selection {
            return sel.isCollapsed ? sel.focus.blockID : nil
        }
        return nil
    }

    internal func isBlockTallerThanViewport(_ blockID: BlockID) -> Bool {
        let viewportHeight = scrollView.contentSize.height > 0 ? scrollView.contentSize.height : bounds.height
        guard viewportHeight > 1 else { return false }
        guard let blockHeight = renderedHeight(forBlockID: blockID) else { return false }
        return blockHeight > viewportHeight
    }

    private func renderedHeight(forBlockID blockID: BlockID) -> CGFloat? {
        for item in canvasItems {
            switch item {
            case .flowSegment(let segment):
                guard segment.blocks.contains(where: { $0.id == blockID }) else { continue }
                if let flowView = mountedViews[segment.id] as? FlowTextView,
                   let rect = flowView.blockBoundingRect(for: blockID) {
                    return rect.height
                }
                return nil
            case .heavyBlock(let block):
                guard block.id == blockID else { continue }
                if let view = mountedViews[item.id] {
                    return view.frame.height
                }
                return itemFrames[item.id]?.height
            }
        }
        return nil
    }

    internal func documentRectForCollapsedCaret() -> (rect: NSRect, blockID: BlockID)? {
        if let cellSel = session.activeTableCellSelection {
            guard cellSel.isCollapsed,
                  let tableView = ensureMountedView(forBlockID: cellSel.blockID) as? TableBlockView,
                  let localRect = tableView.boundingRectInSelf(
                      forCell: cellSel.coordinate,
                      utf16Range: cellSel.utf16Range
                  ) else {
                return nil
            }
            return (tableView.convert(localRect, to: documentContainer), cellSel.blockID)
        }

        guard let sel = session.selection, sel.isCollapsed else { return nil }
        let focus = sel.focus

        for item in canvasItems {
            switch item {
            case .flowSegment(let segment):
                guard segment.blocks.contains(where: { $0.id == focus.blockID }),
                      let flowView = ensureMountedView(for: item) as? FlowTextView,
                      let segOffset = segment.segmentUTF16Offset(for: focus),
                      let localRect = flowView.caretRect(
                          forSegmentUTF16Offset: segOffset,
                          useUpstreamAffinity: flowView.selectionAffinity == .upstream
                      ) else {
                    continue
                }
                return (flowView.convert(localRect, to: documentContainer), focus.blockID)

            case .heavyBlock(let block):
                guard block.id == focus.blockID,
                      let mounted = ensureMountedView(for: item) else {
                    continue
                }
                if let codeView = mounted as? CodeBlockView {
                    let localRect = codeView.codeTextView.caretRect(at: focus.utf16Offset)
                    return (codeView.codeTextView.convert(localRect, to: documentContainer), block.id)
                }
                if let htmlView = mounted as? HTMLBlockView {
                    let localRect = htmlView.boundingRectInSelf(forUTF16Range: focus.utf16Offset..<focus.utf16Offset)
                    return (htmlView.convert(localRect, to: documentContainer), block.id)
                }
                if let mermaidView = mounted as? MermaidBlockView {
                    let localRect = mermaidView.boundingRectInSelf(forUTF16Range: focus.utf16Offset..<focus.utf16Offset)
                    return (mermaidView.convert(localRect, to: documentContainer), block.id)
                }
                return (mounted.frame, block.id)
            }
        }
        return nil
    }

    internal func revealCollapsedCaretForKeyboardAction(animated: Bool) {
        guard isTypewriterModeActive else { return }
        guard !session.isComposing && !isAnyTextViewComposing() else { return }
        guard let (docRect, blockID) = documentRectForCollapsedCaret() else {
            // Non-collapsed selection (e.g. Undo restoring a range) must not center.
            stopTypewriterAnimation()
            isTypewriterCenteredLocked = false
            return
        }
        if !revealCaretRectWithTypewriterIfEligible(
            docRect: docRect,
            targetBlockID: blockID,
            animated: animated
        ) {
            ensureDocumentRectVisible(docRect)
        }
    }

    internal func recenterTypewriterCaretIfLockedAfterViewportChange() {
        guard isTypewriterModeActive,
              isTypewriterCenteredLocked,
              !isTypewriterUserScrolledAway,
              !session.isComposing,
              !isAnyTextViewComposing() else {
            return
        }
        guard let (docRect, blockID) = documentRectForCollapsedCaret() else { return }
        _ = revealCaretRectWithTypewriterIfEligible(
            docRect: docRect,
            targetBlockID: blockID,
            animated: false
        )
    }

    /// Attempts to center `docRect.midY` at the viewport's vertical midline when Typewriter Mode is active
    /// and all non-disturbance boundaries allow it. Returns `true` when Typewriter Mode handled scrolling,
    /// or `false` when the caller should fall back to standard `ensureDocumentRectVisible`.
    @discardableResult
    internal func revealCaretRectWithTypewriterIfEligible(
        docRect: NSRect,
        targetBlockID: BlockID?,
        animated: Bool,
        allowNonCollapsedSelection: Bool = false
    ) -> Bool {
        guard isTypewriterModeActive else { return false }
        guard !session.isComposing && !isAnyTextViewComposing() else { return false }

        if !allowNonCollapsedSelection {
            if let cellSel = session.activeTableCellSelection {
                guard cellSel.isCollapsed else {
                    stopTypewriterAnimation()
                    isTypewriterCenteredLocked = false
                    return false
                }
            } else if let sel = session.selection {
                guard sel.isCollapsed else {
                    stopTypewriterAnimation()
                    isTypewriterCenteredLocked = false
                    return false
                }
            }
        }

        let viewportHeight = scrollView.contentSize.height
        guard viewportHeight > 1 else { return false }

        if let targetBlockID, isBlockTallerThanViewport(targetBlockID) {
            stopTypewriterAnimation()
            isTypewriterCenteredLocked = false
            return false
        }
        if docRect.height > viewportHeight {
            stopTypewriterAnimation()
            isTypewriterCenteredLocked = false
            return false
        }

        let maxY = max(0, documentContainer.frame.height - viewportHeight)
        let targetY = max(0, min(docRect.midY - viewportHeight * 0.5, maxY))
        let currentY = scrollView.contentView.bounds.minY
        let distance = abs(targetY - currentY)

        isTypewriterUserScrolledAway = false
        isTypewriterCenteredLocked = true
        lastTypewriterScrollTargetY = targetY

        guard distance > 0.5 else {
            stopTypewriterAnimation()
            lastTypewriterScrollUsedAnimation = false
            lastTypewriterScrollDuration = 0
            return true
        }

        let isFarJump = distance > viewportHeight
        let useAnimation = animated && !shouldReduceMotion() && !isFarJump
        lastTypewriterScrollUsedAnimation = useAnimation
        lastTypewriterScrollDuration = useAnimation ? LeafMotion.standardDuration : 0

        if useAnimation {
            typewriterAnimationStartY = currentY
            typewriterAnimationTargetY = targetY
            typewriterScrollAnimator.start(
                duration: LeafMotion.standardDuration,
                onFrame: { [weak self] eased in
                    guard let self,
                          self.isTypewriterModeActive,
                          !self.isTypewriterUserScrolledAway,
                          let target = self.typewriterAnimationTargetY else {
                        self?.stopTypewriterAnimation()
                        return
                    }
                    let maxY = max(0, self.documentContainer.frame.height - self.scrollView.contentSize.height)
                    let clampedTarget = max(0, min(target, maxY))
                    let nextY = self.typewriterAnimationStartY + (clampedTarget - self.typewriterAnimationStartY) * eased
                    self.applyTypewriterScrollY(nextY)
                },
                onComplete: { [weak self] in
                    self?.typewriterAnimationTargetY = nil
                }
            )
        } else {
            stopTypewriterAnimation()
            applyTypewriterScrollY(targetY)
        }
        return true
    }

    private func applyTypewriterScrollY(_ y: CGFloat) {
        let visibleX = scrollView.contentView.bounds.minX
        isProgrammaticCanvasScrolling = true
        scrollView.contentView.scroll(to: NSPoint(x: visibleX, y: y))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        lastObservedScrollY = scrollView.contentView.bounds.minY
        isProgrammaticCanvasScrolling = false
    }

    // MARK: - Paragraph Focus State & Dimming Synchronization

    internal func computeActiveParagraphFocusBlockIDs() -> Set<BlockID> {
        if let cellSel = session.activeTableCellSelection {
            return [cellSel.blockID]
        }
        if let sel = session.selection {
            let blocks = session.blocks
            if let anchorIdx = blocks.firstIndex(where: { $0.id == sel.anchor.blockID }),
               let focusIdx = blocks.firstIndex(where: { $0.id == sel.focus.blockID }) {
                let lower = min(anchorIdx, focusIdx)
                let upper = max(anchorIdx, focusIdx)
                return Set(blocks[lower...upper].map(\.id))
            }
            return [sel.focus.blockID]
        }
        if let first = session.blocks.first {
            return [first.id]
        }
        return []
    }

    /// Returns the view's steady-state alpha reflecting the last synced Paragraph Focus state,
    /// so intermediate layout passes before `syncParagraphFocus` never prematurely snap Heavy Block alphas.
    internal func targetViewAlpha(for item: CanvasItem) -> CGFloat {
        guard lastSyncedParagraphFocusActive else { return 1.0 }
        switch item {
        case .flowSegment:
            // Flow Segments dim per-block inside LeafTextLayoutFragment so active blocks stay opaque.
            return 1.0
        case .heavyBlock(let block):
            return paragraphFocusActiveBlockIDs.contains(block.id) ? 1.0 : Self.paragraphFocusDimmedAlpha
        }
    }

    internal func syncParagraphFocusForMountedView(_ view: NSView, item: CanvasItem) {
        let active = lastSyncedParagraphFocusActive
        switch item {
        case .flowSegment:
            if let flowView = view as? FlowTextView {
                flowView.setParagraphFocus(
                    enabled: active,
                    activeBlockIDs: paragraphFocusActiveBlockIDs,
                    animated: false
                )
            }
        case .heavyBlock:
            view.alphaValue = targetViewAlpha(for: item)
        }
    }

    internal func syncParagraphFocus(animated: Bool, forceSync: Bool = false) {
        let active = isParagraphFocusActive
        let nextActiveBlockIDs = active ? computeActiveParagraphFocusBlockIDs() : []
        let stateChanged = (active != lastSyncedParagraphFocusActive) || (nextActiveBlockIDs != paragraphFocusActiveBlockIDs)

        paragraphFocusActiveBlockIDs = nextActiveBlockIDs
        lastSyncedParagraphFocusActive = active

        guard stateChanged || forceSync else {
            return
        }

        let useAnimation = animated && stateChanged && !shouldReduceMotion()
        if stateChanged {
            lastParagraphFocusTransitionUsedAnimation = useAnimation
            lastParagraphFocusTransitionDuration = useAnimation ? LeafMotion.standardDuration : 0
        }

        var heavyTransitions: [(NSView, CGFloat)] = []
        for item in canvasItems {
            guard let view = mountedViews[item.id] else { continue }
            switch item {
            case .flowSegment:
                if let flowView = view as? FlowTextView {
                    flowView.setParagraphFocus(
                        enabled: active,
                        activeBlockIDs: nextActiveBlockIDs,
                        animated: useAnimation,
                        duration: LeafMotion.standardDuration
                    )
                }
            case .heavyBlock:
                let targetAlpha = targetViewAlpha(for: item)
                if abs(view.alphaValue - targetAlpha) > 0.005 {
                    heavyTransitions.append((view, targetAlpha))
                }
            }
        }

        guard !heavyTransitions.isEmpty else { return }
        if useAnimation {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = LeafMotion.standardDuration
                ctx.allowsImplicitAnimation = true
                ctx.timingFunction = LeafMotion.easeOutTimingFunction
                for (view, targetAlpha) in heavyTransitions {
                    view.animator().alphaValue = targetAlpha
                }
            }
        } else {
            for (view, targetAlpha) in heavyTransitions {
                view.alphaValue = targetAlpha
            }
        }
    }

    func effectiveParagraphFocusAlpha(forBlockID blockID: BlockID) -> CGFloat {
        guard isParagraphFocusActive else { return 1.0 }
        for item in canvasItems {
            switch item {
            case .flowSegment(let segment):
                if segment.blocks.contains(where: { $0.id == blockID }) {
                    if let flowView = mountedViews[segment.id] as? FlowTextView {
                        return flowView.effectiveParagraphFocusAlpha(for: blockID)
                    }
                    return paragraphFocusActiveBlockIDs.contains(blockID) ? 1.0 : Self.paragraphFocusDimmedAlpha
                }
            case .heavyBlock(let block):
                if block.id == blockID {
                    if let view = mountedViews[item.id] {
                        return view.alphaValue
                    }
                    return paragraphFocusActiveBlockIDs.contains(blockID) ? 1.0 : Self.paragraphFocusDimmedAlpha
                }
            }
        }
        return 1.0
    }
}
