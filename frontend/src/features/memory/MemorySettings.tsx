import { useState, type Ref } from "react";
import {
  memoryTypes,
  type MemoryEntry,
  type MemoryFieldDefect,
  type MemoryListing,
  type MemoryScopeRef,
  type MemoryScopeView,
  type MemoryType,
  type MemoryUnreadableReason,
} from "../../contracts/memory.ts";
import { Button } from "../../components/ui/button.tsx";
import { useI18n, type MessageId } from "../../i18n/context.ts";
import { formatDateTime } from "../../i18n/formatters.ts";
import { isStaleHostCommand } from "../../services/react/settled-value.ts";
import type { MemorySettingsPort } from "./hooks.ts";

const encoder = new TextEncoder();

const typeMessages: Record<MemoryType, MessageId> = {
  user: "settings.memory.type.user",
  feedback: "settings.memory.type.feedback",
  project: "settings.memory.type.project",
  reference: "settings.memory.type.reference",
};

const unreadableMessages: Record<MemoryUnreadableReason, MessageId> = {
  invalid_name: "settings.memory.unreadable.invalid_name",
  invalid_format: "settings.memory.unreadable.invalid_format",
  too_large: "settings.memory.unreadable.too_large",
  read_failed: "settings.memory.unreadable.read_failed",
};

const fieldMessages: Record<MemoryFieldDefect, MessageId> = {
  description_empty: "settings.memory.field.description_empty",
  description_too_long: "settings.memory.field.description_too_long",
  description_not_one_line: "settings.memory.field.description_not_one_line",
  text_empty: "settings.memory.field.text_empty",
  text_too_long: "settings.memory.field.text_too_long",
  invalid_utf8: "settings.memory.field.invalid_utf8",
};

type Limits = Extract<MemoryListing, { state: "ready" }>["limits"];

function scopeRef(scope: MemoryScopeView): MemoryScopeRef {
  return scope.scope === "global"
    ? { scope: "global", projectKey: null }
    : { scope: "project", projectKey: scope.projectKey };
}

/**
 * Settings' Memory section: the switch, then every scope's notes, which the
 * person can open, edit and delete. Everything goes through the Host, and
 * its answers are the truth: an edit or delete made over an older version
 * is refused there, and the section reads the listing again after every
 * change. A note's text is read only when the person opens it.
 */
export function MemorySettings({
  port,
  disabled,
  headingRef,
}: {
  port: MemorySettingsPort;
  disabled: boolean;
  headingRef?: Ref<HTMLHeadingElement>;
}) {
  const { t } = useI18n();
  const listing = port.loading || port.failed ? null : port.listing?.value;
  const [switching, setSwitching] = useState(false);
  const [switchFailed, setSwitchFailed] = useState(false);

  async function setEnabled(enabled: boolean) {
    setSwitching(true);
    setSwitchFailed(false);
    try {
      const result = await port.setEnabled(enabled);
      if (result.outcome !== "saved") setSwitchFailed(true);
      port.reload();
    } catch (error) {
      if (isStaleHostCommand(error)) return;
      setSwitchFailed(true);
    } finally {
      setSwitching(false);
    }
  }

  return (
    <section id="settings-memory" className="settings-section">
      <div className="settings-section-heading">
        <h2 ref={headingRef} tabIndex={-1}>
          {t("settings.memory")}
        </h2>
      </div>
      <div className="settings-group">
        <div className="settings-instructions">
          <p>{t("settings.memory.help")}</p>
          <p>{t("settings.memory.where")}</p>
          {port.loading ? (
            <p role="status">{t("settings.memory.loading")}</p>
          ) : null}
          {port.failed ? (
            <div className="settings-instructions-notice" role="alert">
              <p className="settings-instructions-error">
                {t("settings.memory.load_failed")}
              </p>
              <Button
                variant="secondary"
                size="sm"
                disabled={disabled}
                onClick={() => port.reload()}
              >
                {t("settings.memory.reload")}
              </Button>
            </div>
          ) : null}
          {listing?.state === "unavailable" ? (
            <p className="settings-instructions-error" role="status">
              {t("settings.memory.unavailable")}
            </p>
          ) : null}
          {listing?.state === "ready" ? (
            <>
              <label className="settings-memory-switch">
                <input
                  type="checkbox"
                  className="focus-ring"
                  checked={listing.enabled}
                  disabled={disabled || switching}
                  onChange={(event) =>
                    void setEnabled(event.currentTarget.checked)
                  }
                />
                {t("settings.memory.enabled")}
              </label>
              {listing.settings === "unreadable" ? (
                <p role="status">{t("settings.memory.settings_unreadable")}</p>
              ) : null}
              {switchFailed ? (
                <p className="settings-instructions-error" role="alert">
                  {t("settings.memory.switch_failed")}
                </p>
              ) : null}
              {listing.scopes.map((scope) => (
                <MemoryScope
                  key={scope.projectKey ?? "global"}
                  scope={scope}
                  limits={listing.limits}
                  port={port}
                  disabled={disabled}
                />
              ))}
            </>
          ) : null}
        </div>
      </div>
    </section>
  );
}

