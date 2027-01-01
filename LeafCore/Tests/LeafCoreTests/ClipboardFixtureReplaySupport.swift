import Foundation
import Testing
@testable import LeafCore

// MARK: - Fixture Metadata & Disk Representation

struct ClipboardFixtureMetadata: Codable, Equatable, Sendable {
    var id: String
    var source: String
    var copyAction: String
    var description: String
    var pairWith: String?
    var reviewNote: String?
}

struct ClipboardFixture: Equatable, Sendable {
    var metadata: ClipboardFixtureMetadata
    var plainText: String?
    var html: String?
    var expected: [SemanticBlock]?

    var clipboardContent: ClipboardContent {
        ClipboardContent(plainText: plainText, html: html)
    }

    var contextLabel: String {
        "\(metadata.id) (\(metadata.source) / \(metadata.copyAction))"
    }

    /// Loads an offline paste fixture from `Fixtures/Paste/<id>/` in `Bundle.module`.
    /// Missing `input.txt` or `input.html` remain `nil` (never synthesized).
    static func load(id: String) throws -> ClipboardFixture {
        guard let root = Bundle.module.url(forResource: "Fixtures", withExtension: nil) else {
            throw FixtureError.fixturesRootMissing
        }
        let dir = root
            .appendingPathComponent("Paste", isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
        guard FileManager.default.fileExists(atPath: dir.path) else {
            throw FixtureError.fixtureNotFound(id: id, path: dir.path)
        }

        let metadataURL = dir.appendingPathComponent("metadata.json")
        guard FileManager.default.fileExists(atPath: metadataURL.path) else {
            throw FixtureError.metadataMissing(id: id)
        }
        let decoder = JSONDecoder()
        let metadataData = try Data(contentsOf: metadataURL)
        let metadata = try decoder.decode(ClipboardFixtureMetadata.self, from: metadataData)

        let txtURL = dir.appendingPathComponent("input.txt")
        let plainText: String? = FileManager.default.fileExists(atPath: txtURL.path)
            ? try String(contentsOf: txtURL, encoding: .utf8)
            : nil

        let htmlURL = dir.appendingPathComponent("input.html")
        let html: String? = FileManager.default.fileExists(atPath: htmlURL.path)
            ? try String(contentsOf: htmlURL, encoding: .utf8)
            : nil

        let expectedURL = dir.appendingPathComponent("expected.json")
        let expected: [SemanticBlock]?
        if FileManager.default.fileExists(atPath: expectedURL.path) {
            let expectedData = try Data(contentsOf: expectedURL)
            let doc = try decoder.decode(SemanticDocumentExpectation.self, from: expectedData)
            expected = doc.blocks
        } else {
            expected = nil
        }

        return ClipboardFixture(
            metadata: metadata,
            plainText: plainText,
            html: html,
            expected: expected
        )
    }

    enum FixtureError: Error, CustomStringConvertible {
        case fixturesRootMissing
        case fixtureNotFound(id: String, path: String)
        case metadataMissing(id: String)
        case expectedMissing(id: String)

        var description: String {
            switch self {
            case .fixturesRootMissing:
                return "Fixtures resource directory not found in LeafCoreTests Bundle.module"
            case .fixtureNotFound(let id, let path):
                return "Clipboard fixture '\(id)' not found at \(path)"
            case .metadataMissing(let id):
                return "Clipboard fixture '\(id)' is missing metadata.json"
            case .expectedMissing(let id):
                return "Clipboard fixture '\(id)' is missing expected.json"
            }
        }
    }
}

// MARK: - Semantic Document Snapshot (BlockID-, Theme-, and HTML-Tree-Independent)

struct SemanticDocumentExpectation: Codable, Equatable, Sendable {
    var blocks: [SemanticBlock]
}

struct SemanticInlineRun: Codable, Equatable, Sendable {
    var text: String
    var styles: [String]
    var link: String?

    init(text: String, styles: [String] = [], link: String? = nil) {
        self.text = text
        self.styles = styles.sorted()
        self.link = link
    }

