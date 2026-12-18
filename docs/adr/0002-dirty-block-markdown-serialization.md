# Dirty-Block Markdown Serialization

Each top-level parsed Block retains its original raw Markdown slice from disk; on save, untouched Blocks are written back verbatim and only Dirty Blocks are re-serialized into canonical Markdown. Even when multiple adjacent text Blocks share a single Flow Segment in the canvas, dirty tracking remains per top-level Block, and modified lists inherit their original list marker style where applicable. Switching from Source Mode back to Rendered Mode re-parses the document, refreshing raw slices and clearing dirty flags.

## Considered Options

- **Full canonical re-serialization**: simpler save pipeline and uniform output, but rewrites unrelated formatting (list markers, emphasis characters, blank lines) and pollutes Git diffs on externally authored Markdown files.
- **Dirty-block preservation (chosen)**: adds per-block dirty bookkeeping in the AST and undo snapshots in exchange for non-destructive local `.md` file editing.
