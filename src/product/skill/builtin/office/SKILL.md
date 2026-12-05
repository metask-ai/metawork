---
name: office
description: Create or edit Word (.docx), PowerPoint (.pptx), and Excel (.xlsx) files while preserving existing content and formatting. For a read-only request, use ReadOffice directly.
---

Skill resource directory: ${CLAUDE_SKILL_DIR}

In that directory, read the reference for the file you are writing: [Word](references/docx.md), [PowerPoint](references/pptx.md), or [Excel](references/xlsx.md).

Work on a copy in the task workspace. Identify the requested change and nearby content that must survive it. A paragraph replacement can erase links, a rebuilt slide can lose its layout, and saving cached cell values can destroy formulas.

Call `LoadOfficeDependencies` for authoring. Only `ready` supplies the interpreter to run the script through the shell. For any other state, report the returned status or reason and stop. The product handles download consent, progress, repair and the user's explicit Continue action, including in automatic approval mode.

Reopen the saved file with the same library and check the change and preserved content. Read the affected content back with `ReadOffice`, following its cursor as needed. Report the checks performed and any remaining visual or calculation uncertainty. This stage cannot render pages or recalculate formulas. Deliver the verified workspace file with `DeliverFile`.
