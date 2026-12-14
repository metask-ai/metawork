import { useEffect, useRef } from "react";
import type {
  TaskActionBlocker,
  TaskSummary,
} from "../../contracts/contracts.ts";
import { Button } from "../../components/ui/button.tsx";
import { DiagnosticDisclosure } from "../../components/ui/DiagnosticDisclosure.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { Tooltip } from "../../components/ui/tooltip.tsx";
import { useI18n } from "../../i18n/context.ts";
import {
  formatDateTime,
  taskActionBlockerMessageId,
} from "../../i18n/formatters.ts";

export type ArchivedTasksProps = {
  tasks: TaskSummary[];
  query: string;
  pending: Record<string, string>;
  errors?: Record<string, string>;
  diagnostics?: Record<string, string>;
  synchronized: boolean;
  onQuery: (query: string) => void;
  onRestore: (task: TaskSummary) => void;
  onDelete: (task: TaskSummary) => void;
};

export function ArchivedTasks({
  tasks,
  query,
  pending,
  errors = {},
  diagnostics = {},
  synchronized,
  onQuery,
  onRestore,
  onDelete,
}: ArchivedTasksProps) {
  const { locale, t } = useI18n();
  const heading = useRef<HTMLHeadingElement>(null);
  const list = useRef<HTMLUListElement>(null);
  const lastFocusedTask = useRef<string | null>(null);
  useEffect(() => {
    heading.current?.focus();
  }, []);
  const archived = tasks
    .filter((task) => task.archived)
    .sort((a, b) => {
      const left = BigInt(a.recentOrder),
        right = BigInt(b.recentOrder);
      return left > right ? -1 : left < right ? 1 : 0;
    });
  const needle = query.trim().toLocaleLowerCase();
  const visible = archived.filter((task) =>
    task.title.toLocaleLowerCase().includes(needle),
  );
  const visibleIds = visible.map((task) => task.id).join(",");
  useEffect(() => {
    if (
      lastFocusedTask.current &&
      !visible.some((task) => task.id === lastFocusedTask.current) &&
      document.activeElement === document.body
    ) {
      (
        list.current?.querySelector<HTMLElement>("button:not(:disabled)") ??
        heading.current
      )?.focus();
      lastFocusedTask.current = null;
    }
  }, [visibleIds]);
  return (
    <section id="settings-archived" className="settings-section">
      <div className="settings-section-heading">
        <h2 ref={heading} tabIndex={-1}>
          {t("settings.archived_tasks")}
        </h2>
      </div>
      <div className="archived-tasks">
        {archived.length > 0 && (
          <div className="archived-task-toolbar">
            <label className="archived-task-search">
              <Icon name="search" />
              <span className="sr-only">{t("archive.search")}</span>
              <input
                className="focus-ring"
                type="search"
                value={query}
                onChange={(event) => onQuery(event.target.value)}
                placeholder={t("archive.search")}
              />
            </label>
            <span className="archived-task-count">
              {needle
                ? t("archive.filtered_count", {
                    matched: visible.length,
                    count: archived.length,
                  })
                : t("archive.count", { count: archived.length })}
            </span>
          </div>
        )}
        {!synchronized && (
          <p className="archived-task-sync" role="status">
            {t("archive.sync_unavailable")}
          </p>
        )}
        <ul
          ref={list}
          className="settings-preference-list archived-task-list"
          aria-label={t("settings.archived_tasks")}
        >
          {visible.map((task) => {
            const replyTime = task.lastReplyAtUnixMs
              ? new Date(Number(task.lastReplyAtUnixMs))
              : null;
            const busy = !synchronized || `task:${task.id}` in pending;
            return (
              <li
                className="settings-row archived-task-row"
                key={task.id}
                onFocusCapture={() => {
                  lastFocusedTask.current = task.id;
                }}
                data-archived-task-id={task.id}
              >
                <div className="archived-task-copy">
                  <span className="archived-task-title">
                    {task.title || t("task.item", { id: task.id })}
                  </span>
                  {replyTime && (
                    <p className="archived-task-time">
                      <time dateTime={replyTime.toISOString()}>
                        {formatDateTime(locale, replyTime)}
                      </time>
                    </p>
                  )}
                  {errors[task.id] && <p role="alert">{errors[task.id]}</p>}
                  {diagnostics[task.id] && (
                    <DiagnosticDisclosure
                      label={t("task.operation_diagnostics")}
                    >
                      <pre className="feedback-notice-details">
                        {diagnostics[task.id]}
                      </pre>
                    </DiagnosticDisclosure>
                  )}
                  {task.historyReadOnly && (
                    <p>{t("archive.history_read_only")}</p>
                  )}
                  {task.deletionStatus !== "idle" && (
                    <p role="status">
                      {t(
                        task.deletionStatus === "deleting"
                          ? "archive.deleting"
                          : "task.delete_failed",
                      )}
                    </p>
                  )}
                </div>
                <div className="archived-task-actions">
                  <ArchivedTaskAction
                    icon="archive-restore"
                    label={t("task.restore")}
                    busy={busy}
                    blocker={task.archiveBlocker}
                    onClick={() => onRestore(task)}
                  />
                  <ArchivedTaskAction
                    icon="trash"
                    label={t(
                      task.deletionStatus === "failed"
                        ? "task.delete_retry"
                        : "task.delete",
                    )}
                    busy={busy}
                    blocker={task.deleteBlocker}
                    onClick={() => onDelete(task)}
                  />
                </div>
              </li>
            );
          })}
        </ul>
        {synchronized && visible.length === 0 && (
          <div className="archived-task-empty" role="status">
            <Icon name={archived.length === 0 ? "archive" : "search"} />
            {t(archived.length === 0 ? "archive.empty" : "archive.no_results")}
          </div>
        )}
      </div>
    </section>
  );
}

function ArchivedTaskAction({
  icon,
  label,
  busy,
  blocker,
  onClick,
}: {
  icon: "archive-restore" | "trash";
  label: string;
  busy: boolean;
  blocker: TaskActionBlocker | null;
  onClick: () => void;
}) {
  const { t } = useI18n();
  return (
    <Tooltip.Root>
      <Tooltip.Trigger
        render={
          <Button
            type="button"
            variant="ghost"
            size="icon"
            className="text-base pointer-coarse:size-11"
            aria-label={label}
            disabled={busy || blocker !== null}
            onClick={onClick}
          />
        }
      >
        <Icon name={icon} />
      </Tooltip.Trigger>
      <Tooltip.Portal>
        <Tooltip.Positioner side="top" className="z-[60]">
          <Tooltip.Popup role="tooltip">
            {label}
            {blocker && <div>{t(taskActionBlockerMessageId(blocker))}</div>}
          </Tooltip.Popup>
        </Tooltip.Positioner>
      </Tooltip.Portal>
    </Tooltip.Root>
  );
}
