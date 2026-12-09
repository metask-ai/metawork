import { layoutKnowledgeNetwork } from "./knowledge-network.ts";
import { useEffect, useMemo, useRef, useState } from "react";
import { Icon } from "../../components/ui/Icon.tsx";
import { Dialog } from "../../components/ui/dialog.tsx";
import { useI18n } from "../../i18n/context.ts";
import type { KnowledgeSpace } from "./knowledge-types.ts";
import { KnowledgeReadingPane } from "./KnowledgeReaders.tsx";

export function KnowledgeGraphPanel({ space }: { space: KnowledgeSpace }) {
  const { t } = useI18n();
  const [mode, setMode] = useState<"points" | "topics" | "links">(
    space.points?.length ? "points" : "topics",
  );
  const [query, setQuery] = useState("");
  const [zoom, setZoom] = useState(1);
  const [selected, setSelected] = useState<string | null>(null);
  const [reading, setReading] = useState<string | null>(null);
  const [collapsed, setCollapsed] = useState(false);
  const [topic, setTopic] = useState("");
  const [hover, setHover] = useState("");
  const [pan, setPan] = useState({ x: 0, y: 0 });
  const drag = useRef<{ x: number; y: number; px: number; py: number } | null>(
    null,
  );
  const canvas = useRef<HTMLDivElement>(null);
  const [size, setSize] = useState({ width: 1000, height: 420 });
  useEffect(() => {
    const element = canvas.current;
    if (!element) return;
    const measure = () => {
      if (element.clientWidth > 0 && element.clientHeight > 0)
        setSize((current) =>
          current.width === element.clientWidth &&
          current.height === element.clientHeight
            ? current
            : { width: element.clientWidth, height: element.clientHeight },
        );
    };
    measure();
    const observer = new ResizeObserver(measure);
    observer.observe(element);
    return () => observer.disconnect();
  }, []);
  const pages = space.pages;
  const points = space.points ?? [];
  const topics = [
    ...new Set(pages.map((page) => page.topic ?? t("knowledge.uncategorized"))),
  ];
  const pageNodes = pages.map((page) => ({
    id: `page:${page.title}`,
    label: page.title,
    pages: [page.title],
    kind: "page",
  }));
  const primaryNodes =
    mode === "points"
      ? points.map((point) => ({
          id: `point:${point.term}`,
          label: point.term,
          pages: point.pages,
          kind: "point",
        }))
      : topics.map((topic) => ({
          id: `topic:${topic}`,
          label: topic,
          pages: pages
            .filter(
              (page) => (page.topic ?? t("knowledge.uncategorized")) === topic,
            )
            .map((page) => page.title),
          kind: "topic",
        }));
  const nodes = mode === "links" ? pageNodes : [...primaryNodes, ...pageNodes];
  const filtered = nodes.filter(
    (node) =>
      node.label
        .toLocaleLowerCase()
        .includes(query.trim().toLocaleLowerCase()) &&
      (!topic ||
        node.pages.some((title) =>
          pages.some((page) => page.title === title && page.topic === topic),
        )),
  );
  const edgeIds =
    mode === "links"
      ? (space.links ?? []).map(([from, to]) => [`page:${from}`, `page:${to}`])
      : primaryNodes.flatMap((node) =>
          node.pages.map((page) => [node.id, `page:${page}`]),
        );
  const layoutKey = JSON.stringify([filtered, edgeIds]);
  const layout = useMemo(
    () => layoutKnowledgeNetwork(filtered, edgeIds, size.width, size.height),
    [layoutKey, size.width, size.height],
  );
  const links = edgeIds
    .map(([from, to]) => ({
      from: layout.find((node) => node.id === from),
      to: layout.find((node) => node.id === to),
    }))
    .filter((link) => link.from && link.to);
  const active = hover || selected;
  const neighbors = new Set(
    edgeIds.flatMap(([from, to]) =>
      from === active ? [to] : to === active ? [from] : [],
    ),
  );
  const selectedNode = nodes.find((node) => node.id === reading);
  function openNode(id: string) {
    setSelected(id);
    setReading(id);
    setCollapsed(false);
  }

  const selectedPages = pages.filter((page) =>
    selectedNode?.pages.includes(page.title),
  );
  return (
    <section
      className="knowledge-graph"
      aria-label={t("knowledge.graph_title")}
    >
      <header className="knowledge-section-title">
        <div>
          <h3>{t("knowledge.graph_title")}</h3>
          <p>
            {t("knowledge.graph_summary", {
              points: String(points.length),
              pages: String(pages.length),
              links: String(space.links?.length ?? 0),
            })}
          </p>
        </div>
        <div
          className="knowledge-segmented"
          aria-label={t("knowledge.graph_mode")}
        >
          {(["points", "topics", "links"] as const).map((id) => (
            <button
              type="button"
              key={id}
              aria-pressed={mode === id}
              onClick={() => {
                setMode(id);
                setQuery("");
                setSelected(null);
                setReading(null);
                setTopic("");
                setPan({ x: 0, y: 0 });
                setZoom(1);
              }}
            >
              {t(`knowledge.graph_${id}`)}
            </button>
          ))}
        </div>
      </header>
      <div className="knowledge-graph-toolbar">
        <label className="knowledge-panel-search">
          <Icon name="search" />
          <input
            value={query}
            onChange={(e) => setQuery(e.target.value)}
            aria-label={t("knowledge.graph_search")}
            placeholder={t("knowledge.graph_search")}
          />
        </label>
        <select
          value={topic}
          aria-label={t("knowledge.wiki_topic")}
          onChange={(e) => {
            setTopic(e.target.value);
            setSelected(null);
            setReading(null);
          }}
        >
          <option value="">{t("knowledge.all_topics")}</option>
          {topics.map((value) => (
            <option key={value}>{value}</option>
          ))}
        </select>
        <div>
          <button
            type="button"
            aria-label={t("knowledge.zoom_out")}
            onClick={() => setZoom((value) => Math.max(0.6, value - 0.2))}
          >
            <Icon name="minimize" />
          </button>
          <span>{Math.round(zoom * 100)}%</span>
          <button
            type="button"
            aria-label={t("knowledge.zoom_in")}
            onClick={() => setZoom((value) => Math.min(1.8, value + 0.2))}
          >
            <Icon name="plus" />
          </button>
          <button
            type="button"
            aria-label={t("knowledge.reset_view")}
            onClick={() => {
              setZoom(1);
              setPan({ x: 0, y: 0 });
            }}
          >
            <Icon name="refresh" />
          </button>
        </div>
      </div>
      <div
        className="knowledge-reader-split"
        data-open={Boolean(selectedNode) && !collapsed}
        data-collapsed={Boolean(selectedNode) && collapsed}
      >
        <div className="knowledge-reader-primary">
          <div
            className="knowledge-graph-canvas"
            ref={canvas}
            onPointerDown={(e) => {
              if (e.button !== 0 || (e.target as HTMLElement).closest("button"))
                return;
              drag.current = {
                x: e.clientX,
                y: e.clientY,
                px: pan.x,
                py: pan.y,
              };
              e.currentTarget.setPointerCapture(e.pointerId);
            }}
            onPointerMove={(e) => {
              if (drag.current)
                setPan({
                  x: drag.current.px + e.clientX - drag.current.x,
                  y: drag.current.py + e.clientY - drag.current.y,
                });
            }}
            onPointerUp={() => {
              drag.current = null;
            }}
            onPointerCancel={() => {
              drag.current = null;
            }}
          >
            <div
              className="knowledge-graph-zoom"
              style={{
                transform: `translate(${pan.x}px, ${pan.y}px) scale(${zoom})`,
              }}
            >
              <svg
                viewBox="0 0 100 100"
                preserveAspectRatio="none"
                aria-hidden="true"
              >
                {links.map((link, index) => (
                  <line
                    data-active={
                      active === link.from!.id || active === link.to!.id
                    }
                    key={index}
                    x1={link.from!.x}
                    y1={link.from!.y}
                    x2={link.to!.x}
                    y2={link.to!.y}
                  />
                ))}
              </svg>
              {layout.map((node) => (
                <button
                  type="button"
                  className="knowledge-network-node focus-ring"
                  data-kind={node.kind}
                  data-label-left={node.x > 68}
                  data-muted={
                    Boolean(active) &&
                    active !== node.id &&
                    !neighbors.has(node.id)
                  }
                  data-neighbor={neighbors.has(node.id)}
                  aria-pressed={selected === node.id}
                  style={{ left: `${node.x}%`, top: `${node.y}%` }}
                  key={node.id}
                  onMouseEnter={() => setHover(node.id)}
                  onMouseLeave={() => setHover("")}
                  onClick={() => {
                    if (selected === node.id) {
                      if (node.kind === "topic") {
                        setTopic(node.label);
                        setMode("links");
                        setSelected(null);
                      } else openNode(node.id);
                    } else setSelected(node.id);
                  }}
                  onDoubleClick={() => openNode(node.id)}
                  onKeyDown={(e) => {
                    if (e.key === "Enter" && selected === node.id) {
                      e.preventDefault();
                      openNode(node.id);
                    }
                  }}
                >
                  <i />
                  <span>{node.label}</span>
                  {selected === node.id && (
                    <small
                      onClick={(e) => {
                        e.stopPropagation();
                        openNode(node.id);
                      }}
                    >
                      {t("knowledge.read")}
                    </small>
                  )}
                </button>
              ))}
            </div>
            {!layout.length && (
              <div className="knowledge-empty">
                <Icon name="radar" />
                <h3>
                  {t(
                    query
                      ? "knowledge.graph_no_results"
                      : "knowledge.graph_empty",
                  )}
                </h3>
              </div>
            )}
            <button
              className="knowledge-graph-fullscreen"
              aria-label={t("knowledge.fullscreen")}
              onClick={() => {
                if (document.fullscreenElement) void document.exitFullscreen();
                else void canvas.current?.requestFullscreen();
              }}
            >
              <Icon name="maximize" />
            </button>
          </div>
        </div>
        {selectedNode && (
          <KnowledgeReadingPane
            title={selectedNode.label}
            kind={t(
              selectedNode.kind === "page"
                ? "knowledge.wiki"
                : "knowledge.knowledge_points",
            )}
            collapsed={collapsed}
            onCollapse={setCollapsed}
            onClose={() => setReading(null)}
          >
            <h4>{t("knowledge.related_wiki")}</h4>
            {selectedPages.map((page) => (
              <article key={page.title}>
                <h4>{page.title}</h4>
                <p>{page.body}</p>
              </article>
            ))}
          </KnowledgeReadingPane>
        )}
      </div>
      <p className="knowledge-graph-legend">
        {t("knowledge.graph_node_count", {
          count: String(layout.length),
          links: String(links.length),
        })}
      </p>
    </section>
  );
}

