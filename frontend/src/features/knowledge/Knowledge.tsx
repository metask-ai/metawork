import type { ReactNode } from "react";

import type { AccountView } from "../../contracts/contracts.ts";
import { useI18n } from "../../i18n/context.ts";
import { formatFileSize } from "../../i18n/formatters.ts";
import { useKnowledge, type KnowledgeStatus } from "./hooks.ts";
import type { KnowledgeSpace } from "./knowledge-types.ts";
import { KnowledgePage } from "./KnowledgePage.tsx";

/** What stands where spaces or files would, and the one thing to do about it. */
function KnowledgeNotice({
  text,
  action,
  busy = false,
  onAction,
}: {
  text: string;
  action?: string;
  busy?: boolean;
  onAction?: () => void;
}) {
  return (
    <div className="knowledge-notice" role="status">
      <p>{text}</p>
      {action && (
        <button
          type="button"
          className="knowledge-primary focus-ring"
          disabled={busy}
          onClick={onAction}
        >
          {action}
        </button>
      )}
    </div>
  );
}

/** The knowledge page of the signed-in account, over the Host's reads. */
export function Knowledge({
  account,
  onLogin,
}: {
  account: Pick<AccountView, "state" | "accountId">;
  onLogin: () => void;
}) {
  const { t, locale } = useI18n();
  const knowledge = useKnowledge(account);
  const { opened, measures } = knowledge;
  const spaces = knowledge.spaces.map((space): KnowledgeSpace => {
    const measure = measures.get(space.id);
    const unreadable = space.state === "unavailable";
    return {
      ...space,
      files:
        opened?.id === space.id
          ? opened.files.map((file) => ({
              name: file.name,
              size:
                file.size === null
                  ? "—"
                  : formatFileSize(locale, String(file.size)),
              status: file.state,
              summary: file.summary || undefined,
            }))
          : [],
      omittedFiles: opened?.id === space.id ? opened.omitted : 0,
      pages: [],
      counts: {
        files: space.files,
        pages: measure?.pages ?? (unreadable ? 0 : undefined),
        bytes: measure?.bytes ?? (unreadable ? 0 : undefined),
      },
    };
  });
  const retry = (onAction: () => void) => (
    <KnowledgeNotice
      text={t("knowledge.unreachable")}
      action={t("knowledge.retry")}
      onAction={onAction}
    />
  );
  const loading = <KnowledgeNotice text={t("common.loading")} />;
  const notices: Record<Exclude<KnowledgeStatus, "ready">, () => ReactNode> = {
    loading: () => loading,
    signed_out: () => (
      <KnowledgeNotice
        text={t("knowledge.signed_out")}
        action={t("account.login")}
        busy={account.state === "authorizing"}
        onAction={onLogin}
      />
    ),
    not_started: () => (
      <KnowledgeNotice
        text={t(
          knowledge.startFailed
            ? "knowledge.start_failed"
            : "knowledge.start_hint",
        )}
        action={t("knowledge.start")}
        busy={knowledge.starting}
        onAction={knowledge.start}
      />
    ),
    unavailable: () => retry(knowledge.reload),
  };
  const closed =
    knowledge.spaces.find((space) => space.id === opened?.id)?.state ===
    "unavailable";
  return (
    <KnowledgePage
      spaces={knowledge.status === "ready" ? spaces : undefined}
      notice={
        knowledge.status === "ready" ? undefined : notices[knowledge.status]()
      }
      contents={
        !opened || opened.status === "ready" ? undefined : closed ? (
          <KnowledgeNotice text={t("knowledge.space_closed")} />
        ) : opened.status === "loading" ? (
          loading
        ) : (
          retry(knowledge.reloadFiles)
        )
      }
      onOpen={knowledge.open}
      actions={{ refreshShared: knowledge.reload }}
    />
  );
}
