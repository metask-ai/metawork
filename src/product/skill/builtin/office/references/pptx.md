# PowerPoint layouts and shapes

Use `pptx.Presentation()` for a new deck or `pptx.Presentation(source)` to retain an existing theme. Select a layout from the intended master by its name and placeholders. Placeholder indices identify slots in that layout and may be sparse.

## Edit the intended slide

Identify the slide by its title and nearby shapes. Select the target placeholder, table cell or text run. Assigning to `shape.text` or `text_frame.text` replaces the text structure and can drop run formatting, links and paragraph levels. For a small edit, change the text of the matching run. Inspect grouped shapes recursively when the target is inside a group.

Keep the slide's layout, master and relationships intact. Copying shape XML to another slide can leave image, chart or hyperlink references pointing to the wrong part. For a chart data change, inspect its series and categories and use the chart API for the supported chart type. Check embedded media and speaker notes if the deck depends on them.

## Verify the saved copy

Reopen with `pptx.Presentation(output)`. Compare slide count and order, the target title or cell, untouched placeholders and relevant chart series or media relationships. Use `ReadOffice` to read the changed slide and a neighboring slide by their titles. Text order alone cannot confirm fit, overlap, fonts or placement on a rendered slide.
