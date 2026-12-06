import { useEffect, useRef, useState } from "react";

import {
  savedSessionSources,
  type SavedSessionEntry,
  type SavedSessionFailure,
  type SavedSessionImport,
  type SavedSessionList,
  type SavedSessionSource,
} from "../../bridge/saved-sessions.ts";
import { Button } from "../../components/ui/button.tsx";
import { Dialog } from "../../components/ui/dialog.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { Menu } from "../../components/ui/menu.tsx";
import { useI18n, type MessageId } from "../../i18n/context.ts";

export type SavedSessionActionsProps = {
  /**
   * The project directory the new Task would work in. Sessions are saved per
   * directory, so without one there is nothing to list and nowhere to import.
   */
  workspace: { id: string; epoch: string; name: string } | null;
  disabled: boolean;
  list(workspaceId: string, epoch: string): Promise<SavedSessionList>;
  importFrom(
    workspaceId: string,
    epoch: string,
    source: SavedSessionSource,
  ): Promise<SavedSessionImport>;
  /**
   * Opens the Task that continues the session, creating it when none does.
   * Resolves to why it could not, or null once the Task is being opened.
   */
  open(session: SavedSessionEntry): Promise<MessageId | null>;
};

const sourceLabels: Record<SavedSessionSource, MessageId> = {
  "claude-code": "saved_session.source.claude_code",
  codex: "saved_session.source.codex",
  workbuddy: "saved_session.source.workbuddy",
  dsh: "saved_session.source.dsh",
};

function failureMessage(state: SavedSessionFailure): MessageId {
  switch (state) {
    case "source_rejected":
      return "saved_session.failure.source_rejected";
    case "source_unreadable":
      return "saved_session.failure.source_unreadable";
    case "workspace_unavailable":
      return "saved_session.failure.workspace_unavailable";
    case "busy":
      return "saved_session.failure.busy";
    default:
      return "saved_session.failure.unavailable";
  }
}

/**
 * The two ways a new Task starts from a conversation that already exists:
 * one the MetaCodes CLI saved in the project directory, or one another agent
 * saved, imported into it.
 */
export function SavedSessionActions({
  workspace,
  disabled,
  list,
  importFrom,
  open,
}: SavedSessionActionsProps) {
  const { t } = useI18n();
  const [picking, setPicking] = useState(false);
  const [busy, setBusy] = useState(false);
  const [notice, setNotice] = useState<MessageId | null>(null);
  const live = useRef(true);
  useEffect(() => {
    live.current = true;
    return () => {
      live.current = false;
    };
  }, []);
  // What was said about one directory says nothing about another.
  const workspaceId = workspace?.id ?? null;
  useEffect(() => setNotice(null), [workspaceId]);

  async function importSession(source: SavedSessionSource) {
    if (!workspace || busy) return;
    setBusy(true);
    setNotice(null);
    try {
      const imported = await importFrom(workspace.id, workspace.epoch, source);
      if (!live.current || imported.state === "cancelled") return;
      if (imported.state !== "ready")
        return setNotice(failureMessage(imported.state));
      const failure = await open(imported.session);
      if (live.current) setNotice(failure);
    } catch {
      if (live.current) setNotice("saved_session.failure.unavailable");
    } finally {
      if (live.current) setBusy(false);
    }
  }

  const unavailable = disabled || busy || !workspace;
  return (
    <div className="saved-session-actions">
      <span className="saved-session-actions-label">
        {t("saved_session.continue_from")}
      </span>
      <Button
        variant="ghost"
        size="sm"
        disabled={unavailable}
        onClick={() => {
          setNotice(null);
          setPicking(true);
        }}
      >
        <Icon name="terminal" />
        {t("saved_session.open_cli")}
      </Button>
      <Menu.Root>
        <Menu.Trigger
          disabled={unavailable}
          render={<Button variant="ghost" size="sm" />}
        >
          <Icon name="upload" />
          {t(busy ? "saved_session.importing" : "saved_session.import")}
          <Icon name="chevron" />
        </Menu.Trigger>
        <Menu.Portal>
          <Menu.Positioner align="start">
            <Menu.Popup>
              {savedSessionSources.map((source) => (
                <Menu.Item
                  key={source}
                  onClick={() => void importSession(source)}
                >
                  {t(sourceLabels[source])}
                </Menu.Item>
              ))}
            </Menu.Popup>
          </Menu.Positioner>
        </Menu.Portal>
      </Menu.Root>
      {!workspace && (
        <small className="saved-session-actions-hint">
          {t("saved_session.needs_project")}
        </small>
      )}
      {notice && (
        <p className="saved-session-actions-notice" role="alert">
          {t(notice)}
        </p>
      )}
      {workspace && (
        <Dialog.Root open={picking} onOpenChange={setPicking}>
          <Dialog.Portal>
            <Dialog.Backdrop />
            <Dialog.Popup className="saved-session-dialog">
              <Dialog.Title>{t("saved_session.open_cli")}</Dialog.Title>
              <Dialog.Description>
                {t("saved_session.open_cli_body", { project: workspace.name })}
              </Dialog.Description>
              {picking && (
                <SavedSessionPicker
                  key={`${workspace.id}:${workspace.epoch}`}
                  load={() => list(workspace.id, workspace.epoch)}
                  open={open}
                  onOpened={() => setPicking(false)}
                />
              )}
              <div className="saved-session-dialog-footer">
                <Dialog.Close render={<Button variant="secondary" size="sm" />}>
                  {t("common.close")}
                </Dialog.Close>
              </div>
            </Dialog.Popup>
          </Dialog.Portal>
        </Dialog.Root>
      )}
    </div>
  );
}