function MemoryScope({
  scope,
  limits,
  port,
  disabled,
}: {
  scope: MemoryScopeView;
  limits: Limits;
  port: MemorySettingsPort;
  disabled: boolean;
}) {
  const { t } = useI18n();
  const title =
    scope.scope === "global"
      ? t("settings.memory.global")
      : (scope.name ?? t("settings.memory.project_unnamed"));
  return (
    <div className="settings-memory-scope">
      <h3 className="settings-group-label">
        {title}
        {scope.projectRemoved ? (
          <span className="settings-memory-removed">
            {t("settings.memory.project_removed")}
          </span>
        ) : null}
      </h3>
      {scope.root !== null ? (
        <code className="settings-instructions-path" title={scope.root}>
          {scope.root}
        </code>
      ) : null}
      {scope.entries.length === 0 ? (
        <p>{t("settings.memory.empty")}</p>
      ) : (
        <ul className="settings-memory-list" aria-label={title}>
          {scope.entries.map((entry) => (
            <MemoryEntryRow
              key={entry.file}
              scope={scopeRef(scope)}
              entry={entry}
              limits={limits}
              port={port}
              disabled={disabled}
            />
          ))}
        </ul>
      )}
    </div>
  );
}

type Draft = {
  version: string;
  type: MemoryType;
  description: string;
  text: string;
};

type Notice =
  { kind: "message"; id: MessageId } | { kind: "conflict" } | { kind: "saved" };