    init(from run: InlineRun) {
        self.text = run.text
        var names: [String] = []
        if run.style.contains(.bold) { names.append("bold") }
        if run.style.contains(.italic) { names.append("italic") }
        if run.style.contains(.strikethrough) { names.append("strikethrough") }
        if run.style.contains(.code) { names.append("code") }
        if run.style.contains(.htmlComment) { names.append("htmlComment") }
        self.styles = names.sorted()
        self.link = run.linkDestination
    }

    enum CodingKeys: String, CodingKey {
        case text
        case styles
        case link
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.text = try container.decode(String.self, forKey: .text)
        self.styles = (try container.decodeIfPresent([String].self, forKey: .styles) ?? []).sorted()
        self.link = try container.decodeIfPresent(String.self, forKey: .link)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(text, forKey: .text)
        if !styles.isEmpty {
            try container.encode(styles.sorted(), forKey: .styles)
        }
        if let link {
            try container.encode(link, forKey: .link)
        }
    }

    var debugSummary: String {
        var parts = ["text=\(text.debugDescription)"]
        if !styles.isEmpty {
            parts.append("styles=[\(styles.joined(separator: ","))]")
        }
        if let link {
            parts.append("link=\(link.debugDescription)")
        }
        return "{\(parts.joined(separator: ", "))}"
    }
}

struct SemanticTableData: Equatable, Sendable {
    var alignments: [TableColumnAlignment]
    var headers: [[SemanticInlineRun]]
    var rows: [[[SemanticInlineRun]]]

    init(
        alignments: [TableColumnAlignment],
        headers: [[SemanticInlineRun]],
        rows: [[[SemanticInlineRun]]]
    ) {
        self.alignments = alignments
        self.headers = headers
        self.rows = rows
    }

    init(from table: TableData) {
        self.alignments = table.alignments
        self.headers = table.headers.map { $0.runs.map(SemanticInlineRun.init(from:)) }
        self.rows = table.rows.map { row in
            row.map { $0.runs.map(SemanticInlineRun.init(from:)) }
        }
    }
}

struct SemanticImageData: Equatable, Sendable {
    var source: String
    var altText: String
    var title: String?

    init(source: String, altText: String = "", title: String? = nil) {
        self.source = source
        self.altText = altText
        self.title = title
    }

    init(from image: ImageData) {
        self.source = image.source
        self.altText = image.altText
        self.title = image.title
    }
}

enum SemanticListKind: Equatable, Sendable {
    case unordered
    case ordered(number: Int)
    case task(checked: Bool)

    init(from kind: ListItemKind) {
        switch kind {
        case .unordered: self = .unordered
        case .ordered(let number): self = .ordered(number: number)
        case .task(let checked): self = .task(checked: checked)
        }
    }

    var label: String {
        switch self {
        case .unordered: return "unordered"
        case .ordered(let n): return "ordered(\(n))"
        case .task(let checked): return "task(checked: \(checked))"
        }
    }
}

enum SemanticBlock: Equatable, Sendable {
    case paragraph(runs: [SemanticInlineRun])
    case heading(level: Int, runs: [SemanticInlineRun])
    case blockquote(depth: Int, runs: [SemanticInlineRun])
    case listItem(listKind: SemanticListKind, depth: Int, runs: [SemanticInlineRun])
    case thematicBreak
    case codeBlock(language: String, code: String)
    case table(SemanticTableData)
    case image(SemanticImageData)
    case htmlComment(text: String)
    case htmlBlock(text: String)
    case rawMarkdown(text: String)

    init(from block: Block) {
        switch block.kind {
        case .paragraph:
            self = .paragraph(runs: block.runs.map(SemanticInlineRun.init(from:)))
        case .heading(let level):
            self = .heading(level: level, runs: block.runs.map(SemanticInlineRun.init(from:)))
        case .blockquote(let depth):
            self = .blockquote(depth: depth, runs: block.runs.map(SemanticInlineRun.init(from:)))
        case .listItem(let kind, let depth):
            self = .listItem(
                listKind: SemanticListKind(from: kind),
                depth: depth,
                runs: block.runs.map(SemanticInlineRun.init(from:))
            )
        case .thematicBreak:
            self = .thematicBreak
        case .codeBlock(let language):
            self = .codeBlock(language: language, code: block.plainText)
        case .table(let tableData):
            self = .table(SemanticTableData(from: tableData))
        case .image(let imageData):
            self = .image(SemanticImageData(from: imageData))
        case .htmlComment:
            self = .htmlComment(text: block.plainText)
        case .htmlBlock:
            self = .htmlBlock(text: block.plainText)
        case .rawMarkdown:
            self = .rawMarkdown(text: block.plainText)
        }
    }

