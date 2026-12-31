import { useLayoutEffect, useState, type ReactNode } from "react";
import { Markdown } from "../../components/ai/Markdown.tsx";
import { Dialog } from "../../components/ui/dialog.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n } from "../../i18n/context.ts";
import {
  knowledgeFileKind,
  type KnowledgeSpace,
  type KnowledgeDocument,
} from "./knowledge-types.ts";

export function KnowledgeReadingPane({
  title,
  kind,
  collapsed,
  onCollapse,
  onClose,
  children,
}: {
  title: string;
  kind: string;
  collapsed: boolean;
  onCollapse: (value: boolean) => void;
  onClose: () => void;
  children: ReactNode;
}) {
  const { t } = useI18n();
  return collapsed ? (
    <button
      type="button"
      className="knowledge-reading-rail focus-ring"
      aria-label={t("knowledge.expand_detail", { name: title })}
      onClick={() => onCollapse(false)}
    >
      <Icon name="arrow-left" />
      <span>{title}</span>
    </button>
  ) : (
    <aside
      className="knowledge-reading-pane"
      aria-label={title}
      onKeyDown={(event) => {
        if (event.key === "Escape") {
          event.stopPropagation();
          onCollapse(true);
        }
      }}
    >
      <button
        type="button"
        className="knowledge-reading-handle focus-ring"
        aria-label={t("knowledge.collapse_detail")}
        onClick={() => onCollapse(true)}
      >
        <Icon name="chevron-right" />
      </button>
      <header>
        <div>
          <p>{kind}</p>
          <h3>{title}</h3>
        </div>
        <button type="button" aria-label={t("common.close")} onClick={onClose}>
          <Icon name="close" />
        </button>
      </header>
      <div className="knowledge-reading-body">{children}</div>
    </aside>
  );
}
export function KnowledgeFilesPanel({
  space,
  onRemove,
  jump,
  onReadWiki,
  reading,
  onInspect,
}: {
  space: KnowledgeSpace;
  onRemove?: (id: string, names: string[], folder?: string) => void;
  jump?: string | null;
  onReadWiki: (title: string) => void;
  /** Stands in for the contents of the file looked at. */
  reading?: ReactNode;
  /** The user looks at a file, or no longer does; a stable function. */
  onInspect?: (name: string | null) => void;
}) {
  const { t } = useI18n();
  const [query, setQuery] = useState("");
  const [kind, setKind] = useState("");
  const [status, setStatus] = useState("");
  const [page, setPage] = useState(0);
  const [selected, setSelected] = useState<string | null>(jump ?? null);
  const [collapsed, setCollapsed] = useState(false);
  const [confirmDelete, setConfirmDelete] = useState(false);
  const [folder, setFolder] = useState<string | null>(null);
  const inFolder =
    folder === null
      ? []
      : space.files.filter((file) => file.name.startsWith(`${folder}/`));
  const records = space.files;
  const current = records.find((file) => file.name === selected);
  const inspected = current?.name;
  useLayoutEffect(() => {
    if (inspected === undefined) return;
    onInspect?.(inspected);
    return () => onInspect?.(null);
  }, [inspected, onInspect]);
  const related = space.pages.filter((doc) =>
    doc.references?.includes(selected ?? ""),
  );
  const matches = records.filter(
    (file) =>
      file.name
        .toLocaleLowerCase()
        .includes(query.trim().toLocaleLowerCase()) &&
      (!kind || knowledgeFileKind(file) === kind) &&
      (!status || file.status === status),
  );
  const pageCount = Math.max(1, Math.ceil(matches.length / 50));
  const activePage = Math.min(page, pageCount - 1);
  const visible = matches.slice(activePage * 50, activePage * 50 + 50);
  const openFile = (name: string) => {
    setSelected(name);
    setCollapsed(false);
    setConfirmDelete(false);
  };
  function outline(names: typeof visible, prefix = ""): ReactNode {
    const folders = new Map<string, typeof names>();
    const leaves: typeof names = [];
    names.forEach((file) => {
      const relative = file.name.slice(prefix.length);
      const slash =
        knowledgeFileKind(file) === "web" ? -1 : relative.indexOf("/");
      if (slash < 0) leaves.push(file);
      else {
        const folder = relative.slice(0, slash);
        folders.set(folder, [...(folders.get(folder) ?? []), file]);
      }
    });
    return (
      <ul className="knowledge-file-outline">
        {[...folders].map(([folder, files]) => (
          <li key={folder}>
            <details open>
              <summary>
                <Icon name="chevron" />
                {folder}
                {onRemove && (
                  <button
                    type="button"
                    className="knowledge-row-delete"
                    aria-label={t("knowledge.delete_folder", { name: folder })}
                    onClick={(event) => {
                      event.preventDefault();
                      setFolder(prefix + folder);
                    }}
                  >
                    <Icon name="close" />
                  </button>
                )}
              </summary>
              {outline(files, `${prefix}${folder}/`)}
            </details>
          </li>
        ))}
        {leaves.map((file) => (
          <li key={file.name}>
            <button
              type="button"
              className="knowledge-outline-file focus-ring"
              aria-label={t("knowledge.inspect_file", { name: file.name })}
              onClick={() => openFile(file.name)}
            >
              <Icon
                name={
                  knowledgeFileKind(file) === "image"
                    ? "image"
                    : knowledgeFileKind(file) === "video"
                      ? "video"
                      : knowledgeFileKind(file) === "archive"
                        ? "archive"
                        : "skill-file"
                }
              />
              <span>
                {knowledgeFileKind(file) === "web"
                  ? file.name
                  : file.name.split("/").pop()}
              </span>
              <small data-ready={file.status === "ready"}>
                {t(`knowledge.status_${file.status}`)}
              </small>
            </button>
          </li>
        ))}
      </ul>
    );
  }
  return (
    <div
      className="knowledge-reader-split"
      data-open={Boolean(current) && !collapsed}
      data-collapsed={Boolean(current) && collapsed}
    >
      <section className="knowledge-reader-primary">
        <dl className="knowledge-mini-stats">
          <div>
            <dt>{t("knowledge.file_records")}</dt>
            <dd>
              {records.length}
              <span>{t("knowledge.record_unit")}</span>
            </dd>
          </div>
          <div>
            <dt>{t("knowledge.material_count")}</dt>
            <dd>
              {records.filter((file) => file.status !== "deleted").length}
              <span>{t("knowledge.material_unit")}</span>
            </dd>
          </div>
        </dl>
        <div className="knowledge-reader-filters">
          <label className="knowledge-panel-search">
            <Icon name="search" />
            <input
              type="search"
              aria-label={t("knowledge.search_files")}
              placeholder={t("knowledge.search_files")}
              value={query}
              onChange={(e) => {
                setQuery(e.target.value);
                setPage(0);
              }}
            />
          </label>
          <select
            aria-label={t("knowledge.file_type")}
            value={kind}
            onChange={(e) => {
              setKind(e.target.value);
              setPage(0);
            }}
          >
            <option value="">{t("knowledge.all_types")}</option>
            {[...new Set(records.map(knowledgeFileKind))].map((value) => (
              <option key={value} value={value}>
                {t(`knowledge.kind_${value}`)}
              </option>
            ))}
          </select>
          <select
            aria-label={t("knowledge.file_status")}
            value={status}
            onChange={(e) => {
              setStatus(e.target.value);
              setPage(0);
            }}
          >
            <option value="">{t("knowledge.all_statuses")}</option>
            {[...new Set(records.map((file) => file.status))].map((value) => (
              <option key={value} value={value}>
                {t(`knowledge.status_${value}`)}
              </option>
            ))}
          </select>
        </div>
        {Boolean(space.omittedFiles) && (
          <p className="knowledge-unavailable">
            {t("knowledge.files_omitted", {
              count: String(records.length),
              total: String(records.length + (space.omittedFiles ?? 0)),
            })}
          </p>
        )}
        {matches.length ? (
          <>
            {outline(visible)}
            <div className="knowledge-pagination">
              <span>
                {t("knowledge.record_count", { count: String(matches.length) })}
              </span>
              <div>
                <button
                  disabled={activePage === 0}
                  aria-label={t("knowledge.previous_files")}
                  onClick={() => setPage(activePage - 1)}
                >
                  <Icon name="arrow-left" />
                </button>
                <span>
                  {activePage + 1} / {pageCount}
                </span>
                <button
                  disabled={activePage === pageCount - 1}
                  aria-label={t("knowledge.next_files")}
                  onClick={() => setPage(activePage + 1)}
                >
                  <Icon name="arrow-right" />
                </button>
              </div>
            </div>
          </>
        ) : (
          <div className="knowledge-empty">
            <Icon name="skill-file" />
            <h3>
              {t(
                records.length
                  ? "knowledge.no_file_matches"
                  : "knowledge.no_materials",
              )}
            </h3>
          </div>
        )}
      </section>
      <Dialog.Root
        open={folder !== null}
        onOpenChange={(open) => {
          if (!open) setFolder(null);
        }}
      >
        <Dialog.Portal>
          <Dialog.Backdrop />
          <Dialog.Popup className="knowledge-create-dialog">
            <Dialog.Title>
              {t("knowledge.delete_folder", { name: folder ?? "" })}
            </Dialog.Title>
            <Dialog.Description>
              {t("knowledge.delete_folder_confirm", {
                // The folder goes whole, with what the list left out.
                count: `${inFolder.length}${space.omittedFiles ? "+" : ""}`,
              })}
            </Dialog.Description>
            <footer>
              <Dialog.Close>{t("common.cancel")}</Dialog.Close>
              <button
                className="knowledge-primary"
                onClick={() => {
                  if (folder === null) return;
                  onRemove?.(
                    space.id,
                    inFolder.map((file) => file.name),
                    folder,
                  );
                  setFolder(null);
                }}
              >
                {t("knowledge.confirm_delete")}
              </button>
            </footer>
          </Dialog.Popup>
        </Dialog.Portal>
      </Dialog.Root>
      {current && (
        <KnowledgeReadingPane
          title={current.name.split("/").pop() ?? current.name}
          kind={t("knowledge.files")}
          collapsed={collapsed}
          onCollapse={setCollapsed}
          onClose={() => setSelected(null)}
        >
          <dl className="knowledge-detail-facts">
            <div>
              <dt>{t("knowledge.file_type")}</dt>
              <dd>{t(`knowledge.kind_${knowledgeFileKind(current)}`)}</dd>
            </div>
            <div>
              <dt>{t("knowledge.file_status")}</dt>
              <dd>{t(`knowledge.status_${current.status}`)}</dd>
            </div>
            <div>
              <dt>{t("knowledge.file_size")}</dt>
              <dd>{current.size}</dd>
            </div>
          </dl>
          {current.summary && (
            <>
              <h4>{t("knowledge.file_summary")}</h4>
              <p>{current.summary}</p>
            </>
          )}
          {reading ? (
            reading
          ) : current.body ? (
            <Markdown interactive={false} typedLines>
              {current.body}
            </Markdown>
          ) : (
            <p>{t("knowledge.no_readable_content")}</p>
          )}
          {related.length > 0 && (
            <section className="knowledge-reading-related">
              <h4>{t("knowledge.related_wiki")}</h4>
              {related.map((doc) => (
                <button key={doc.title} onClick={() => onReadWiki(doc.title)}>
                  <span>{doc.title}</span>
                  <Icon name="arrow-right" />
                </button>
              ))}
            </section>
          )}
          {onRemove && current.status !== "deleted" && (
            <div className="knowledge-detail-delete">
              <p>
                {t(
                  current.status === "ready"
                    ? "knowledge.delete_ready_hint"
                    : "knowledge.delete_pending_hint",
                )}
              </p>
              {confirmDelete ? (
                <>
                  <p>{t("knowledge.delete_file_confirm")}</p>
                  <button
                    onClick={() => {
                      onRemove(space.id, [current.name]);
                      setConfirmDelete(false);
                    }}
                  >
                    {t("knowledge.confirm_delete")}
                  </button>
                  <button onClick={() => setConfirmDelete(false)}>
                    {t("common.cancel")}
                  </button>
                </>
              ) : (
                <button onClick={() => setConfirmDelete(true)}>
                  <Icon name="trash" />
                  {t("knowledge.delete_file")}
                </button>
              )}
            </div>
          )}
        </KnowledgeReadingPane>
      )}
    </div>
  );
}
export function KnowledgeWikiPanel({
  space,
  jump,
  onReadFile,
}: {
  space: KnowledgeSpace;
  jump?: string | null;
  onReadFile: (name: string) => void;
}) {
  const { t } = useI18n();
  const [query, setQuery] = useState("");
  const [topic, setTopic] = useState("");
  const [selected, setSelected] = useState<string | null>(jump ?? null);
  const [collapsed, setCollapsed] = useState(false);
  const topics = [
    ...new Set(
      space.pages.map((page) => page.topic ?? t("knowledge.uncategorized")),
    ),
  ];
  const sources = [
    ...new Set(space.pages.flatMap((page) => page.references ?? [])),
  ];
  const matches = space.pages.filter(
    (page) =>
      (!topic || (page.topic ?? t("knowledge.uncategorized")) === topic) &&
      `${page.title} ${page.topic ?? ""}`
        .toLocaleLowerCase()
        .includes(query.toLocaleLowerCase()),
  );
  const current = space.pages.find((page) => page.title === selected);
  const index = space.pages.findIndex((page) => page.title === selected);
  function row(page: KnowledgeDocument, child = false) {
    return (
      <li key={page.title}>
        <button
          type="button"
          className="knowledge-wiki-index-row focus-ring"
          data-child={child}
          aria-current={selected === page.title ? "page" : undefined}
          onClick={() => {
            setSelected(page.title);
            setCollapsed(false);
          }}
        >
          <span>{page.title}</span>
          <small>
            {t("knowledge.reference_count", {
              count: String(page.references?.length ?? 0),
            })}
          </small>
        </button>
        {!child && matches.some((doc) => doc.parent === page.title) && (
          <ul>
            {matches
              .filter((doc) => doc.parent === page.title)
              .map((doc) => row(doc, true))}
          </ul>
        )}
      </li>
    );
  }
  return (
    <div
      className="knowledge-reader-split"
      data-open={Boolean(current) && !collapsed}
      data-collapsed={Boolean(current) && collapsed}
    >
      <section className="knowledge-reader-primary">
        <dl className="knowledge-mini-stats knowledge-wiki-stats">
          {(
            [
              ["wiki_pages", space.pages.length],
              ["topic_count", topics.length],
              ["knowledge_points", space.points?.length ?? 0],
              ["reference_sources", sources.length],
              [
                "reference_fragments",
                space.pages.reduce(
                  (n, page) => n + (page.references?.length ?? 0),
                  0,
                ),
              ],
            ] as const
          ).map(([label, count]) => (
            <div key={label}>
              <dt>{t(`knowledge.${label}`)}</dt>
              <dd>{count}</dd>
            </div>
          ))}
        </dl>
        <div className="knowledge-reader-filters">
          <label className="knowledge-panel-search">
            <Icon name="search" />
            <input
              value={query}
              onChange={(e) => setQuery(e.target.value)}
              aria-label={t("knowledge.search_wiki")}
              placeholder={t("knowledge.search_wiki")}
            />
          </label>
          <select
            value={topic}
            aria-label={t("knowledge.wiki_topic")}
            onChange={(e) => setTopic(e.target.value)}
          >
            <option value="">{t("knowledge.all_topics")}</option>
            {topics.map((value) => (
              <option key={value}>{value}</option>
            ))}
          </select>
        </div>
        <ul className="knowledge-wiki-outline">
          {matches
            .filter(
              (page) =>
                !page.parent || !matches.some((p) => p.title === page.parent),
            )
            .map((page) => row(page))}
        </ul>
        {!matches.length && (
          <div className="knowledge-empty">
            <Icon name="book" />
            <h3>{t("knowledge.no_wiki")}</h3>
          </div>
        )}
        <p className="knowledge-wiki-count">
          {t("knowledge.page_number", { count: String(matches.length) })}
        </p>
      </section>
      {current && (
        <KnowledgeReadingPane
          title={current.title}
          kind={`Wiki · ${current.topic ?? t("knowledge.uncategorized")}`}
          collapsed={collapsed}
          onCollapse={setCollapsed}
          onClose={() => setSelected(null)}
        >
          <div className="knowledge-pagination">
            <span>
              {index + 1} / {space.pages.length}
            </span>
            <div>
              <button
                disabled={index <= 0}
                aria-label={t("knowledge.previous_wiki")}
                onClick={() => setSelected(space.pages[index - 1].title)}
              >
                <Icon name="arrow-left" />
              </button>
              <button
                disabled={index >= space.pages.length - 1}
                aria-label={t("knowledge.next_wiki")}
                onClick={() => setSelected(space.pages[index + 1].title)}
              >
                <Icon name="arrow-right" />
              </button>
            </div>
          </div>
          <Markdown interactive={false} typedLines>
            {current.body}
          </Markdown>
          {Boolean(current.references?.length) && (
            <section className="knowledge-reading-related">
              <h4>{t("knowledge.reference_sources")}</h4>
              {current.references?.map((file, i) => (
                <button key={file} onClick={() => onReadFile(file)}>
                  <span>
                    [{i + 1}] {file.split("/").pop()}
                  </span>
                  <Icon name="arrow-right" />
                </button>
              ))}
            </section>
          )}
        </KnowledgeReadingPane>
      )}
    </div>
  );
}
