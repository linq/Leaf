import AppKit
import LeafCore
import QuartzCore

extension EditorCanvasHost {
    // MARK: - Find & Replace Bar Setup

    internal func ensureFindReplaceBar() -> FindReplaceBarView {
        if let existing = _findReplaceBar {
            return existing
        }
        let bar = FindReplaceBarView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.isHidden = !isFindBarVisible
        bar.reduceMotionProvider = { [weak self] in
            self?.shouldReduceMotion() ?? false
        }
        bar.onQueryChanged = { [weak self] query in
            self?.handleFindQueryChanged(query)
        }
        bar.onCaseSensitiveChanged = { [weak self] sensitive in
            self?.setFindCaseSensitive(sensitive)
        }
        bar.onReplaceExpandedChanged = { [weak self] expanded in
            self?.isReplaceBarExpanded = expanded
        }
        bar.onFindNext = { [weak self] in
            self?.findNext(nil)
        }
        bar.onFindPrevious = { [weak self] in
            self?.findPrevious(nil)
        }
        bar.onReplaceCurrent = { [weak self] in
            self?.replaceCurrentFindMatch()
        }
        bar.onReplaceAll = { [weak self] in
            self?.replaceAllFindMatches()
        }
        bar.onDismiss = { [weak self] in
            self?.dismissFindBar(nil)
        }
        bar.applyAppearance(palette: themePalette)
        addSubview(bar)

        let topAnchorTarget = (isExternalChangeBannerVisible ? _externalChangeBanner?.bottomAnchor : nil)
            ?? safeAreaLayoutGuide.topAnchor
        let topConstraint = bar.topAnchor.constraint(
            equalTo: topAnchorTarget,
            constant: 8
        )
        findBarTopConstraint = topConstraint

        let preferredWidth = bar.widthAnchor.constraint(equalToConstant: FindReplaceBarView.barWidth)
        preferredWidth.priority = .defaultHigh

        NSLayoutConstraint.activate([
            topConstraint,
            bar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            bar.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 16),
            preferredWidth
        ])
        _findReplaceBar = bar
        return bar
    }

    internal func updateFindBarTopAnchorForBannerVisibility() {
        guard let bar = _findReplaceBar else { return }
        findBarTopConstraint?.isActive = false
        if isExternalChangeBannerVisible, let banner = _externalChangeBanner {
            findBarTopConstraint = bar.topAnchor.constraint(
                equalTo: banner.bottomAnchor,
                constant: 8
            )
        } else {
            findBarTopConstraint = bar.topAnchor.constraint(
                equalTo: safeAreaLayoutGuide.topAnchor,
                constant: 8
            )
        }
        findBarTopConstraint?.isActive = true
    }

    // MARK: - Find & Replace Actions (Menu & Keyboard Shortcuts)

    func handleFindKeyEquivalent(_ event: NSEvent) -> Bool {
        if event.isCommandF {
            showFindBar(nil)
            return true
        }
        if event.isCommandOptionF {
            showFindAndReplaceBar(nil)
            return true
        }
        let hasActiveQuery = _findReplaceBar.map { !$0.query.isEmpty } ?? false
        if event.isCommandG, isFindBarVisible || hasActiveQuery {
            findNext(nil)
            return true
        }
        if event.isCommandShiftG, isFindBarVisible || hasActiveQuery {
            findPrevious(nil)
            return true
        }
        if event.isEscape && isFindBarVisible && !session.isComposing && !isAnyTextViewComposing() {
            dismissFindBar(nil)
            return true
        }
        return false
    }

    @objc func showFindBar(_ sender: Any?) {
        presentFindBar(expandReplace: isFindBarVisible ? isReplaceBarExpanded : false, preferReplaceFocus: false)
    }

    @objc func showFindAndReplaceBar(_ sender: Any?) {
        presentFindBar(expandReplace: true, preferReplaceFocus: true)
    }

    @objc func dismissFindBar(_ sender: Any?) {
        guard isFindBarVisible else { return }
        let activeMatch: FindMatch? = {
            guard let idx = currentFindMatchIndex, idx >= 0, idx < findMatches.count else { return nil }
            return findMatches[idx]
        }()

        isFindBarVisible = false
        clearAllFindHighlights()

        findBarTransitionToken &+= 1
        let token = findBarTransitionToken
        let useAnimation = !shouldReduceMotion()

        if useAnimation {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = FindReplaceBarView.transitionDuration
                ctx.allowsImplicitAnimation = true
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                findReplaceBar.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.findBarTransitionToken == token, !self.isFindBarVisible else { return }
                    self.findReplaceBar.isHidden = true
                    self.findReplaceBar.alphaValue = 1
                }
            })
        } else {
            findReplaceBar.isHidden = true
            findReplaceBar.alphaValue = 1
        }

        restoreCanvasFocusAfterDismissingFindBar(activeMatch: activeMatch)
    }

    @objc func findNext(_ sender: Any?) {
        stepFindMatch(backwards: false)
    }

    @objc func findPrevious(_ sender: Any?) {
        stepFindMatch(backwards: true)
    }

    func updateFindQuery(_ query: String) {
        findReplaceBar.query = query
        handleFindQueryChanged(query)
    }

    func updateReplaceText(_ replacement: String) {
        findReplaceBar.replacementText = replacement
    }

    func setFindCaseSensitive(_ sensitive: Bool) {
        findOptions.isCaseSensitive = sensitive
        findReplaceBar.setCaseSensitive(sensitive)
        guard isFindBarVisible else { return }
        refreshFindMatches(preserveActiveMatch: false, scrollToActive: true)
    }

    // MARK: - Single & Bulk Replace

    @discardableResult
    func replaceCurrentFindMatch() -> Int {
        guard isFindBarVisible, !session.isComposing && !isAnyTextViewComposing() else { return 0 }
        let query = findReplaceBar.query
        guard !query.isEmpty,
              let idx = currentFindMatchIndex,
              idx >= 0,
              idx < findMatches.count else {
            return 0
        }

        let match = findMatches[idx]
        let replacement = findReplaceBar.replacementText

        if session.mode == .source {
            guard match.location == .sourceBuffer else { return 0 }
            let didReplace = sourceEditorView.replaceUTF16Ranges([match.utf16Range], with: replacement)
            let afterOffset = match.utf16Range.lowerBound + (replacement as NSString).length
            let remaining = session.findMatches(for: query, options: findOptions)
            findMatches = remaining
            currentFindMatchIndex = session.nextFindMatchIndex(
                afterSourceUTF16Offset: afterOffset,
                in: remaining
            )
            if didReplace {
                findReplaceBar.clearFieldEditorUndoHistory()
            }
            syncFindHighlightsAndStatus(scrollToActive: true)
            return didReplace ? 1 : 0
        }

        let result = session.replaceMatch(match, with: replacement, query: query, options: findOptions)
        if result.replacedCount > 0 {
            reloadFromSession(caretPosition: nil, animated: false, suppressImplicitAnimation: true)
            findReplaceBar.clearFieldEditorUndoHistory()
            onUserEdit?()
        }
        findMatches = result.remainingMatches
        currentFindMatchIndex = result.nextMatchIndex
        syncFindHighlightsAndStatus(scrollToActive: true)
        return result.replacedCount
    }

    @discardableResult
    func replaceAllFindMatches() -> Int {
        guard isFindBarVisible, !session.isComposing && !isAnyTextViewComposing() else { return 0 }
        let query = findReplaceBar.query
        guard !query.isEmpty else { return 0 }
        let replacement = findReplaceBar.replacementText

        if session.mode == .source {
            let matches = session.findMatches(for: query, options: findOptions)
            guard !matches.isEmpty else { return 0 }
            let nsSource = sourceEditorView.textView.string as NSString
            let changedRanges = matches.map(\.utf16Range).filter { range in
                let nsRange = NSRange(location: range.lowerBound, length: range.count)
                return NSMaxRange(nsRange) <= nsSource.length && nsSource.substring(with: nsRange) != replacement
            }
            guard !changedRanges.isEmpty,
                  sourceEditorView.replaceUTF16Ranges(changedRanges, with: replacement) else {
                return 0
            }
            findReplaceBar.clearFieldEditorUndoHistory()
            let remaining = session.findMatches(for: query, options: findOptions)
            findMatches = remaining
            currentFindMatchIndex = remaining.isEmpty ? nil : 0
            syncFindHighlightsAndStatus(scrollToActive: !remaining.isEmpty)
            return changedRanges.count
        }

        let result = session.replaceAll(matching: query, with: replacement, options: findOptions)
        if result.replacedCount > 0 {
            reloadFromSession(caretPosition: nil, animated: false, suppressImplicitAnimation: true)
            findReplaceBar.clearFieldEditorUndoHistory()
            onUserEdit?()
        }
        findMatches = result.remainingMatches
        currentFindMatchIndex = result.nextMatchIndex
        syncFindHighlightsAndStatus(scrollToActive: currentFindMatchIndex != nil)
        return result.replacedCount
    }

    // MARK: - Live Synchronization & Highlights

    internal func refreshFindMatchesIfVisible(scrollToActive: Bool = false) {
        guard isFindBarVisible else { return }
        refreshFindMatches(preserveActiveMatch: true, scrollToActive: scrollToActive)
    }

    internal func syncFindHighlights() {
        guard isFindBarVisible else {
            clearAllFindHighlights()
            return
        }

        if session.mode == .source {
            clearRenderedFindHighlights()
            let ranges = findMatches.compactMap { match -> Range<Int>? in
                guard match.location == .sourceBuffer else { return nil }
                return match.utf16Range
            }
            let activeRange: Range<Int>? = {
                guard let idx = currentFindMatchIndex, idx >= 0, idx < findMatches.count,
                      findMatches[idx].location == .sourceBuffer else {
                    return nil
                }
                return findMatches[idx].utf16Range
            }()
            sourceEditorView.setFindHighlights(ranges: ranges, activeRange: activeRange)
            return
        }

        _sourceEditorView?.setFindHighlights(ranges: [], activeRange: nil)

        var codeRangesByBlock: [BlockID: FindHighlightSet] = [:]
        var tableHighlightsByBlock: [BlockID: [TableCellCoordinate: FindHighlightSet]] = [:]

        for (index, match) in findMatches.enumerated() {
            let isActive = (currentFindMatchIndex == index)
            switch match.location {
            case .sourceBuffer:
                break
            case .block(let blockID):
                var entry = codeRangesByBlock[blockID] ?? .empty
                entry.ranges.append(match.utf16Range)
                if isActive {
                    entry.activeRange = match.utf16Range
                }
                codeRangesByBlock[blockID] = entry
            case .tableCell(let blockID, let coordinate):
                var cellMap = tableHighlightsByBlock[blockID] ?? [:]
                var entry = cellMap[coordinate] ?? .empty
                entry.ranges.append(match.utf16Range)
                if isActive {
                    entry.activeRange = match.utf16Range
                }
                cellMap[coordinate] = entry
                tableHighlightsByBlock[blockID] = cellMap
            }
        }

        for item in canvasItems {
            switch item {
            case .flowSegment(let segment):
                guard let flowView = mountedViews[segment.id] as? FlowTextView else { continue }
                let projected = session.flowSegmentFindRanges(
                    for: segment,
                    matches: findMatches,
                    currentMatchIndex: currentFindMatchIndex
                )
                flowView.setFindHighlights(ranges: projected.allRanges, activeRange: projected.activeRange)

            case .heavyBlock(let block):
                if let codeView = mountedViews[item.id] as? CodeBlockView {
                    let entry = codeRangesByBlock[block.id] ?? .empty
                    codeView.setFindHighlights(ranges: entry.ranges, activeRange: entry.activeRange)
                } else if let htmlView = mountedViews[item.id] as? HTMLBlockView {
                    let entry = codeRangesByBlock[block.id] ?? .empty
                    htmlView.setFindHighlights(ranges: entry.ranges, activeRange: entry.activeRange)
                } else if let mermaidView = mountedViews[item.id] as? MermaidBlockView {
                    let entry = codeRangesByBlock[block.id] ?? .empty
                    mermaidView.setFindHighlights(ranges: entry.ranges, activeRange: entry.activeRange)
                } else if let tableView = mountedViews[item.id] as? TableBlockView {
                    let cellMap = tableHighlightsByBlock[block.id] ?? [:]
                    tableView.setFindHighlights(cellMap)
                }
            }
        }
    }

    internal func validateFindMenuAction(_ action: Selector?) -> Bool? {
        guard let action else { return nil }
        if action == #selector(showFindBar(_:)) || action == #selector(showFindAndReplaceBar(_:)) {
            return true
        }
        if action == #selector(findNext(_:)) || action == #selector(findPrevious(_:)) {
            return _findReplaceBar.map { !$0.query.isEmpty } ?? false
        }
        return nil
    }

    // MARK: - Private Implementation

    private func presentFindBar(expandReplace: Bool, preferReplaceFocus: Bool) {
        dismissLinkPopover()
        dismissImagePopover(restoreFocus: false)

        let wasVisible = isFindBarVisible
        if !wasVisible {
            if let currentResponder = window?.firstResponder,
               let responderView = currentResponder as? NSView,
               responderView.isDescendant(of: self),
               !responderView.isDescendant(of: findReplaceBar) {
                preFindResponder = currentResponder
            }
            if findReplaceBar.query.isEmpty, let seed = singleLineSelectionSeedForFind() {
                findReplaceBar.query = seed
            }
        }

        isFindBarVisible = true
        isReplaceBarExpanded = expandReplace
        findReplaceBar.setReplaceExpanded(expandReplace, animated: wasVisible)

        findBarTransitionToken &+= 1
        let useAnimation = !wasVisible && !shouldReduceMotion()
        findReplaceBar.isHidden = false
        if useAnimation {
            findReplaceBar.alphaValue = 0
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = FindReplaceBarView.transitionDuration
                ctx.allowsImplicitAnimation = true
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                findReplaceBar.animator().alphaValue = 1
            }
        } else {
            findReplaceBar.alphaValue = 1
        }

        refreshFindMatches(preserveActiveMatch: wasVisible, scrollToActive: !findReplaceBar.query.isEmpty)

        if preferReplaceFocus && expandReplace && !findReplaceBar.query.isEmpty {
            findReplaceBar.focusReplaceField(selectAll: true)
        } else {
            findReplaceBar.focusFindField(selectAll: true)
        }
    }

    private func handleFindQueryChanged(_ query: String) {
        refreshFindMatches(preserveActiveMatch: false, scrollToActive: true)
    }

    private func stepFindMatch(backwards: Bool) {
        let query = findReplaceBar.query
        let wasVisible = isFindBarVisible
        if !wasVisible {
            if query.isEmpty {
                showFindBar(nil)
                return
            }
            presentFindBar(expandReplace: isReplaceBarExpanded, preferReplaceFocus: false)
            if !backwards {
                return
            }
        }
        guard !query.isEmpty else {
            findMatches = []
            currentFindMatchIndex = nil
            syncFindHighlightsAndStatus(scrollToActive: false)
            return
        }
        let matches = session.findMatches(for: query, options: findOptions)
        findMatches = matches
        currentFindMatchIndex = session.nextFindMatchIndex(
            from: currentFindMatchIndex,
            in: matches,
            backwards: backwards
        )
        syncFindHighlightsAndStatus(scrollToActive: true)
    }

    private func refreshFindMatches(preserveActiveMatch: Bool, scrollToActive: Bool) {
        let query = findReplaceBar.query
        guard !query.isEmpty else {
            findMatches = []
            currentFindMatchIndex = nil
            syncFindHighlightsAndStatus(scrollToActive: false)
            return
        }

        let previousMatch: FindMatch? = {
            guard preserveActiveMatch,
                  let idx = currentFindMatchIndex,
                  idx >= 0,
                  idx < findMatches.count else {
                return nil
            }
            return findMatches[idx]
        }()

        let updatedMatches = session.findMatches(for: query, options: findOptions)
        findMatches = updatedMatches

        if updatedMatches.isEmpty {
            currentFindMatchIndex = nil
        } else if let previousMatch, let exactIndex = updatedMatches.firstIndex(of: previousMatch) {
            currentFindMatchIndex = exactIndex
        } else if preserveActiveMatch, let prevIdx = currentFindMatchIndex {
            currentFindMatchIndex = max(0, min(prevIdx, updatedMatches.count - 1))
        } else {
            let sourceCaret = session.mode == .source ? sourceEditorView.currentSelectedRange.location : nil
            currentFindMatchIndex = session.initialFindMatchIndex(
                in: updatedMatches,
                sourceCaretUTF16Offset: sourceCaret
            )
        }

        syncFindHighlightsAndStatus(scrollToActive: scrollToActive)
    }

    private func syncFindHighlightsAndStatus(scrollToActive: Bool) {
        findReplaceBar.updateMatchStatus(
            currentIndex: currentFindMatchIndex,
            totalCount: findMatches.count,
            hasQuery: !findReplaceBar.query.isEmpty
        )
        syncFindHighlights()

        if scrollToActive,
           let idx = currentFindMatchIndex,
           idx >= 0,
           idx < findMatches.count {
            scrollToFindMatch(findMatches[idx], animated: true)
        }
    }

    private var findBarScrollClearance: CGFloat {
        let bannerOffset: CGFloat = isExternalChangeBannerVisible ? ExternalChangeBannerView.bannerHeight : 0
        return bannerOffset + findReplaceBar.preferredBarHeight + 36
    }

    func scrollToFindMatch(_ match: FindMatch, animated: Bool = true) {
        let useAnimation = animated && !shouldReduceMotion()
        lastFindScrollUsedAnimation = useAnimation
        lastFindScrollDuration = useAnimation ? Self.transitionDuration : 0

        if session.mode == .source {
            guard match.location == .sourceBuffer else { return }
            sourceEditorView.scrollToUTF16Range(
                match.utf16Range,
                topClearance: findBarScrollClearance,
                animated: useAnimation,
                duration: Self.transitionDuration,
                makeFirstResponder: false
            )
            return
        }

        layoutCanvasItems(animated: false, newlyInserted: [])
        guard let targetRectInDoc = documentRect(for: match) else { return }

        let visibleRect = scrollView.contentView.bounds

        if isTypewriterModeActive {
            let targetBlockID: BlockID?
            switch match.location {
            case .block(let blockID), .tableCell(let blockID, _):
                targetBlockID = blockID
            case .sourceBuffer:
                targetBlockID = nil
            }
            if let targetBlockID,
               revealCaretRectWithTypewriterIfEligible(
                docRect: targetRectInDoc,
                targetBlockID: targetBlockID,
                animated: animated,
                allowNonCollapsedSelection: true
               ) {
                lastFindScrollUsedAnimation = lastTypewriterScrollUsedAnimation
                lastFindScrollDuration = lastTypewriterScrollDuration
                return
            }
        }

        let clearance = findBarScrollClearance
        let safeTop = visibleRect.minY + clearance
        let safeBottom = visibleRect.maxY - 24

        guard targetRectInDoc.minY < safeTop || targetRectInDoc.maxY > safeBottom else {
            return
        }

        let maxY = max(0, documentContainer.frame.height - scrollView.contentSize.height)
        let preferredOffset = max(clearance + 16, scrollView.contentSize.height * 0.35)
        let targetY = max(0, min(targetRectInDoc.minY - preferredOffset, maxY))

        isProgrammaticCanvasScrolling = true
        Self.scrollClipView(
            of: scrollView,
            toY: targetY,
            animated: useAnimation,
            duration: Self.transitionDuration
        ) { [weak self] in
            guard let self else { return }
            self.lastObservedScrollY = self.scrollView.contentView.bounds.minY
        }
        lastObservedScrollY = targetY
        isProgrammaticCanvasScrolling = false
    }

    internal func syncFindHighlightsForMountedView(_ view: NSView, item: CanvasItem) {
        guard isFindBarVisible, session.mode == .rendered, !findMatches.isEmpty else { return }
        switch item {
        case .flowSegment(let segment):
            guard let flowView = view as? FlowTextView else { return }
            let projected = session.flowSegmentFindRanges(
                for: segment,
                matches: findMatches,
                currentMatchIndex: currentFindMatchIndex
            )
            flowView.setFindHighlights(ranges: projected.allRanges, activeRange: projected.activeRange)
        case .heavyBlock(let block):
            if let codeView = view as? CodeBlockView {
                var entry = FindHighlightSet.empty
                for (index, match) in findMatches.enumerated() {
                    guard case .block(let id) = match.location, id == block.id else { continue }
                    entry.ranges.append(match.utf16Range)
                    if currentFindMatchIndex == index { entry.activeRange = match.utf16Range }
                }
                codeView.setFindHighlights(ranges: entry.ranges, activeRange: entry.activeRange)
            } else if let htmlView = view as? HTMLBlockView {
                var entry = FindHighlightSet.empty
                for (index, match) in findMatches.enumerated() {
                    guard case .block(let id) = match.location, id == block.id else { continue }
                    entry.ranges.append(match.utf16Range)
                    if currentFindMatchIndex == index { entry.activeRange = match.utf16Range }
                }
                htmlView.setFindHighlights(ranges: entry.ranges, activeRange: entry.activeRange)
            } else if let mermaidView = view as? MermaidBlockView {
                var entry = FindHighlightSet.empty
                for (index, match) in findMatches.enumerated() {
                    guard case .block(let id) = match.location, id == block.id else { continue }
                    entry.ranges.append(match.utf16Range)
                    if currentFindMatchIndex == index { entry.activeRange = match.utf16Range }
                }
                mermaidView.setFindHighlights(ranges: entry.ranges, activeRange: entry.activeRange)
            } else if let tableView = view as? TableBlockView {
                var cellMap: [TableCellCoordinate: FindHighlightSet] = [:]
                for (index, match) in findMatches.enumerated() {
                    guard case .tableCell(let id, let coord) = match.location, id == block.id else { continue }
                    var entry = cellMap[coord] ?? .empty
                    entry.ranges.append(match.utf16Range)
                    if currentFindMatchIndex == index { entry.activeRange = match.utf16Range }
                    cellMap[coord] = entry
                }
                tableView.setFindHighlights(cellMap)
            }
        }
    }

    internal func documentRect(for match: FindMatch) -> NSRect? {
        switch match.location {
        case .sourceBuffer:
            return nil

        case .block(let blockID):
            let mounted = ensureMountedView(forBlockID: blockID)
            if let flowView = mounted as? FlowTextView {
                let sel = DocumentSelection(
                    anchor: DocumentPosition(blockID: blockID, utf16Offset: match.utf16Range.lowerBound),
                    focus: DocumentPosition(blockID: blockID, utf16Offset: match.utf16Range.upperBound)
                )
                let localRect = flowView.boundingRect(for: sel)
                return flowView.convert(localRect, to: documentContainer)
            }
            if let codeView = mounted as? CodeBlockView {
                let localRect = codeView.boundingRectInSelf(forUTF16Range: match.utf16Range)
                return codeView.convert(localRect, to: documentContainer)
            }
            if let htmlView = mounted as? HTMLBlockView {
                let localRect = htmlView.boundingRectInSelf(forUTF16Range: match.utf16Range)
                return htmlView.convert(localRect, to: documentContainer)
            }
            if let mermaidView = mounted as? MermaidBlockView {
                let localRect = mermaidView.boundingRectInSelf(forUTF16Range: match.utf16Range)
                return mermaidView.convert(localRect, to: documentContainer)
            }
            return nil

        case .tableCell(let blockID, let coordinate):
            guard let tableView = ensureMountedView(forBlockID: blockID) as? TableBlockView,
                  let localRect = tableView.boundingRectInSelf(forCell: coordinate, utf16Range: match.utf16Range) else {
                return nil
            }
            return tableView.convert(localRect, to: documentContainer)
        }
    }

    private func clearAllFindHighlights() {
        _sourceEditorView?.setFindHighlights(ranges: [], activeRange: nil)
        clearRenderedFindHighlights()
    }

    private func clearRenderedFindHighlights() {
        for view in mountedViews.values {
            if let flowView = view as? FlowTextView {
                flowView.setFindHighlights(ranges: [], activeRange: nil)
            } else if let codeView = view as? CodeBlockView {
                codeView.setFindHighlights(ranges: [], activeRange: nil)
            } else if let htmlView = view as? HTMLBlockView {
                htmlView.setFindHighlights(ranges: [], activeRange: nil)
            } else if let mermaidView = view as? MermaidBlockView {
                mermaidView.setFindHighlights(ranges: [], activeRange: nil)
            } else if let tableView = view as? TableBlockView {
                tableView.setFindHighlights([:])
            }
        }
    }

    private func restoreCanvasFocusAfterDismissingFindBar(activeMatch: FindMatch?) {
        let savedResponder = preFindResponder
        preFindResponder = nil

        if session.mode == .source {
            if let activeMatch, activeMatch.location == .sourceBuffer {
                sourceEditorView.restoreSelectedRange(
                    NSRange(location: activeMatch.utf16Range.lowerBound, length: activeMatch.utf16Range.count)
                )
            }
            window?.makeFirstResponder(sourceEditorView.textView)
            return
        }

        if let activeMatch, session.selectFindMatch(activeMatch) {
            applySessionSelectionToRenderedViews(makeFirstResponder: true)
            return
        }

        if let savedView = savedResponder as? NSView, savedView.isDescendant(of: self) {
            window?.makeFirstResponder(savedView)
        } else if let initial = initialFocusView {
            window?.makeFirstResponder(initial)
        }
    }

    private func singleLineSelectionSeedForFind() -> String? {
        let raw: String?
        if session.mode == .source {
            let range = sourceEditorView.currentSelectedRange
            let ns = sourceEditorView.textView.string as NSString
            if range.length > 0, NSMaxRange(range) <= ns.length {
                raw = ns.substring(with: range)
            } else {
                raw = nil
            }
        } else if let cellSel = session.activeTableCellSelection, !cellSel.isCollapsed {
            raw = session.tableCellPlainText(in: cellSel)
        } else if let sel = session.selection, !sel.isCollapsed, sel.anchor.blockID == sel.focus.blockID {
            raw = session.plainText(in: sel)
        } else {
            raw = nil
        }

        guard let text = raw,
              !text.isEmpty,
              !text.contains("\n"),
              !text.contains("\r"),
              (text as NSString).length <= 120 else {
            return nil
        }
        return text
    }
}
