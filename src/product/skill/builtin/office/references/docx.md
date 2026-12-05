# Word paragraphs and tables

Use `docx.Document()` for a new document or `docx.Document(source)` to edit a copy. For new content, use named paragraph styles (such as Heading 1) and table styles so the document follows its template.

## Edit without losing structure

Locate the intended section by heading and nearby text. A paragraph can contain several styled runs, hyperlinks, fields, drawings or bookmarks. Assigning to `paragraph.text` collapses that structure. For a local correction, edit the matched plain-text run only after checking its boundaries. If the match spans a link, field or revision, inspect its structure before writing. Assigning to `cell.text` also replaces the cell's paragraphs.

Inspect tables, headers and footers separately from body paragraphs. Merged cells may occur at more than one grid position. Tracked insertions, deletions and comment anchors may be absent from high-level paragraph lists. Preserve untouched package parts and their relationships when they matter to the request. If the library loses required content on save, keep the source intact and report the affected feature.

## Verify the saved copy

Reopen with `docx.Document(output)`. Check the edited paragraph or table cell by its text and position, and compare nearby styles, link targets and any required headers, revisions or comments with the source. With `ReadOffice`, locate the heading and edited text or table value, continuing across result pages as needed. Use the library or package inspection for headers, revisions and comments. Text extraction cannot establish line breaks on the printed page, pagination or clipping.