    static func paragraph(_ text: String) -> SemanticBlock {
        .paragraph(runs: [SemanticInlineRun(text: text)])
    }

    static func heading(_ level: Int, _ text: String) -> SemanticBlock {
        .heading(level: level, runs: [SemanticInlineRun(text: text)])
    }

    var kindLabel: String {
        switch self {
        case .paragraph: return "paragraph"
        case .heading(let level, _): return "heading(level: \(level))"
        case .blockquote(let depth, _): return "blockquote(depth: \(depth))"
        case .listItem(let kind, let depth, _): return "listItem(\(kind.label), depth: \(depth))"
        case .thematicBreak: return "thematicBreak"
        case .codeBlock(let lang, _): return "codeBlock(language: \(lang.debugDescription))"
        case .table(let t): return "table(\(t.headers.count) cols x \(t.rows.count) body rows)"
        case .image(let img): return "image(source: \(img.source.debugDescription))"
        case .htmlComment: return "htmlComment"
        case .htmlBlock: return "htmlBlock"
        case .rawMarkdown: return "rawMarkdown"
        }
    }

    var plainTextPreview: String {
        switch self {
        case .paragraph(let runs), .heading(_, let runs), .blockquote(_, let runs), .listItem(_, _, let runs):
            return runs.map(\.text).joined()
        case .thematicBreak:
            return "---"
        case .codeBlock(_, let code):
            return code
        case .table(let t):
            return t.headers.map { $0.map(\.text).joined() }.joined(separator: " | ")
        case .image(let img):
            return "![\(img.altText)](\(img.source))"
        case .htmlComment(let text), .htmlBlock(let text), .rawMarkdown(let text):
            return text
        }
    }
}

extension SemanticBlock: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind
        case level
        case depth
        case listKind
        case number
        case checked
        case runs
        case language
        case code
        case alignments
        case headers
        case rows
        case source
        case altText
        case title
        case text
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(String.self, forKey: .kind)
        switch kind {
        case "paragraph":
            self = .paragraph(runs: try c.decode([SemanticInlineRun].self, forKey: .runs))
        case "heading":
            self = .heading(
                level: try c.decode(Int.self, forKey: .level),
                runs: try c.decode([SemanticInlineRun].self, forKey: .runs)
            )
        case "blockquote":
            self = .blockquote(
                depth: try c.decodeIfPresent(Int.self, forKey: .depth) ?? 1,
                runs: try c.decode([SemanticInlineRun].self, forKey: .runs)
            )
        case "listItem":
            let listKindRaw = try c.decode(String.self, forKey: .listKind)
            let listKind: SemanticListKind
            switch listKindRaw {
            case "unordered":
                listKind = .unordered
            case "ordered":
                listKind = .ordered(number: try c.decode(Int.self, forKey: .number))
            case "task":
                listKind = .task(checked: try c.decode(Bool.self, forKey: .checked))
            default:
                throw DecodingError.dataCorruptedError(
                    forKey: .listKind,
                    in: c,
                    debugDescription: "Unknown listKind '\(listKindRaw)'"
                )
            }
            self = .listItem(
                listKind: listKind,
                depth: try c.decodeIfPresent(Int.self, forKey: .depth) ?? 0,
                runs: try c.decode([SemanticInlineRun].self, forKey: .runs)
            )
        case "thematicBreak":
            self = .thematicBreak
        case "codeBlock":
            self = .codeBlock(
                language: try c.decodeIfPresent(String.self, forKey: .language) ?? "",
                code: try c.decode(String.self, forKey: .code)
            )
        case "table":
            let alignments = try c.decode([TableColumnAlignment].self, forKey: .alignments)
            let headers = try c.decode([[SemanticInlineRun]].self, forKey: .headers)
            let rows = try c.decode([[[SemanticInlineRun]]].self, forKey: .rows)
            self = .table(SemanticTableData(alignments: alignments, headers: headers, rows: rows))
        case "image":
            self = .image(
                SemanticImageData(
                    source: try c.decode(String.self, forKey: .source),
                    altText: try c.decodeIfPresent(String.self, forKey: .altText) ?? "",
                    title: try c.decodeIfPresent(String.self, forKey: .title)
                )
            )
        case "htmlComment":
            self = .htmlComment(text: try c.decode(String.self, forKey: .text))
        case "htmlBlock":
            self = .htmlBlock(text: try c.decode(String.self, forKey: .text))
        case "rawMarkdown":
            self = .rawMarkdown(text: try c.decode(String.self, forKey: .text))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: c,
                debugDescription: "Unknown SemanticBlock kind '\(kind)'"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .paragraph(let runs):
            try c.encode("paragraph", forKey: .kind)
            try c.encode(runs, forKey: .runs)
        case .heading(let level, let runs):
            try c.encode("heading", forKey: .kind)
            try c.encode(level, forKey: .level)
            try c.encode(runs, forKey: .runs)
        case .blockquote(let depth, let runs):
            try c.encode("blockquote", forKey: .kind)
            try c.encode(depth, forKey: .depth)
            try c.encode(runs, forKey: .runs)
        case .listItem(let listKind, let depth, let runs):
            try c.encode("listItem", forKey: .kind)
            switch listKind {
            case .unordered:
                try c.encode("unordered", forKey: .listKind)
            case .ordered(let number):
                try c.encode("ordered", forKey: .listKind)
                try c.encode(number, forKey: .number)
            case .task(let checked):
                try c.encode("task", forKey: .listKind)
                try c.encode(checked, forKey: .checked)
            }
            try c.encode(depth, forKey: .depth)
            try c.encode(runs, forKey: .runs)
        case .thematicBreak:
            try c.encode("thematicBreak", forKey: .kind)
        case .codeBlock(let language, let code):
            try c.encode("codeBlock", forKey: .kind)
            try c.encode(language, forKey: .language)
            try c.encode(code, forKey: .code)
        case .table(let table):
            try c.encode("table", forKey: .kind)
            try c.encode(table.alignments, forKey: .alignments)
            try c.encode(table.headers, forKey: .headers)
            try c.encode(table.rows, forKey: .rows)
        case .image(let img):
            try c.encode("image", forKey: .kind)
            try c.encode(img.source, forKey: .source)
            try c.encode(img.altText, forKey: .altText)
            try c.encodeIfPresent(img.title, forKey: .title)
        case .htmlComment(let text):
            try c.encode("htmlComment", forKey: .kind)
            try c.encode(text, forKey: .text)
        case .htmlBlock(let text):
            try c.encode("htmlBlock", forKey: .kind)
            try c.encode(text, forKey: .text)
        case .rawMarkdown(let text):
            try c.encode("rawMarkdown", forKey: .kind)
            try c.encode(text, forKey: .text)
        }
    }
}

