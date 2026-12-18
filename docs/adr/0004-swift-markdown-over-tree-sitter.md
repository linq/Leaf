# Use `swift-markdown` Instead of `SwiftTreeSitter` for Document Parsing

Leaf uses Apple's `swift-markdown` (`cmark-gfm`) behind a parser boundary rather than `SwiftTreeSitter` with `tree-sitter-markdown`. In Leaf's strict Rendered Mode, keystroke editing mutates the Block AST and Flow Segments directly via lightweight Input Rules rather than re-parsing raw Markdown on every keystroke, so Tree-sitter's incremental raw-text parsing advantage is rarely exercised, while `swift-markdown` delivers spec-accurate CommonMark/GFM semantics and `SourceRange` offsets for Dirty-Block Serialization without managing dual block/inline Tree-sitter grammars or resident C parser state.

## Considered Options

- **`SwiftTreeSitter` + `tree-sitter-markdown`**: excels at error-tolerant incremental parsing for raw-source / Live Preview editors, but splits Markdown into two separate grammars (block + inline injection), yields syntax-highlighting CSTs that require heavy semantic translation, and adds C runtime and grammar footprint.
- **`swift-markdown` (chosen)**: official Swift package backed by `cmark-gfm`, parses typical 50 KB documents in 1–2 ms, provides typed GFM AST nodes with `SourceRange` for dirty-block preservation, and keeps binary size and memory minimal.
