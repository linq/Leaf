import Foundation

/// Serializes Leaf Blocks and Inline Runs into clean semantic HTML for clipboard interop (`public.html`).
internal struct ClipboardHTMLSerializer: Sendable {
    func serialize(blocks: [Block]) -> String {
        var parts: [String] = []
        var index = 0

        while index < blocks.count {
            let block = blocks[index]
            switch block.kind {
            case .paragraph:
                parts.append("<p>\(serializeInlineRuns(block.runs))</p>")
                index += 1

            case .heading(let level):
                let clamped = max(1, min(6, level))
                parts.append("<h\(clamped)>\(serializeInlineRuns(block.runs))</h\(clamped)>")
                index += 1

            case .blockquote:
                var quoteBlocks: [(depth: Int, runs: [InlineRun])] = []
                while index < blocks.count, case .blockquote(let depth) = blocks[index].kind {
                    quoteBlocks.append((max(1, depth), blocks[index].runs))
                    index += 1
                }
                parts.append(serializeBlockquotes(quoteBlocks))

            case .listItem:
                var listBlocks: [(kind: ListItemKind, depth: Int, runs: [InlineRun])] = []
                while index < blocks.count, case .listItem(let itemKind, let depth) = blocks[index].kind {
                    listBlocks.append((itemKind, max(0, depth), blocks[index].runs))
                    index += 1
                }
                parts.append(serializeListItems(listBlocks))

            case .thematicBreak:
                parts.append("<hr>")
                index += 1

            case .codeBlock(let language):
                let trimmedLang = language.trimmingCharacters(in: .whitespacesAndNewlines)
                let escapedCode = escapeHTMLText(block.plainText)
                if trimmedLang.isEmpty {
                    parts.append("<pre><code>\(escapedCode)</code></pre>")
                } else {
                    let escapedLang = escapeHTMLAttribute(trimmedLang)
                    parts.append("<pre><code class=\"language-\(escapedLang)\">\(escapedCode)</code></pre>")
                }
                index += 1

            case .table(let table):
                parts.append(serializeTable(table))
                index += 1

            case .image(let image):
                parts.append(serializeImage(image))
                index += 1

            case .htmlComment, .htmlBlock, .rawMarkdown:
                parts.append("<p>\(escapeHTMLText(block.plainText))</p>")
                index += 1
            }
        }

        return parts.joined(separator: "\n")
    }

    func serializeInlineRuns(_ runs: [InlineRun]) -> String {
        var output = ""
        var index = 0
        while index < runs.count {
            let run = runs[index]
            if let destination = run.linkDestination {
                var groupHTML = ""
                var cursor = index
                while cursor < runs.count, runs[cursor].linkDestination == destination {
                    groupHTML += serializeStyledRun(runs[cursor])
                    cursor += 1
                }
                if !groupHTML.isEmpty {
                    let escapedHref = escapeHTMLAttribute(destination)
                    output += "<a href=\"\(escapedHref)\">\(groupHTML)</a>"
                }
                index = cursor
            } else {
                output += serializeStyledRun(run)
                index += 1
            }
        }
        return output
    }

    private func serializeStyledRun(_ run: InlineRun) -> String {
        guard !run.text.isEmpty else { return "" }
        var piece = escapeHTMLText(run.text)
        if run.style.contains(.code) {
            piece = "<code>\(piece)</code>"
        }
        if run.style.contains(.bold) {
            piece = "<strong>\(piece)</strong>"
        }
        if run.style.contains(.italic) {
            piece = "<em>\(piece)</em>"
        }
        if run.style.contains(.strikethrough) {
            piece = "<del>\(piece)</del>"
        }
        return piece
    }

    private func serializeBlockquotes(_ items: [(depth: Int, runs: [InlineRun])]) -> String {
        var output = ""
        var currentDepth = 0
        for item in items {
            while currentDepth < item.depth {
                output += "<blockquote>"
                currentDepth += 1
            }
            while currentDepth > item.depth {
                output += "</blockquote>"
                currentDepth -= 1
            }
            output += "<p>\(serializeInlineRuns(item.runs))</p>"
        }
        while currentDepth > 0 {
            output += "</blockquote>"
            currentDepth -= 1
        }
        return output
    }