function MemoryEntryRow({
  scope,
  entry,
  limits,
  port,
  disabled,
}: {
  scope: MemoryScopeRef;
  entry: MemoryEntry;
  limits: Limits;
  port: MemorySettingsPort;
  disabled: boolean;
}) {
  const { t, locale } = useI18n();
  const [shown, setShown] = useState<Draft | null>(null);
  const [draft, setDraft] = useState<Draft | null>(null);
  const [confirming, setConfirming] = useState(false);
  const [busy, setBusy] = useState(false);
  const [notice, setNotice] = useState<Notice | null>(null);

  async function run(action: () => Promise<void>) {
    setBusy(true);
    setNotice(null);
    try {
      await action();
    } catch (error) {
      if (isStaleHostCommand(error)) return;
      setNotice({ kind: "message", id: "settings.memory.failed" });
    } finally {
      setBusy(false);
    }
  }

  const open = () =>
    run(async () => {
      const note = await port.view(scope, entry.file);
      if (note.outcome === "ready") {
        setShown({
          version: note.version,
          type: note.type,
          description: note.description,
          text: note.text,
        });
        return;
      }
      setNotice({
        kind: "message",
        id:
          note.outcome === "unreadable"
            ? unreadableMessages[note.reason]
            : note.outcome === "contains_credential"
              ? "settings.memory.contains_credential"
              : "settings.memory.gone",
      });
      port.reload();
    });

  const save = (value: Draft) =>
    run(async () => {
      const result = await port.update(scope, entry.file, value.version, {
        type: value.type,
        description: value.description,
        text: value.text,
      });
      switch (result.outcome) {
        case "saved":
          setDraft(null);
          setShown({ ...value, version: result.version });
          setNotice({ kind: "saved" });
          port.reload();
          return;
        case "conflict":
          setNotice({ kind: "conflict" });
          return;
        case "invalid":
          setNotice({ kind: "message", id: fieldMessages[result.field] });
          return;
        case "contains_credential":
          setNotice({
            kind: "message",
            id: "settings.memory.save_contains_credential",
          });
          return;
        case "missing":
        case "not_editable":
          setNotice({ kind: "message", id: "settings.memory.gone" });
          port.reload();
          return;
        case "outcome_unknown":
          setNotice({ kind: "message", id: "settings.memory.unknown" });
          port.reload();
          return;
        case "unavailable":
        case "failed":
          setNotice({ kind: "message", id: "settings.memory.failed" });
          return;
      }
    });

  const remove = () =>
    run(async () => {
      const result = await port.remove(scope, entry.file, entry.version);
      setConfirming(false);
      switch (result.outcome) {
        case "deleted":
        case "missing":
          port.reload();
          return;
        case "conflict":
          setNotice({ kind: "message", id: "settings.memory.delete_conflict" });
          port.reload();
          return;
        case "outcome_unknown":
          setNotice({ kind: "message", id: "settings.memory.unknown" });
          port.reload();
          return;
        case "unavailable":
        case "failed":
          setNotice({ kind: "message", id: "settings.memory.failed" });
          return;
      }
    });

  const reloadAfterConflict = () =>
    run(async () => {
      setDraft(null);
      setShown(null);
      port.reload();
    });

  const locked = disabled || busy;
  const descriptionBytes = draft ? encoder.encode(draft.description).length : 0;
  const textBytes = draft ? encoder.encode(draft.text).length : 0;
  const draftInvalid =
    draft !== null &&
    (draft.description.trim() === "" ||
      draft.text.trim() === "" ||
      /[\r\n]/.test(draft.description) ||
      descriptionBytes > limits.descriptionBytes ||
      textBytes > limits.textBytes);

  return (
    <li className="settings-memory-entry">
      <div className="settings-memory-entry-heading">
        {entry.state === "ready" ? (
          <>
            <span className="settings-memory-description">
              {entry.description}
            </span>
            <span className="settings-memory-meta">
              {t(typeMessages[entry.type])}
              {" · "}
              {formatDateTime(locale, new Date(entry.updated))}
            </span>
          </>
        ) : (
          <>
            <code className="settings-memory-file">{entry.file}</code>
            <span className="settings-instructions-error">
              {entry.state === "contains_credential"
                ? t("settings.memory.contains_credential")
                : t(unreadableMessages[entry.reason])}
            </span>
          </>
        )}
        <div className="settings-instructions-actions">
          {entry.state === "ready" ? (
            <>
              <Button
                variant="secondary"
                size="sm"
                disabled={locked || draft !== null}
                aria-expanded={shown !== null}
                onClick={() => (shown ? setShown(null) : void open())}
              >
                {shown
                  ? t("settings.memory.collapse")
                  : t("settings.memory.open")}
              </Button>
              <Button
                variant="secondary"
                size="sm"
                disabled={locked || shown === null || draft !== null}
                onClick={() => {
                  if (shown) setDraft({ ...shown });
                  setNotice(null);
                }}
              >
                {t("settings.memory.edit")}
              </Button>
            </>
          ) : null}
          <Button
            variant="secondary"
            size="sm"
            disabled={locked || draft !== null}
            onClick={() => setConfirming(true)}
          >
            {t("settings.memory.delete")}
          </Button>
        </div>
      </div>
      {shown !== null && draft === null ? (
        <p className="settings-memory-text">{shown.text}</p>
      ) : null}
      {draft !== null ? (
        <div className="settings-memory-editor">
          <label>
            {t("settings.memory.field.type")}
            <select
              className="focus-ring"
              value={draft.type}
              disabled={locked}
              onChange={(event) =>
                setDraft({
                  ...draft,
                  type: event.currentTarget.value as MemoryType,
                })
              }
            >
              {memoryTypes.map((type) => (
                <option key={type} value={type}>
                  {t(typeMessages[type])}
                </option>
              ))}
            </select>
          </label>
          <label>
            {t("settings.memory.field.description")}
            <input
              className="focus-ring"
              value={draft.description}
              disabled={locked}
              onChange={(event) =>
                setDraft({ ...draft, description: event.currentTarget.value })
              }
            />
          </label>
          <label>
            {t("settings.memory.field.text")}
            <textarea
              className="settings-instructions-editor focus-ring"
              value={draft.text}
              spellCheck={false}
              disabled={locked}
              onChange={(event) =>
                setDraft({ ...draft, text: event.currentTarget.value })
              }
            />
          </label>
          <div className="settings-instructions-meta">
            <span>
              {t("settings.memory.size", {
                bytes: String(textBytes),
                limit: String(limits.textBytes),
              })}
            </span>
            <div className="settings-instructions-actions">
              <Button
                variant="secondary"
                size="sm"
                disabled={locked}
                onClick={() => {
                  setDraft(null);
                  setNotice(null);
                }}
              >
                {t("settings.memory.cancel")}
              </Button>
              <Button
                variant="primary"
                size="sm"
                disabled={locked || draftInvalid}
                onClick={() => void save(draft)}
              >
                {busy ? t("settings.memory.saving") : t("settings.memory.save")}
              </Button>
            </div>
          </div>
        </div>
      ) : null}
      {confirming ? (
        <div className="settings-instructions-notice" role="alert">
          <p>{t("settings.memory.delete_confirm")}</p>
          <div className="settings-instructions-actions">
            <Button
              variant="secondary"
              size="sm"
              disabled={locked}
              onClick={() => setConfirming(false)}
            >
              {t("settings.memory.cancel")}
            </Button>
            <Button
              variant="primary"
              size="sm"
              disabled={locked}
              onClick={() => void remove()}
            >
              {t("settings.memory.delete")}
            </Button>
          </div>
        </div>
      ) : null}
      {notice?.kind === "saved" ? (
        <p role="status">{t("settings.memory.saved")}</p>
      ) : null}
      {notice?.kind === "message" ? (
        <p className="settings-instructions-error" role="alert">
          {t(notice.id)}
        </p>
      ) : null}
      {notice?.kind === "conflict" ? (
        <div className="settings-instructions-notice" role="alert">
          <p className="settings-instructions-error">
            {t("settings.memory.conflict")}
          </p>
          <Button
            variant="secondary"
            size="sm"
            disabled={locked}
            onClick={() => void reloadAfterConflict()}
          >
            {t("settings.memory.reload")}
          </Button>
        </div>
      ) : null}
    </li>
  );
}
