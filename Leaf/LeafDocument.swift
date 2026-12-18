import AppKit
import LeafCore

enum LeafDocumentError: LocalizedError {
    case invalidUTF8

    var errorDescription: String? {
        switch self {
        case .invalidUTF8:
            return "The Markdown document could not be decoded as UTF-8 text."
        }
    }
}

/// Native macOS NSDocument seam backed by LeafCore's EditorSession.
final class LeafDocument: NSDocument {
    let session: EditorSession

    override init() {
        self.session = EditorSession(assetStore: FileSystemAssetStore())
        super.init()
    }

    override func makeWindowControllers() {
        let controller = LeafWindowController(session: session) { [weak self] in
            self?.updateChangeCount(.changeDone)
        }
        addWindowController(controller)
    }

    override func read(from data: Data, ofType typeName: String) throws {
        guard let markdown = String(data: data, encoding: .utf8) else {
            throw LeafDocumentError.invalidUTF8
        }
        session.load(markdown: markdown, documentURL: fileURL)
        for controller in windowControllers {
            if let leafController = controller as? LeafWindowController {
                leafController.canvasHost.reloadFromSession()
            }
        }
    }

    override func data(ofType typeName: String) throws -> Data {
        Data(session.serializeMarkdown().utf8)
    }

    override func write(
        to url: URL,
        ofType typeName: String,
        for saveOperation: NSDocument.SaveOperationType,
        originalContentsURL absoluteOriginalContentsURL: URL?
    ) throws {
        try super.write(
            to: url,
            ofType: typeName,
            for: saveOperation,
            originalContentsURL: absoluteOriginalContentsURL
        )
        switch saveOperation {
        case .saveOperation, .saveAsOperation, .autosaveInPlaceOperation:
            session.markSaved(documentURL: url)
        default:
            break
        }
    }
}
