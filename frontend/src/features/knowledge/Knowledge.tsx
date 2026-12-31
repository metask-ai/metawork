import { useEffect, useRef, useState, type ReactNode } from "react";

import { Markdown } from "../../components/ai/Markdown.tsx";
import type { AccountView } from "../../contracts/contracts.ts";
import type { FileContent } from "../../contracts/knowledge.ts";
import { useI18n } from "../../i18n/context.ts";
import { formatFileSize } from "../../i18n/formatters.ts";
import {
  useKnowledge,
  useKnowledgeChanges,
  type ChangeOutcome,
  type KnowledgeStatus,
} from "./hooks.ts";
import type { KnowledgeActions, KnowledgeSpace } from "./knowledge-types.ts";
import { KnowledgePage } from "./KnowledgePage.tsx";
import { KnowledgeUpload } from "./KnowledgeUpload.tsx";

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
  const { opened, inspected, measures, reload } = knowledge;
  const changes = useKnowledgeChanges(
    account.accountId,
    knowledge.status === "ready",
  );
  const { upload } = changes;
  const [notice, setNotice] = useState<string | null>(null);
  const [closedUpload, setClosedUpload] = useState<string | null>(null);
  /** The own space whose deletion is asked about, and what it would take. */
  const [removing, setRemoving] = useState<{
    id: string;
    outcome?: ChangeOutcome;
  } | null>(null);
  const running = upload?.running ?? false;
  const wasRunning = useRef(running);
  useEffect(() => {
    if (wasRunning.current && !running) reload();
    wasRunning.current = running;
  }, [running, reload]);
  const nameOf = (id: string | undefined) =>
    knowledge.spaces.find((space) => space.id === id)?.name ?? "";
  /**
   * Makes a change and reads again. Answers the words of a plain no, for the
   * form that asked; the page itself says the rest.
   */
  async function apply(change: Promise<ChangeOutcome>, name = "") {
    setNotice(null);
    const { kind, message } = await change;
    if (kind === "stale") return null;
    if (kind === "unavailable") return t("knowledge.change_unavailable");
    reload();
    if (kind === "refused") return message ?? t("knowledge.change_refused");
    if (kind !== "done") setNotice(t(`knowledge.change_${kind}`, { name }));
    return null;
  }
  const settle = (change: Promise<ChangeOutcome>, name?: string) =>
    void apply(change, name).then((no) => no && setNotice(no));
  async function askRemoval(id: string | null) {
    setRemoving(id === null ? null : { id });
    if (id === null) return;
    const outcome = await changes.remove(id, null);
    setRemoving((asked) => (asked?.id === id ? { id, outcome } : asked));
  }
  function removalText({ id, outcome }: NonNullable<typeof removing>) {
    if (!outcome) return t("knowledge.removal_loading");
    if (!outcome.removal) return t("knowledge.removal_unknown");
    const { files, subscribers } = outcome.removal;
    const what = t("knowledge.removal_files", {
      name: nameOf(id),
      count: String(files),
    });
    return subscribers
      ? what +
          t("knowledge.removal_subscribers", { count: String(subscribers) })
      : what;
  }
  const actions: KnowledgeActions = {
    refreshShared: reload,
    useInChat: (id) => onUse(nameOf(id)),
    create: (name, description) => apply(changes.create({ name, description })),
    edit: (id, name, description) =>
      apply(changes.edit(id, { name, description })),
    // A shared space is only left, which takes no confirmation.
    remove: (id) =>
      settle(
        changes.remove(id, removing?.outcome?.removal?.confirmation ?? null),
        nameOf(id),
      ),
    removeMaterials: (id, names, folder) =>
      settle(
        changes.removeMaterial(id, folder ?? names[0]!, folder !== undefined),
      ),
    pickMaterials: async (folder, dropped, more) => {
      const answer = await changes.pick(folder, dropped, more);
      if (answer?.state === "ready")
        return {
          items: answer.picked.map(({ id, name }) => ({ name, pick: id })),
        };
      const tooMany = answer?.state === "too_many";
      return {
        error: t(
          tooMany ? "knowledge.upload_too_many" : "knowledge.drop_error",
        ),
      };
    },
    addMaterials: (id, { items }) => {
      const picks = items.flatMap((item) =>
        "pick" in item ? [item.pick] : [],
      );
      const links = items.flatMap((item) => ("url" in item ? [item.url] : []));
      setNotice(null);
      void changes.beginUpload(id, picks, links).then((begun) => {
        if (!begun) setNotice(t("knowledge.upload_not_begun"));
      });
    },
  };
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
      actions={actions}
      removal={
        removing
          ? { text: removalText(removing), ready: !!removing.outcome?.removal }
          : undefined
      }
      onRemoving={(id) => void askRemoval(id)}
      dropped={changes.dropped}
      status={
        knowledge.status === "ready" && (
          <>
            {notice && <KnowledgeNotice text={notice} />}
            {upload && upload.id !== closedUpload && (
              <KnowledgeUpload
                upload={upload}
                space={nameOf(upload.spaceId)}
                onStop={changes.stopUpload}
                onClose={() => setClosedUpload(upload.id)}
              />
            )}
          </>
        )
      }
    />
  );
}