// MARK: - Semantic Diff Diagnostics

enum ClipboardFixtureDiff {
    /// Compares two semantic block arrays and returns detailed human-readable diagnostics
    /// naming the fixture/context and every structural or content mismatch.
    static func compare(
        expected: [SemanticBlock],
        actual: [SemanticBlock],
        context: String
    ) -> [String] {
        var diffs: [String] = []

        if expected.count != actual.count {
            diffs.append(
                "[\(context)] Block count mismatch: expected \(expected.count), got \(actual.count)."
            )
        }

        let sharedCount = min(expected.count, actual.count)
        for index in 0..<sharedCount {
            let exp = expected[index]
            let act = actual[index]
            if exp == act { continue }

            switch (exp, act) {
            case (.paragraph(let expRuns), .paragraph(let actRuns)):
                diffs.append(contentsOf: compareRuns(expected: expRuns, actual: actRuns, prefix: "[\(context)] Block #\(index) (paragraph)"))

            case (.heading(let expLevel, let expRuns), .heading(let actLevel, let actRuns)):
                if expLevel != actLevel {
                    diffs.append("[\(context)] Block #\(index) heading level mismatch: expected H\(expLevel), got H\(actLevel).")
                }
                diffs.append(contentsOf: compareRuns(expected: expRuns, actual: actRuns, prefix: "[\(context)] Block #\(index) (heading)"))

            case (.blockquote(let expDepth, let expRuns), .blockquote(let actDepth, let actRuns)):
                if expDepth != actDepth {
                    diffs.append("[\(context)] Block #\(index) blockquote depth mismatch: expected \(expDepth), got \(actDepth).")
                }
                diffs.append(contentsOf: compareRuns(expected: expRuns, actual: actRuns, prefix: "[\(context)] Block #\(index) (blockquote)"))

            case (.listItem(let expKind, let expDepth, let expRuns), .listItem(let actKind, let actDepth, let actRuns)):
                if expKind != actKind {
                    diffs.append("[\(context)] Block #\(index) listItem kind mismatch: expected \(expKind.label), got \(actKind.label).")
                }
                if expDepth != actDepth {
                    diffs.append("[\(context)] Block #\(index) listItem depth mismatch: expected \(expDepth), got \(actDepth).")
                }
                diffs.append(contentsOf: compareRuns(expected: expRuns, actual: actRuns, prefix: "[\(context)] Block #\(index) (listItem)"))

            case (.codeBlock(let expLang, let expCode), .codeBlock(let actLang, let actCode)):
                if expLang != actLang {
                    diffs.append(
                        "[\(context)] Block #\(index) codeBlock language mismatch: expected \(expLang.debugDescription), got \(actLang.debugDescription)."
                    )
                }
                if expCode != actCode {
                    diffs.append(describeCodeMismatch(expected: expCode, actual: actCode, prefix: "[\(context)] Block #\(index) codeBlock"))
                }

            case (.table(let expTable), .table(let actTable)):
                diffs.append(contentsOf: compareTable(expected: expTable, actual: actTable, prefix: "[\(context)] Block #\(index) table"))

            case (.image(let expImg), .image(let actImg)):
                if expImg.source != actImg.source {
                    diffs.append("[\(context)] Block #\(index) image source mismatch: expected \(expImg.source.debugDescription), got \(actImg.source.debugDescription).")
                }
                if expImg.altText != actImg.altText {
                    diffs.append("[\(context)] Block #\(index) image altText mismatch: expected \(expImg.altText.debugDescription), got \(actImg.altText.debugDescription).")
                }
                if expImg.title != actImg.title {
                    diffs.append("[\(context)] Block #\(index) image title mismatch: expected \(String(describing: expImg.title)), got \(String(describing: actImg.title)).")
                }

            case (.htmlComment(let expText), .htmlComment(let actText)),
                 (.htmlBlock(let expText), .htmlBlock(let actText)),
                 (.rawMarkdown(let expText), .rawMarkdown(let actText)):
                diffs.append("[\(context)] Block #\(index) (\(exp.kindLabel)) text mismatch: expected \(expText.debugDescription), got \(actText.debugDescription).")

            default:
                diffs.append(
                    "[\(context)] Block #\(index) kind mismatch: expected \(exp.kindLabel) (\(exp.plainTextPreview.debugDescription)), got \(act.kindLabel) (\(act.plainTextPreview.debugDescription))."
                )
            }
        }

        if expected.count > sharedCount {
            for index in sharedCount..<expected.count {
                diffs.append("[\(context)] Missing expected Block #\(index): \(expected[index].kindLabel) (\(expected[index].plainTextPreview.debugDescription)).")
            }
        } else if actual.count > sharedCount {
            for index in sharedCount..<actual.count {
                diffs.append("[\(context)] Unexpected extra Block #\(index): \(actual[index].kindLabel) (\(actual[index].plainTextPreview.debugDescription)).")
            }
        }

        return diffs
    }

