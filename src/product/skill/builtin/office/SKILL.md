---
name: office
description: "Create or edit Word (.docx), PowerPoint (.pptx) and Excel (.xlsx) files while keeping existing content and formatting, and calculate over spreadsheet data (.xlsx, .csv, .tsv) with scripts: count, sum, group, sort, filter or compare rows and sheets. To read, summarize or locate content, call ReadOffice instead."
---

Read source documents with `ReadOffice`: its first page is an overview; then read only what the task needs with `sheet`, `range` or `find`. To count, sum, group, sort, filter or compare across many rows or sheets, run a script instead of computing from pages.

Call `LoadOfficeDependencies` before writing or calculating. Only `ready` supplies the Python to run your script through the shell; it has python-docx, python-pptx, openpyxl, lxml and Pillow, and nothing else may be installed into it. For any other status, report it and stop: the product asks the user to download the component and lets them continue.

Work on a copy in the task workspace and keep the original unless the user asks to replace it. Change only what was asked. These calls silently lose content:
- Word: assigning `paragraph.text` or `cell.text` drops runs, links, fields and formatting; edit the matching run. Chinese, Japanese and Korean text needs a `w:eastAsia` font as well as `run.font.name`. Tracked changes, comment anchors, headers and footers are not in the body paragraph list; inspect them separately.
- PowerPoint: assigning `shape.text` or `text_frame.text` drops run formatting and paragraph levels; edit the run. Copying shape XML to another slide can leave images, charts or links pointing at the wrong part. Look inside grouped shapes. python-pptx cannot tell whether text fits its box.
- Excel: open with `data_only=False`; `data_only=True` replaces formulas with cached values. openpyxl writes formulas without results. Inserting or deleting rows does not update formulas, charts or named ranges. Keep leading zeros as text and keep date and number formats; write merged ranges to their top-left cell.
- Legacy `.doc`, `.ppt` and `.xls` files cannot be opened here; say so.

Reopen the saved file with the same library and compare the changed and nearby content with the source, then read it back with `ReadOffice`. Report what you checked and what still needs a visual check or recalculation in Office: pages are not rendered and formulas are not recalculated here. Deliver the verified file with `DeliverFile`.
