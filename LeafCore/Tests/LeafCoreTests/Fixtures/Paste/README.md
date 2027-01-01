# Offline Clipboard Paste Fixtures

Each subdirectory under `Fixtures/Paste/<fixture-id>/` stores one offline, sanitized clipboard sample:

- `metadata.json`: Source application/page, copy action (`button`, `select`, `copy`, `html-only`, `plain-text-only`), description, optional `pairWith`, and human review note.
- `input.html` (optional): Exact sanitized `public.html` representation. Omit when the source app/action did not populate HTML.
- `input.txt` (optional): Exact sanitized `public.utf8-plain-text` representation. Omit when the source app/action did not populate plain text.
- `expected.json`: Human-reviewed semantic Block/InlineRun/Code/Table expectation (independent of random `BlockID`, theme, and internal HTML tree).

## Review Policy

- Keep missing clipboard formats absent; never fabricate a placeholder file.
- Every change to `expected.json` must be reviewed by a human against the intended user-visible document. Never snapshot a known bug as an expected output.