    private static func compareRuns(
        expected: [SemanticInlineRun],
        actual: [SemanticInlineRun],
        prefix: String
    ) -> [String] {
        guard expected != actual else { return [] }
        var diffs: [String] = []
        if expected.count != actual.count {
            diffs.append(
                "\(prefix) InlineRun count mismatch: expected \(expected.count) (\(expected.map(\.debugSummary).joined(separator: ", "))), got \(actual.count) (\(actual.map(\.debugSummary).joined(separator: ", ")))."
            )
        }
        let shared = min(expected.count, actual.count)
        for i in 0..<shared where expected[i] != actual[i] {
            let e = expected[i]
            let a = actual[i]
            var reasons: [String] = []
            if e.text != a.text {
                reasons.append("text expected \(e.text.debugDescription) got \(a.text.debugDescription)")
            }
            if e.styles != a.styles {
                reasons.append("styles expected \(e.styles) got \(a.styles)")
            }
            if e.link != a.link {
                reasons.append("link expected \(String(describing: e.link)) got \(String(describing: a.link))")
            }
            diffs.append("\(prefix) run #\(i) mismatch: \(reasons.joined(separator: "; ")).")
        }
        return diffs
    }

    private static func compareTable(
        expected: SemanticTableData,
        actual: SemanticTableData,
        prefix: String
    ) -> [String] {
        var diffs: [String] = []
        if expected.alignments != actual.alignments {
            diffs.append("\(prefix) alignments mismatch: expected \(expected.alignments), got \(actual.alignments).")
        }
        if expected.headers.count != actual.headers.count {
            diffs.append("\(prefix) header column count mismatch: expected \(expected.headers.count), got \(actual.headers.count).")
        }
        for col in 0..<min(expected.headers.count, actual.headers.count) {
            diffs.append(contentsOf: compareRuns(expected: expected.headers[col], actual: actual.headers[col], prefix: "\(prefix) header[\(col)]"))
        }
        if expected.rows.count != actual.rows.count {
            diffs.append("\(prefix) body row count mismatch: expected \(expected.rows.count), got \(actual.rows.count).")
        }
        for r in 0..<min(expected.rows.count, actual.rows.count) {
            let expRow = expected.rows[r]
            let actRow = actual.rows[r]
            if expRow.count != actRow.count {
                diffs.append("\(prefix) row[\(r)] column count mismatch: expected \(expRow.count), got \(actRow.count).")
            }
            for col in 0..<min(expRow.count, actRow.count) {
                diffs.append(contentsOf: compareRuns(expected: expRow[col], actual: actRow[col], prefix: "\(prefix) cell[\(r),\(col)]"))
            }
        }
        return diffs
    }

