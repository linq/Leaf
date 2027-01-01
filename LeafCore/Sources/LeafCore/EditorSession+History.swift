import Foundation

internal struct FlowSegmentEntry: Equatable, Sendable {
    var id: UUID
    var blockIDs: [BlockID]
}

internal struct EditorHistorySnapshot: Equatable, Sendable {
    var storedBlocks: [StoredBlock]
    var trailingTrivia: String
    var lineEnding: String
    var lineEndingProfile: LineEndingProfile
    var referenceLinkDefinitions: [ReferenceLinkDefinition]
    var documentLeadingBOM: String
    var frontMatterStorage: FrontMatterStorage?
    var hasFrontMatterChanges: Bool
    var hasStructuralChanges: Bool
    var selection: DocumentSelection?
    var activeTableCellSelection: TableCellSelection?
    var pendingTypingStyle: EditorSession.PendingTypingStyle?
    var pendingTableCellTypingStyle: EditorSession.PendingTableCellTypingStyle?
    var flowSegmentTracker: [FlowSegmentEntry]
}

extension EditorSession {
    internal static let maxUndoDepth = 200

    public var canUndo: Bool {
        mode == .rendered && !undoStack.isEmpty
    }

    public var canRedo: Bool {
        mode == .rendered && !redoStack.isEmpty
    }

    @discardableResult
    public func undo() -> Bool {
        applyHistoryStep(isUndo: true)
    }

    @discardableResult
    public func redo() -> Bool {
        applyHistoryStep(isUndo: false)
    }

    private func applyHistoryStep(isUndo: Bool) -> Bool {
        guard mode == .rendered, !isComposing else { return false }
        let target: EditorHistorySnapshot?
        if isUndo {
            target = undoStack.popLast()
        } else {
            target = redoStack.popLast()
        }
        guard let target else { return false }

        let current = captureHistorySnapshot()
        if isUndo {
            redoStack.append(current)
            if redoStack.count > Self.maxUndoDepth {
                redoStack.removeFirst(redoStack.count - Self.maxUndoDepth)
            }
        } else {
            undoStack.append(current)
            if undoStack.count > Self.maxUndoDepth {
                undoStack.removeFirst(undoStack.count - Self.maxUndoDepth)
            }
        }
        restoreHistorySnapshot(target)
        return true
    }

    // MARK: - Internal History Transaction Helpers

    @discardableResult
    internal func recordUndoMutation<T>(_ body: () throws -> T) rethrows -> T {
        guard undoTransactionDepth == 0 else {
            return try body()
        }
        let before = captureHistorySnapshot()
        undoTransactionDepth += 1
        defer { undoTransactionDepth -= 1 }

        let result = try body()

        if storedBlocks != before.storedBlocks
            || trailingTrivia != before.trailingTrivia
            || lineEnding != before.lineEnding
            || lineEndingProfile != before.lineEndingProfile
            || referenceLinkDefinitions != before.referenceLinkDefinitions
            || documentLeadingBOM != before.documentLeadingBOM
            || frontMatterStorage != before.frontMatterStorage {
            undoStack.append(before)
            if undoStack.count > Self.maxUndoDepth {
                undoStack.removeFirst(undoStack.count - Self.maxUndoDepth)
            }
            redoStack.removeAll(keepingCapacity: true)
        }
        return result
    }

    internal func clearHistory() {
        undoStack.removeAll(keepingCapacity: false)
        redoStack.removeAll(keepingCapacity: false)
    }

    internal func markHistoryDirtyAfterSave() {
        for index in undoStack.indices {
            undoStack[index].hasStructuralChanges = true
        }
        for index in redoStack.indices {
            redoStack[index].hasStructuralChanges = true
        }
    }

    private func captureHistorySnapshot() -> EditorHistorySnapshot {
        EditorHistorySnapshot(
            storedBlocks: storedBlocks,
            trailingTrivia: trailingTrivia,
            lineEnding: lineEnding,
            lineEndingProfile: lineEndingProfile,
            referenceLinkDefinitions: referenceLinkDefinitions,
            documentLeadingBOM: documentLeadingBOM,
            frontMatterStorage: frontMatterStorage,
            hasFrontMatterChanges: hasFrontMatterChanges,
            hasStructuralChanges: hasStructuralChanges,
            selection: selection,
            activeTableCellSelection: activeTableCellSelection,
            pendingTypingStyle: pendingTypingStyle,
            pendingTableCellTypingStyle: pendingTableCellTypingStyle,
            flowSegmentTracker: flowSegmentTracker
        )
    }

    private func restoreHistorySnapshot(_ snapshot: EditorHistorySnapshot) {
        storedBlocks = snapshot.storedBlocks
        trailingTrivia = snapshot.trailingTrivia
        lineEnding = snapshot.lineEnding
        lineEndingProfile = snapshot.lineEndingProfile
        referenceLinkDefinitions = snapshot.referenceLinkDefinitions
        documentLeadingBOM = snapshot.documentLeadingBOM
        frontMatterStorage = snapshot.frontMatterStorage
        hasFrontMatterChanges = snapshot.hasFrontMatterChanges
        hasStructuralChanges = snapshot.hasStructuralChanges
        selection = snapshot.selection
        activeTableCellSelection = snapshot.activeTableCellSelection
        pendingTypingStyle = snapshot.pendingTypingStyle
        pendingTableCellTypingStyle = snapshot.pendingTableCellTypingStyle
        flowSegmentTracker = snapshot.flowSegmentTracker
    }
}