export function KnowledgeSharingPanel({
  space,
  preview,
  onUpdate,
  onRemove,
}: {
  space: KnowledgeSpace;
  preview: boolean;
  onUpdate?: (space: KnowledgeSpace) => void;
  onRemove?: () => void;
}) {
  const { t } = useI18n();
  const [view, setView] = useState<"channels" | "insights">("channels");
  const [dataView, setDataView] = useState<"members" | "activity">("members");
  const [shareOn, setShareOn] = useState(space.shareEnabled !== false);
  const [chatOn, setChatOn] = useState(space.chatEnabled !== false);
  const [revision, setRevision] = useState(space.shareRevision ?? 1);
  const [notice, setNotice] = useState("");
  const [agent, setAgent] = useState<string | null>(null);
  const [resetConfirm, setResetConfirm] = useState(false);
  const owned = !space.shared;
  const phrase = preview
    ? `${space.name} · DEMO-${space.id.toUpperCase()}-${revision}`
    : "—";
  const link = preview
    ? `https://example.invalid/knowledge/${encodeURIComponent(space.id)}?preview=${revision}`
    : "—";
  async function copy(value: string) {
    try {
      await navigator.clipboard.writeText(value);
      setNotice(t("knowledge.copied"));
    } catch {
      setNotice(t("knowledge.copy_failed"));
    }
  }
  return (
    <section className="knowledge-sharing" aria-label={t("knowledge.sharing")}>
      <div
        className="knowledge-segmented knowledge-sharing-views"
        aria-label={t("knowledge.sharing_views")}
      >
        {(["channels", "insights"] as const).map((id) => (
          <button
            key={id}
            type="button"
            aria-pressed={view === id}
            onClick={() => setView(id)}
          >
            {t(`knowledge.share_${id}`)}
          </button>
        ))}
      </div>
      {notice && (
        <p className="knowledge-share-notice" role="status">
          {notice}
        </p>
      )}
      {view === "channels" ? (
        <>
          <header className="knowledge-section-title">
            <h3>{t("knowledge.share_channels")}</h3>
            <label className="knowledge-share-switch">
              <span>
                {t(shareOn ? "knowledge.share_on" : "knowledge.share_off")}
              </span>
              <input
                type="checkbox"
                role="switch"
                aria-label={t("knowledge.share_channels")}
                checked={shareOn}
                disabled={!preview || !owned}
                onChange={(e) => {
                  setShareOn(e.target.checked);
                  onUpdate?.({ ...space, shareEnabled: e.target.checked });
                  setNotice("");
                }}
              />
            </label>
          </header>
          {!owned && (
            <p className="knowledge-sharing-help">
              {t("knowledge.shared_owner", { name: space.owner })}
            </p>
          )}
          {shareOn ? (
            <div className="knowledge-share-channels">
              {(
                [
                  ["phrase", phrase],
                  ["agent", link],
                ] as const
              ).map(([id, value]) => (
                <section key={id}>
                  <h4>
                    <Icon
                      name={id === "phrase" ? "messages" : "external-link"}
                    />
                    {t(`knowledge.share_${id}`)}
                  </h4>
                  <label>
                    {t(`knowledge.${id}_label`)}
                    <div className="knowledge-copy-row">
                      <textarea
                        rows={2}
                        readOnly
                        value={value}
                        aria-label={t(`knowledge.${id}_label`)}
                      />
                      <button
                        type="button"
                        disabled={!preview}
                        onClick={() => void copy(value)}
                      >
                        <Icon name="copy" />
                        {t("knowledge.copy")}
                      </button>
                    </div>
                  </label>
                  <p>{t(`knowledge.${id}_hint`)}</p>
                </section>
              ))}
              {owned && (
                <button
                  type="button"
                  className="knowledge-secondary"
                  disabled={!preview}
                  onClick={() => {
                    setResetConfirm(true);
                  }}
                >
                  <Icon name="refresh" />
                  {t("knowledge.reset_share")}
                </button>
              )}
            </div>
          ) : (
            <p className="knowledge-sharing-help">
              {t("knowledge.share_closed_hint")}
            </p>
          )}
          <div className="knowledge-chat-switch">
            <div>
              <h4>{t("knowledge.use_chat")}</h4>
              <p>{t("knowledge.chat_switch_hint")}</p>
            </div>
            <input
              type="checkbox"
              role="switch"
              aria-label={t("knowledge.use_chat")}
              checked={chatOn}
              disabled={!preview}
              onChange={(e) => {
                setChatOn(e.target.checked);
                onUpdate?.({ ...space, chatEnabled: e.target.checked });
                setNotice("");
              }}
            />
          </div>
          <section className="knowledge-agent-access">
            <h4>{t("knowledge.agent_access")}</h4>
            <div>
              {[
                "MetaWork",
                "MetaCode",
                "WorkBuddy",
                "Cursor",
                "VS Code",
                "Claude Code",
                "Codex",
              ].map((client) => (
                <button
                  type="button"
                  key={client}
                  onClick={() => setAgent(client)}
                >
                  <Icon name="mcp" />
                  {client}
                  <Icon name="external-link" />
                </button>
              ))}
            </div>
          </section>
        </>
      ) : owned ? (
        <>
          <dl className="knowledge-share-metrics">
            {(["calls", "visits", "visitors", "members"] as const).map((id) => (
              <div key={id}>
                <dt>{t(`knowledge.metric_${id}`)}</dt>
                <dd>
                  {id === "members"
                    ? (space.members?.length ?? space.metrics?.members ?? "—")
                    : (space.metrics?.[id] ?? "—")}
                </dd>
              </div>
            ))}
          </dl>
          <div className="knowledge-data-tabs">
            {(["members", "activity"] as const).map((id) => (
              <button
                type="button"
                key={id}
                aria-pressed={dataView === id}
                onClick={() => setDataView(id)}
              >
                {t(`knowledge.data_${id}`)}
              </button>
            ))}
          </div>
          {((dataView === "members" ? space.members : space.activity)?.length ??
            0) > 0 ? (
            <ul className="knowledge-access-list">
              {dataView === "members"
                ? space.members?.map((member, index) => (
                    <li key={member.name}>
                      <strong>{member.name}</strong>
                      <span>{member.type}</span>
                      <time>{member.at}</time>
                      <button
                        disabled={!preview}
                        onClick={() =>
                          onUpdate?.({
                            ...space,
                            members: space.members?.filter(
                              (_, i) => i !== index,
                            ),
                          })
                        }
                      >
                        {t("knowledge.remove")}
                      </button>
                    </li>
                  ))
                : space.activity?.map((item, index) => (
                    <li key={index}>
                      <strong>{item.name}</strong>
                      <span>{item.via}</span>
                      <time>{item.at}</time>
                    </li>
                  ))}
            </ul>
          ) : (
            <div className="knowledge-empty">
              <Icon name="account" />
              <h3>
                {t(
                  dataView === "members"
                    ? "knowledge.no_members"
                    : "knowledge.no_activity",
                )}
              </h3>
            </div>
          )}
        </>
      ) : (
        <div className="knowledge-empty">
          <Icon name="info" />
          <h3>{t("knowledge.owner_only")}</h3>
          <p>{t("knowledge.shared_owner", { name: space.owner })}</p>
        </div>
      )}
      {space.shared && onRemove && (
        <button className="knowledge-secondary" onClick={onRemove}>
          {t("knowledge.remove_shared")}
        </button>
      )}
      <Dialog.Root open={resetConfirm} onOpenChange={setResetConfirm}>
        <Dialog.Portal>
          <Dialog.Backdrop />
          <Dialog.Popup className="knowledge-create-dialog">
            <Dialog.Title>{t("knowledge.reset_share")}</Dialog.Title>
            <Dialog.Description>
              {t("knowledge.reset_share_confirm")}
            </Dialog.Description>
            <footer>
              <Dialog.Close>{t("common.cancel")}</Dialog.Close>
              <button
                className="knowledge-primary"
                onClick={() => {
                  setRevision((n) => n + 1);
                  onUpdate?.({ ...space, shareRevision: revision + 1 });
                  setResetConfirm(false);
                }}
              >
                {t("knowledge.confirm_reset")}
              </button>
            </footer>
          </Dialog.Popup>
        </Dialog.Portal>
      </Dialog.Root>
      <Dialog.Root
        open={Boolean(agent)}
        onOpenChange={(open) => {
          if (!open) setAgent(null);
        }}
      >
        <Dialog.Portal>
          <Dialog.Backdrop />
          <Dialog.Popup className="knowledge-create-dialog">
            <div className="knowledge-dialog-title">
              <Dialog.Title>
                {t("knowledge.connect_agent", { name: agent ?? "" })}
              </Dialog.Title>
              <Dialog.Close aria-label={t("common.close")}>
                <Icon name="close" />
              </Dialog.Close>
            </div>
            <Dialog.Description>
              {t("knowledge.agent_access_description", { name: agent ?? "" })}
            </Dialog.Description>
            <pre className="knowledge-agent-instructions">
              {agent === "Codex"
                ? "codex mcp add metamind-kb --url <MCP URL>"
                : agent === "Claude Code"
                  ? "claude mcp add --transport http -s user metamind-kb <MCP URL>"
                  : agent === "MetaCode"
                    ? "metacode mcp add metamind-kb --url <MCP URL>"
                    : agent === "WorkBuddy"
                      ? "~/.workbuddy/mcp.json"
                      : agent === "Cursor"
                        ? "~/.cursor/mcp.json"
                        : t("knowledge.agent_setup")}
            </pre>
            <p className="knowledge-sharing-help">
              {t("knowledge.agent_private_hint")}
            </p>
            <footer>
              <button
                className="knowledge-secondary"
                onClick={() =>
                  void copy(
                    agent === "Codex"
                      ? "codex mcp add metamind-kb --url <MCP URL>"
                      : agent === "Claude Code"
                        ? "claude mcp add --transport http -s user metamind-kb <MCP URL>"
                        : t("knowledge.agent_setup"),
                  )
                }
              >
                <Icon name="copy" />
                {t("knowledge.copy_instructions")}
              </button>
            </footer>
          </Dialog.Popup>
        </Dialog.Portal>
      </Dialog.Root>
    </section>
  );
}