    private static func describeCodeMismatch(
        expected: String,
        actual: String,
        prefix: String
    ) -> String {
        let expLines = expected.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let actLines = actual.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        for i in 0..<min(expLines.count, actLines.count) where expLines[i] != actLines[i] {
            return "\(prefix) code mismatch at line \(i + 1) (expected \(expLines.count) lines, got \(actLines.count) lines): expected \(expLines[i].debugDescription), got \(actLines[i].debugDescription)."
        }
        return "\(prefix) code line count mismatch: expected \(expLines.count) lines, got \(actLines.count) lines."
    }
}

// MARK: - Replay Runner & Assertions

struct ClipboardReplayResult: Sendable {
    var didPaste: Bool
    var blocks: [SemanticBlock]
    var serializedMarkdown: String
    var reloadedBlocks: [SemanticBlock]
    var selectionSnapshot: SelectionSnapshot?
}

enum ClipboardFixtureReplay {
    /// Captures a semantic snapshot of `blocks`, ignoring random `BlockID`, `isDirty`, theme, and HTML internals.
    static func snapshot(of blocks: [Block]) -> [SemanticBlock] {
        blocks.map(SemanticBlock.init(from:))
    }

    /// Replays a `ClipboardContent` through a fresh `EditorSession` via the standard `paste(_:asPlainText:)`
    /// public entry point, then serializes to Markdown and reloads into a fresh `EditorSession`.
    static func replay(
        _ content: ClipboardContent,
        initialMarkdown: String = "",
        asPlainText: Bool = false,
        configureSelection: ((EditorSession) -> Void)? = nil
    ) -> ClipboardReplayResult {
        let session = EditorSession(assetStore: InMemoryAssetStore())
        session.load(markdown: initialMarkdown)
        configureSelection?(session)

        let didPaste = session.paste(content, asPlainText: asPlainText)
        let blocks = snapshot(of: session.blocks)
        let serialized = session.serializeMarkdown()

        let reloadedSession = EditorSession(assetStore: InMemoryAssetStore())
        reloadedSession.load(markdown: serialized)
        let reloadedBlocks = snapshot(of: reloadedSession.blocks)

        return ClipboardReplayResult(
            didPaste: didPaste,
            blocks: blocks,
            serializedMarkdown: serialized,
            reloadedBlocks: reloadedBlocks,
            selectionSnapshot: session.captureSelectionSnapshot()
        )
    }

