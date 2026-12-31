import type { ReactNode } from "react";

import { Markdown } from "../../components/ai/Markdown.tsx";
import type { AccountView } from "../../contracts/contracts.ts";
import type { FileContent } from "../../contracts/knowledge.ts";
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

/** Text the service did not write as Markdown, kept as it is. */
function verbatim(text: string) {
  const longest = Math.max(
    2,
    ...(text.match(/`+/gu) ?? []).map((run) => run.length),
  );
  const fence = "`".repeat(longest + 1);
  return `${fence}\n${text}\n${fence}`;
}

function KnowledgeContent({
  content,
  name,
}: {
  content: FileContent;
  name: string;
}) {
  const { t } = useI18n();
  if (content.kind === "image")
    return (
      <img
        className="knowledge-reading-image"
        src={`data:${content.mediaType};base64,${content.dataBase64}`}
        alt={name}
      />
    );
  return (
    <>
      {content.truncated && (
        <p className="knowledge-unavailable">
          {t("file_preview.state.truncated")}
        </p>
      )}
      {/* Nothing in it is loaded or opened: others wrote it. */}
      <Markdown interactive={false} textResourcesOnly typedLines>
        {content.markdown ? content.text : verbatim(content.text)}
      </Markdown>
    </>
  );
}

/** The knowledge page of the signed-in account, over the Host's reads. */
export function Knowledge({
  account,
  onLogin,
  onUse,
}: {
  account: Pick<AccountView, "state" | "accountId">;
  onLogin: () => void;
  /** Opens a new task that asks the space of this name. */
  onUse: (name: string) => void;
}) {
  const { t, locale } = useI18n();
  const knowledge = useKnowledge(account);
  const { opened, inspected, measures } = knowledge;
  const spaces = knowledge.spaces.map((space): KnowledgeSpace => {
    const measure = measures.get(space.id);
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
      unsupplied: ["wiki", "graph"],
      chatEnabled: space.state !== "unavailable" && space.files !== 0,
      counts: {
        files: space.files ?? undefined,
        pages: measure?.pages,
        bytes: measure?.bytes,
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
      reading={
        !inspected ? undefined : inspected.status === "loading" ? (
          loading
        ) : inspected.status !== "ready" ? (
          retry(knowledge.reloadFile)
        ) : inspected.content ? (
          <KnowledgeContent content={inspected.content} name={inspected.name} />
        ) : undefined
      }
      onInspect={knowledge.inspect}
      actions={{
        refreshShared: knowledge.reload,
        useInChat: (id) => {
          const space = spaces.find((space) => space.id === id);
          if (space) onUse(space.name);
        },
      }}
    />
  );
}
