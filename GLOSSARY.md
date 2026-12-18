# Leaf

A native macOS Markdown editor that provides an uncluttered, strict WYSIWYG writing experience over plain local Markdown files.

## Language

**Document**:
A single local Markdown (`.md`) file on disk, opened and saved directly without an application-managed database.
_Avoid_: Note, Page, Entry, File

**Workspace**:
A user-selected local folder shown in the sidebar for browsing and switching between Documents.
_Avoid_: Vault, Library, Project

**Rendered Mode**:
The default strict-WYSIWYG editing view where Markdown syntax markers are hidden after triggering and remain hidden even when the caret re-enters the formatted element.
_Avoid_: Preview Mode, Live Preview, Rich Mode

**Source Mode**:
The plain-text editing view that exposes the raw Markdown syntax of a Document, toggled manually by the user.
_Avoid_: Code Mode, Raw Mode, Markdown Mode

**Block**:
A structural unit of a Document — such as a heading, paragraph, list item, blockquote, code block, table, image, or thematic break — arranged in a hierarchy.
_Avoid_: Node, Element, Card, Section

**Inline Run**:
A contiguous span of text within a Block that shares the same inline styling (such as bold, italic, strikethrough, inline code, or link).
_Avoid_: Span, Fragment, Token, Range

**Dirty Block**:
A Block edited since the Document was last parsed, whose Markdown text must be regenerated on save while unmodified Blocks retain their original source text.
_Avoid_: Modified Node, Stale Block

**Outline**:
The live heading hierarchy derived from a Document's heading Blocks for navigation in the sidebar.
_Avoid_: TOC, Heading Tree, Index

**Flow Segment**:
A contiguous run of text-based Blocks (paragraphs, headings, lists, and blockquotes) presented as one continuous writing surface between Heavy Blocks.
_Avoid_: Prose Group, Text Chunk, Section

**Heavy Block**:
A standalone visual or interactive Block (table, code block, image, or thematic break) arranged independently between Flow Segments.
_Avoid_: Widget, Embed, Attachment, Card

**Document Selection**:
A cursor or highlighted range anchored by Block and offset that spans either inside a Flow Segment or continuously across Flow Segments and Heavy Blocks.
_Avoid_: Text Range, Multi-Selection

**Input Rule**:
A live Markdown trigger that converts typed syntax markers (such as `# ` or `**text**`) into formatted Blocks or Inline Runs after IME composition commits, hiding the markers in Rendered Mode.
_Avoid_: Autoformat, Shortcut, Macro, Regex Hook

**Asset Folder**:
The `./assets/` directory adjacent to a Document where pasted screenshots and externally dropped images are stored and referenced by relative path.
_Avoid_: Attachment Dir, Media Folder, Resource Store
