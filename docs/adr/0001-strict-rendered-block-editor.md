# Hybrid Block Architecture for Strict Rendered Mode

Leaf uses a hybrid block architecture for Rendered Mode: a structured Block AST is the single editing source of truth, contiguous text-based Blocks (paragraphs, headings, lists, blockquotes) are grouped into lightweight TextKit 2 Flow Segments, and interactive or visual Heavy Blocks (tables, code blocks, images, thematic breaks) are rendered as standalone native AppKit views stacked alongside those segments in an `NSScrollView`. AppKit owns the editing canvas, scrolling, IME, and document lifecycle, while SwiftUI provides the window shell, sidebar, outline, and settings.

## Considered Options

- **One `NSTextView` per Block**: simple 1-to-1 view mapping, but hundreds of independent `NSTextView` instances inflate memory and force re-implementing cross-paragraph selection, IME stitching, and spellcheck even between adjacent plain paragraphs.
- **Single-buffer TextKit 2 + `NSTextAttachmentViewProvider`**: minimizes view count and gives native prose selection, but fights TextKit 2 attachment bugs on dynamic-height interactive tables, scrollable code blocks, responder focus handoff, and smooth block animations.
- **WKWebView + ProseMirror / TipTap**: fastest path to Typora parity, but violates the pure Apple-native stack and ultra-low memory requirements.
- **Hybrid Block Architecture (chosen)**: keeps view count and memory low (a handful of Flow Segments plus Heavy Blocks), reuses native TextKit 2 for 90%+ of contiguous prose editing and Chinese IME, and gives tables, code blocks, and images clean AppKit views with 120Hz Core Animation transitions.

## Consequences

- Inserting or removing a Heavy Block inside a Flow Segment must dynamically split or merge adjacent Flow Segments, driven deterministically by AST diffs.
- Document-wide character-level selection (`DocumentSelection`) and global Undo/Redo must coordinate across Flow Segments and Heavy Blocks rather than relying on a single `NSTextView`.
- Blockquote borders, nested list markers/checkboxes, and heading layout inside Flow Segments rely on custom `NSTextLayoutFragment` rendering and should be validated early with a small prototype.
