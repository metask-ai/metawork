// ManageMemory in a Task: the tool card's account of what the Memory store
// did. A write's card shows the note as the Host's result carries it, the
// store's own write, never the call's arguments (docs/ui-design.md, 记忆).
import { Button } from "./ui/button.tsx";
import type {
  MemoryNoteContent,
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
    case "deleted": {
      const what = result.note?.description ?? result.id;
      return `${t(`memory.tool.${result.status}`, { description: what })} · ${scopeLabel(result, t)}`;
    }
    case "refused":
      return memoryRefusalText(result.reason, t);
    case "invalid":
      return memoryRefusalText("invalid", t);
  }
}

function Fact({ label, value }: { label: string; value: string }) {
  return (
    <p className="tool-detail-fact">
      <span>{label}</span>
      <span className="memory-tool-value">{value}</span>
    </p>
  );
}

function Note({ note, t }: { note: MemoryNoteContent; t: Translate }) {
  return (
    <>
      <Fact
        label={t("memory.tool.field.description")}
        value={note.description}
      />
      <Fact
        label={t("memory.tool.field.type")}
        value={t(`settings.memory.type.${note.type}`)}
      />
      <Fact label={t("memory.tool.field.text")} value={note.text} />
    </>
  );
}

/** The tool card's detail: the note as the store wrote it, and Settings. */
export function MemoryToolDetails({
  presentation,
  onOpenSettings,
}: {
  presentation: MemoryToolPresentation;
  /** Opens Settings at Memory. */
  onOpenSettings: () => void;
}) {
  const { t } = useI18n();
  const result = presentation.result;
  if (!result) return null;
  if (
    result.status !== "saved" &&
    result.status !== "updated" &&
    result.status !== "deleted"
  )
    return null;
  return (
    <div className="tool-detail-facts">
      <Fact
        label={t("memory.tool.field.scope")}
        value={scopeLabel(result, t)}
      />
      {result.status === "updated" && result.previous !== null && (
        <>
          <p className="memory-tool-heading">{t("memory.tool.before")}</p>
          <Note note={result.previous} t={t} />
          <p className="memory-tool-heading">{t("memory.tool.after")}</p>
        </>
      )}
      {result.note !== null && <Note note={result.note} t={t} />}
      <p className="memory-tool-hint">{t("memory.tool.hint")}</p>
      <Button variant="secondary" size="sm" onClick={onOpenSettings}>
        {t("memory.tool.open_settings")}
      </Button>
    </div>
  );
}