function SavedSessionPicker({
  load,
  open,
  onOpened,
}: {
  load(): Promise<SavedSessionList>;
  open(session: SavedSessionEntry): Promise<MessageId | null>;
  onOpened(): void;
}) {
  const { t, locale } = useI18n();
  const [listing, setListing] = useState<SavedSessionList | null>(null);
  const [opening, setOpening] = useState<string | null>(null);
  const [notice, setNotice] = useState<MessageId | null>(null);
  const [attempt, setAttempt] = useState(0);
  const loadRef = useRef(load);
  loadRef.current = load;
  useEffect(() => {
    let live = true;
    setListing(null);
    loadRef
      .current()
      .then((result) => {
        if (live) setListing(result);
      })
      .catch(() => {
        if (live) setListing({ state: "failed" });
      });
    return () => {
      live = false;
    };
  }, [attempt]);

  async function choose(session: SavedSessionEntry) {
    if (opening) return;
    setOpening(session.sessionId);
    setNotice(null);
    try {
      const failure = await open(session);
      if (failure) setNotice(failure);
      else onOpened();
    } catch {
      setNotice("saved_session.failure.unavailable");
    } finally {
      setOpening(null);
    }
  }

  if (!listing)
    return (
      <p className="saved-session-status" role="status">
        {t("common.loading")}
      </p>
    );
  if (listing.state !== "ready")
    return (
      <div className="saved-session-status" role="alert">
        <p>{t(failureMessage(listing.state))}</p>
        <Button
          variant="secondary"
          size="sm"
          onClick={() => setAttempt((value) => value + 1)}
        >
          {t("transcript.retry")}
        </Button>
      </div>
    );
  if (listing.sessions.length === 0)
    return (
      <p className="saved-session-status" role="status">
        {t("saved_session.none")}
      </p>
    );
  const formatter = new Intl.DateTimeFormat(
    locale === "pseudo" ? "en-US" : locale,
    { dateStyle: "medium", timeStyle: "short" },
  );
  return (
    <>
      <ul
        className="saved-session-list"
        aria-label={t("saved_session.open_cli")}
      >
        {listing.sessions.map((session) => (
          <li key={session.sessionId}>
            <button
              type="button"
              className="saved-session-row focus-ring"
              disabled={opening !== null}
              aria-busy={opening === session.sessionId || undefined}
              onClick={() => void choose(session)}
            >
              <span className="saved-session-row-text">
                <strong>{session.title || t("saved_session.untitled")}</strong>
                <small>
                  {t("saved_session.message_count", {
                    count: session.messageCount,
                  })}
                  {session.modifiedAtUnixMs > 0 &&
                    ` · ${formatter.format(session.modifiedAtUnixMs)}`}
                </small>
              </span>
              {session.taskId !== null && (
                <span className="saved-session-row-badge">
                  {t("saved_session.already_task")}
                </span>
              )}
              <Icon name="arrow-right" />
            </button>
          </li>
        ))}
      </ul>
      {listing.truncated && (
        <p className="saved-session-status" role="note">
          {t("saved_session.list_truncated")}
        </p>
      )}
      {notice && (
        <p className="saved-session-actions-notice" role="alert">
          {t(notice)}
        </p>
      )}
    </>
  );
}
