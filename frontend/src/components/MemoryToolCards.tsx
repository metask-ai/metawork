// ManageMemory in a Task: the tool card's account of what the Memory store
// did. A write's card is one line saying what the store wrote and where;
// opened, it shows the note's text as the Host's result carries it, the
// store's own write, never the call's arguments (docs/requirements.md §5.4).
import type {
  MemoryToolPresentation,
  MemoryToolResult,
} from "../contracts/memory-tool.ts";
import { useI18n } from "../i18n/context.ts";

type Translate = ReturnType<typeof useI18n>["t"];

const refusals = [
  "not_available",
  "no_project",
  "contains_credential",
  "scope_full",
  "exists",
  "not_found",
  "changed",
  "reserved_id",
  "invalid_id",
  "description_empty",
  "description_too_long",
  "description_not_one_line",
  "text_empty",
  "text_too_long",
  "invalid_text",
  "unreadable",
  "write_failed",
  "outcome_unknown",
  "busy",
  "cancelled",
  "unavailable",
  "invalid",
] as const;

export function memoryRefusalText(reason: string, t: Translate) {
  return (refusals as readonly string[]).includes(reason)
    ? t(`memory.tool.refusal.${reason as (typeof refusals)[number]}`)
    : t("memory.tool.refusal.unavailable");
}

type Written = Extract<
  MemoryToolResult,
  { status: "saved" | "updated" | "deleted" }
>;

function written(presentation: MemoryToolPresentation): Written | null {
  const result = presentation.result;
  return result?.status === "saved" ||
    result?.status === "updated" ||
    result?.status === "deleted"
    ? result
    : null;
}

function scopeLabel(result: Written, t: Translate) {
  if (result.scope === "global") return t("memory.tool.scope.global");
  return result.project === null
    ? t("memory.tool.scope.project_unnamed")
    : t("memory.tool.scope.project", { name: result.project });
}

/** The tool card's one line. */
export function memoryToolSummary(
  presentation: MemoryToolPresentation,
  t: Translate,
): string | null {
  const result = presentation.result;
  if (!result) return null;
  switch (result.status) {
    case "listed":
      return t("memory.tool.listed");
    case "viewed":
      return t("memory.tool.viewed", { description: result.description });
    case "saved":
    case "updated":
    case "deleted":
      return t(`memory.tool.${result.status}`, {
        description: result.note?.description ?? result.id,
        scope: scopeLabel(result, t),
      });
    case "refused":
      return memoryRefusalText(result.reason, t);
    case "invalid":
      return memoryRefusalText("invalid", t);
  }
}

/**
 * Whether the card opens: a write whose note the store let it show. A
 * deleted file whose content may not be shown has its line alone.
 */
export function memoryToolHasDetails(
  presentation: MemoryToolPresentation,
): boolean {
  return (written(presentation)?.note ?? null) !== null;
}

/**
 * The tool card opened: the note's text as the store wrote it, or what a
 * delete removed. Nothing to act on: the person changes notes by telling
 * MetaWork.
 */
export function MemoryToolDetails({
  presentation,
}: {
  presentation: MemoryToolPresentation;
}) {
  const { t } = useI18n();
  const note = written(presentation)?.note ?? null;
  if (note === null) return null;
  return (
    <div className="tool-detail-facts">
      <p className="memory-tool-text">{note.text}</p>
      <p className="memory-tool-hint">{t("memory.tool.hint")}</p>
    </div>
  );
}