    static func replay(
        fixture: ClipboardFixture,
        initialMarkdown: String = "",
        asPlainText: Bool = false,
        configureSelection: ((EditorSession) -> Void)? = nil
    ) -> ClipboardReplayResult {
        replay(
            fixture.clipboardContent,
            initialMarkdown: initialMarkdown,
            asPlainText: asPlainText,
            configureSelection: configureSelection
        )
    }

    /// Asserts that `actual` semantically matches `expected` with detailed fixture-named diagnostics.
    @discardableResult
    static func assertMatches(
        expected: [SemanticBlock],
        actual: [SemanticBlock],
        context: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) -> Bool {
        let diffs = ClipboardFixtureDiff.compare(expected: expected, actual: actual, context: context)
        if !diffs.isEmpty {
            Issue.record(
                Comment(rawValue: diffs.joined(separator: "\n")),
                sourceLocation: sourceLocation
            )
            return false
        }
        return true
    }

    /// Replays a fixture by ID, asserts it succeeded, matches its human-reviewed `expected.json`,
    /// and preserves identical semantics after Markdown save + reload.
    @discardableResult
    static func replayAndVerify(
        fixtureID: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> (fixture: ClipboardFixture, result: ClipboardReplayResult) {
        let fixture = try ClipboardFixture.load(id: fixtureID)
        guard let expected = fixture.expected else {
            throw ClipboardFixture.FixtureError.expectedMissing(id: fixtureID)
        }
        let result = replay(fixture: fixture)
        #expect(result.didPaste == true, Comment(rawValue: "[\(fixture.contextLabel)] Expected paste() to return true"), sourceLocation: sourceLocation)
        assertMatches(
            expected: expected,
            actual: result.blocks,
            context: "\(fixture.contextLabel) [after paste]",
            sourceLocation: sourceLocation
        )
        assertMatches(
            expected: expected,
            actual: result.reloadedBlocks,
            context: "\(fixture.contextLabel) [after save/reload]",
            sourceLocation: sourceLocation
        )
        return (fixture, result)
    }

    /// Verifies that two paired copy actions (e.g., button copy vs mouse-select copy) produce
    /// semantically identical documents after paste AND after save/reload.
    static func assertPairEquivalent(
        buttonFixtureID: String,
        selectFixtureID: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let (buttonFixture, buttonResult) = try replayAndVerify(fixtureID: buttonFixtureID, sourceLocation: sourceLocation)
        let (selectFixture, selectResult) = try replayAndVerify(fixtureID: selectFixtureID, sourceLocation: sourceLocation)

        assertMatches(
            expected: buttonResult.blocks,
            actual: selectResult.blocks,
            context: "Pair comparison: \(buttonFixture.metadata.id) vs \(selectFixture.metadata.id) [after paste]",
            sourceLocation: sourceLocation
        )
        assertMatches(
            expected: buttonResult.reloadedBlocks,
            actual: selectResult.reloadedBlocks,
            context: "Pair comparison: \(buttonFixture.metadata.id) vs \(selectFixture.metadata.id) [after save/reload]",
            sourceLocation: sourceLocation
        )
    }
}
