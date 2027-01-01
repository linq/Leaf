import AppKit
import LeafCore

extension EditorCanvasHost {
    static let frontMatterBottomGap: CGFloat = 16

    var frontMatterView: FrontMatterPropertiesView? {
        _frontMatterView
    }

    var isFrontMatterPanelVisible: Bool {
        guard session.mode == .rendered, session.hasFrontMatter, let view = _frontMatterView else {
            return false
        }
        return !view.isHidden && view.superview === documentContainer
    }

    @objc func addFrontMatterProperty(_ sender: Any?) {
        guard session.mode == .rendered, !session.isComposing && !isAnyTextViewComposing() else {
            return
        }
        let newKey = nextAvailableFrontMatterKey()
        guard session.setFrontMatterProperty(key: newKey, value: .text("")) else { return }
        isFrontMatterCollapsed = false
        _frontMatterView?.exitRawYAMLEditingWithoutCommit()
        syncFrontMatterViewFromSession()
        layoutCanvasItems(animated: true, newlyInserted: [])
        notifyDocumentDidMutate()
        _frontMatterView?.beginRenamingProperty(key: newKey)
    }

    func toggleFrontMatterCollapsed(animated: Bool = true) {
        guard session.hasFrontMatter else { return }
        isFrontMatterCollapsed.toggle()
        syncFrontMatterViewFromSession()
        layoutCanvasItems(animated: animated, newlyInserted: [])
    }

    internal func ensureFrontMatterView() -> FrontMatterPropertiesView {
        if let existing = _frontMatterView {
            return existing
        }
        let view = FrontMatterPropertiesView()
        view.translatesAutoresizingMaskIntoConstraints = true
        view.onToggleCollapsed = { [weak self] in
            self?.toggleFrontMatterCollapsed(animated: true)
        }
        view.onAddProperty = { [weak self] in
            self?.addFrontMatterProperty(nil)
        }
        view.onUpdateProperty = { [weak self] key, value in
            self?.performFrontMatterMutation { $0.setFrontMatterProperty(key: key, value: value) }
        }
        view.onAppendListItem = { [weak self] key, item in
            self?.performFrontMatterMutation { $0.appendFrontMatterListItem(item, forKey: key) }
        }
        view.onRemoveListItem = { [weak self] key, index in
            self?.performFrontMatterMutation { $0.removeFrontMatterListItem(at: index, forKey: key) }
        }
        view.onRenameProperty = { [weak self] oldKey, newKey in
            self?.performFrontMatterMutation { $0.renameFrontMatterProperty(from: oldKey, to: newKey) }
        }
        view.onChangePropertyType = { [weak self] key, kind in
            self?.performFrontMatterMutation { $0.convertFrontMatterPropertyType(key: key, to: kind) }
        }
        view.onDeleteProperty = { [weak self] key in
            self?.performFrontMatterMutation { $0.removeFrontMatterProperty(key: key) }
        }
        view.onReplaceRawYAML = { [weak self] rawYAML in
            guard let self else { return false }
            let beforeRaw = self.session.frontMatterRawYAML
            let beforeHasFM = self.session.hasFrontMatter
            let accepted = self.session.replaceFrontMatterRawYAML(rawYAML)
            if accepted {
                let didChange = beforeRaw != self.session.frontMatterRawYAML
                    || beforeHasFM != self.session.hasFrontMatter
                if didChange {
                    self.syncFrontMatterViewFromSession()
                    self.layoutCanvasItems(animated: true, newlyInserted: [])
                    self.notifyDocumentDidMutate()
                }
            }
            return accepted
        }
        view.onHeightChanged = { [weak self] animated in
            self?.layoutCanvasItems(animated: animated, newlyInserted: [])
        }
        view.applyAppearance(palette: themePalette)
        _frontMatterView = view
        return view
    }

    internal func syncFrontMatterViewFromSession() {
        guard let document = session.frontMatter else {
            if let existing = _frontMatterView {
                existing.update(document: nil, isCollapsed: isFrontMatterCollapsed)
                existing.isHidden = true
                existing.removeFromSuperview()
            }
            return
        }

        let view = ensureFrontMatterView()
        if view.superview !== documentContainer {
            documentContainer.addSubview(view)
        }
        view.isHidden = false
        view.update(document: document, isCollapsed: isFrontMatterCollapsed)
    }

    internal func frontMatterPanelHeight(forWidth contentWidth: CGFloat) -> CGFloat {
        guard session.hasFrontMatter, let view = _frontMatterView, !view.isHidden else {
            return 0
        }
        return view.computeRequiredHeight(forWidth: contentWidth)
    }

    internal func layoutFrontMatterView(originX: CGFloat, contentWidth: CGFloat) -> CGFloat {
        guard session.hasFrontMatter, let view = _frontMatterView, !view.isHidden else {
            return 0
        }
        let height = view.computeRequiredHeight(forWidth: contentWidth)
        let targetFrame = NSRect(x: originX, y: topPadding, width: contentWidth, height: height)
        if view.frame != targetFrame {
            view.frame = targetFrame
        }
        view.layoutSubtreeIfNeeded()
        return height
    }

    internal func handleFrontMatterKeyEquivalent(_ event: NSEvent) -> Bool {
        guard let fmView = _frontMatterView, !fmView.isHidden else { return false }
        let firstResponderView = window?.firstResponder as? NSView
        let isResponderInFrontMatter = firstResponderView?.isDescendant(of: fmView) == true
        guard isResponderInFrontMatter else { return false }

        if event.isEscape && fmView.isRawYAMLEditing {
            fmView.cancelRawYAMLEditing()
            return true
        }
        if event.isCommandReturn && fmView.isRawYAMLEditing {
            _ = fmView.commitRawYAMLEditing()
            return true
        }
        let fieldUndo = (firstResponderView as? NSTextView)?.undoManager
        if event.isCommandZ && fieldUndo?.canUndo != true {
            if !isAnyTextViewComposing() && !session.isComposing {
                _ = performUndo()
            }
            return true
        }
        if event.isCommandShiftZ && fieldUndo?.canRedo != true {
            if !isAnyTextViewComposing() && !session.isComposing {
                _ = performRedo()
            }
            return true
        }
        return false
    }

    private func performFrontMatterMutation(_ mutate: (EditorSession) -> Bool) {
        guard session.mode == .rendered, !session.isComposing else { return }
        let previousHasFrontMatter = session.hasFrontMatter
        guard mutate(session) else {
            syncFrontMatterViewFromSession()
            return
        }
        syncFrontMatterViewFromSession()
        let visibilityChanged = previousHasFrontMatter != session.hasFrontMatter
        layoutCanvasItems(animated: visibilityChanged, newlyInserted: [])
        notifyDocumentDidMutate()
        if !session.hasFrontMatter, let initial = initialFocusView {
            window?.makeFirstResponder(initial)
        }
    }

    private func nextAvailableFrontMatterKey() -> String {
        let existingKeys = Set(session.frontMatterProperties.map(\.key))
        if !existingKeys.contains("property") {
            return "property"
        }
        var suffix = 2
        while existingKeys.contains("property_\(suffix)") {
            suffix += 1
        }
        return "property_\(suffix)"
    }
}