    private func serializeListItems(_ items: [(kind: ListItemKind, depth: Int, runs: [InlineRun])]) -> String {
        enum ContainerTag: Equatable {
            case ul
            case ol
        }

        struct OpenList {
            let tag: ContainerTag
            var hasOpenItem: Bool
        }

        func containerTag(for kind: ListItemKind) -> ContainerTag {
            if case .ordered = kind {
                return .ol
            }
            return .ul
        }

        func openingTag(for kind: ListItemKind) -> String {
            switch kind {
            case .ordered(let number):
                return number > 1 ? "<ol start=\"\(number)\">" : "<ol>"
            case .unordered, .task:
                return "<ul>"
            }
        }

        func closingTag(for tag: ContainerTag) -> String {
            tag == .ol ? "</ol>" : "</ul>"
        }

        var output = ""
        var stack: [OpenList] = []

        let baseDepth = items.map(\.depth).min() ?? 0
        for item in items {
            let normalizedDepth = max(0, item.depth - baseDepth)
            let desiredTag = containerTag(for: item.kind)

            // Close deeper lists when outdenting.
            while stack.count > normalizedDepth + 1 {
                let closed = stack.removeLast()
                if closed.hasOpenItem {
                    output += "</li>"
                }
                output += closingTag(for: closed.tag)
            }

            // If at the same depth with a different list type (e.g. ul -> ol), switch container.
            if stack.count == normalizedDepth + 1, let top = stack.last, top.tag != desiredTag {
                let closed = stack.removeLast()
                if closed.hasOpenItem {
                    output += "</li>"
                }
                output += closingTag(for: closed.tag)
            }

            // Open nested list levels if indenting deeper.
            while stack.count < normalizedDepth + 1 {
                if !stack.isEmpty && !stack[stack.count - 1].hasOpenItem {
                    output += "<li>"
                    stack[stack.count - 1].hasOpenItem = true
                }
                let isTargetLevel = stack.count == normalizedDepth
                output += isTargetLevel ? openingTag(for: item.kind) : "<ul>"
                stack.append(OpenList(tag: isTargetLevel ? desiredTag : .ul, hasOpenItem: false))
            }

            // Close previous sibling <li> at the current depth.
            if let lastIdx = stack.indices.last, stack[lastIdx].hasOpenItem {
                output += "</li>"
                stack[lastIdx].hasOpenItem = false
            }

            output += "<li>"
            if case .task(let checked) = item.kind {
                output += checked
                    ? "<input type=\"checkbox\" checked disabled> "
                    : "<input type=\"checkbox\" disabled> "
            }
            output += serializeInlineRuns(item.runs)
            stack[stack.count - 1].hasOpenItem = true
        }

        while !stack.isEmpty {
            let closed = stack.removeLast()
            if closed.hasOpenItem {
                output += "</li>"
            }
            output += closingTag(for: closed.tag)
        }

        return output
    }

    private func serializeTable(_ table: TableData) -> String {
        func alignmentStyle(_ alignment: TableColumnAlignment) -> String {
            " style=\"text-align: \(alignment.rawValue);\""
        }

        var html = "<table><thead><tr>"
        for (col, cell) in table.headers.enumerated() {
            let alignment = col < table.alignments.count ? table.alignments[col] : .left
            html += "<th\(alignmentStyle(alignment))>\(serializeInlineRuns(cell.runs))</th>"
        }
        html += "</tr></thead>"

        if !table.rows.isEmpty {
            html += "<tbody>"
            for row in table.rows {
                html += "<tr>"
                for (col, cell) in row.enumerated() {
                    let alignment = col < table.alignments.count ? table.alignments[col] : .left
                    html += "<td\(alignmentStyle(alignment))>\(serializeInlineRuns(cell.runs))</td>"
                }
                html += "</tr>"
            }
            html += "</tbody>"
        }
        html += "</table>"
        return html
    }

    private func serializeImage(_ image: ImageData) -> String {
        let escapedSrc = escapeHTMLAttribute(image.source)
        let escapedAlt = escapeHTMLAttribute(image.altText)
        if let title = image.title, !title.isEmpty {
            let escapedTitle = escapeHTMLAttribute(title)
            return "<img src=\"\(escapedSrc)\" alt=\"\(escapedAlt)\" title=\"\(escapedTitle)\">"
        }
        return "<img src=\"\(escapedSrc)\" alt=\"\(escapedAlt)\">"
    }

    func escapeHTMLText(_ text: String) -> String {
        escapeHTML(text, escapeQuotes: false)
    }

    func escapeHTMLAttribute(_ text: String) -> String {
        escapeHTML(text, escapeQuotes: true)
    }

    private func escapeHTML(_ text: String, escapeQuotes: Bool) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        for ch in text {
            switch ch {
            case "&":
                result += "&amp;"
            case "<":
                result += "&lt;"
            case ">":
                result += "&gt;"
            case "\"" where escapeQuotes:
                result += "&quot;"
            default:
                result.append(ch)
            }
        }
        return result
    }
}
