# Excel formulas and cell types

Use `openpyxl.Workbook()` for a new workbook. For edits, open the source with `openpyxl.load_workbook(source, data_only=False)`. A workbook opened with `data_only=True` exposes cached results in place of formulas. Use that mode only on a separate read-only inspection of the file.

## Preserve workbook meaning

Locate cells by sheet name, headers and coordinates. Write formulas with a leading equals sign, keep identifiers with leading zeros as text, and preserve date types, the workbook's date system and number formats. For merged ranges, write to the top-left cell. Update only the required cells. Inserting or deleting rows can leave formulas, chart ranges and named ranges pointing at old coordinates.

Before saving an existing workbook, identify charts, drawings, external links and other features the user needs to retain. Some unsupported drawing or extension parts can be lost during a library round trip. Keep the original and compare the relevant parts before delivering the edited copy.

## Verify the saved copy

Reopen with formulas enabled and compare the exact formula strings, input values, sheet names, formats and merged ranges at the affected coordinates. With `ReadOffice`, locate the sheet and rows containing the changed labels or values. openpyxl does not calculate formulas. A cached result can be stale or absent after saving. State which formulas and inputs were checked and which results still require recalculation in a spreadsheet application.
