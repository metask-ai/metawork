import {
  KnowledgeGraphPanel,
  KnowledgeSharingPanel,
} from "./KnowledgeDetailPanels.tsx";
import { useState } from "react";
import { Icon } from "../../components/ui/Icon.tsx";
import { Dialog } from "../../components/ui/dialog.tsx";
import { useI18n } from "../../i18n/context.ts";

export type { KnowledgeSpace } from "./knowledge-types.ts";
import {
  knowledgeDroppedFiles,
  type KnowledgeSpace,
} from "./knowledge-types.ts";
import {
  KnowledgeFilesPanel,
  KnowledgeWikiPanel,
} from "./KnowledgeReaders.tsx";
import { KnowledgeMaterialsDialog } from "./KnowledgeMaterialsDialog.tsx";
import { KnowledgeGuide } from "./KnowledgeGuide.tsx";
import { Menu } from "../../components/ui/menu.tsx";
type Category = "mine" | "shared";

/** Display only until a Host-owned knowledge service is available. */
export function KnowledgePage({
  initialSpaces = [],
  preview = false,
  onUseSpace,
}: {
  initialSpaces?: KnowledgeSpace[];
  preview?: boolean;
  onUseSpace?: (space: KnowledgeSpace) => void;
}) {
  const { t } = useI18n();
  const [spaces, setSpaces] = useState(initialSpaces);
  const [category, setCategory] = useState<Category>("mine");
  const [currentId, setCurrentId] = useState<string | null>(null);
  const [tab, setTab] = useState<"files" | "wiki" | "graph" | "sharing">(
    "files",
  );
  const [pageTitle, setPageTitle] = useState<string | null>(null);
  const [creating, setCreating] = useState(false);
  const [name, setName] = useState("");
  const [description, setDescription] = useState("");
  const [sidebarOpen, setSidebarOpen] = useState(true);
  const [editing, setEditing] = useState(false);
  const [dragging, setDragging] = useState(false);
  const [materialsOpen, setMaterialsOpen] = useState(false);
  const [organizeOnly, setOrganizeOnly] = useState(false);
  const [deleting, setDeleting] = useState(false);
  const [receiving, setReceiving] = useState(false);
  const [shareInput, setShareInput] = useState("");
  const [shareError, setShareError] = useState("");
  const [fileJump, setFileJump] = useState<string | null>(null);
  const [jumpRevision, setJumpRevision] = useState(0);
  function updateSpace(space: KnowledgeSpace) {
    setSpaces((all) =>
      all.map((entry) => (entry.id === space.id ? space : entry)),
    );
  }
  function readFile(name: string) {
    setFileJump(name);
    setTab("files");
    setJumpRevision((n) => n + 1);
  }
  function readWiki(title: string) {
    setPageTitle(title);
    setTab("wiki");
    setJumpRevision((n) => n + 1);
  }
  function addShared() {
    setShareInput("");
    setShareError("");
    setReceiving(true);
  }

  const current = spaces.find((space) => space.id === currentId);
  const filtered = spaces.filter(
    (space) =>
      (category !== "mine" || !space.shared) &&
      (category !== "shared" || space.shared),
  );
  const contentBytes = filtered.reduce(
    (total, space) =>
      total +
      space.pages.reduce(
        (bytes, page) => bytes + new TextEncoder().encode(page.body).byteLength,
        0,
      ),
    0,
  );
  const [guideOpen, setGuideOpen] = useState(false);
  function openCreate() {
    setGuideOpen(false);
    setEditing(false);
    setName("");
    setDescription("");
    setCreating(true);
  }
  const fileCount = filtered.reduce(
    (total, space) => total + space.files.length,
    0,
  );
  const pageCount = filtered.reduce(
    (total, space) => total + space.pages.length,
    0,
  );
  function selectCategory(next: Category) {
    setCategory(next);
    setCurrentId(null);
    setPageTitle(null);
  }
  return (
    <section
      data-reader={Boolean(current)}
      data-sidebar-collapsed={!sidebarOpen}
      data-guide={guideOpen}
      onDragOver={(event) => {
        if (
          current &&
          !current.shared &&
          preview &&
          Array.from(event.dataTransfer.types).includes("Files")
        ) {
          event.preventDefault();
          setDragging(true);
        }
      }}
      onDragLeave={(event) => {
        if (!event.currentTarget.contains(event.relatedTarget as Node | null))
          setDragging(false);
      }}
      onDrop={async (event) => {
        if (!current || current.shared || !preview) return;
        event.preventDefault();
        setDragging(false);
        const files = await knowledgeDroppedFiles(event.dataTransfer);
        updateSpace({
          ...current,
          files: [
            ...current.files,
            ...files.filter(
              (file) =>
                !current.files.some((existing) => existing.name === file.name),
            ),
          ],
        });
      }}
      className="knowledge-page"
      aria-label={t("knowledge.title")}
    >
      {!current && !guideOpen && (
        <aside className="knowledge-sidebar">
          <div className="knowledge-sidebar-heading">
            <h1>{t("knowledge.title")}</h1>
            <button
              type="button"
              aria-label={t("knowledge.collapse_sidebar")}
              onClick={() => setSidebarOpen(false)}
            >
              <Icon name="sidebar" />
            </button>
          </div>
          <nav aria-label={t("knowledge.navigation")}>
            {(
              [
                ["mine", "account"],
                ["shared", "messages"],
              ] as const
            ).map(([id, icon]) => (
              <button
                type="button"
                key={id}
                className="focus-ring"
                aria-current={!current && category === id ? "page" : undefined}
                onClick={() => selectCategory(id)}
              >
                <Icon name={icon} />
                <span>{t(`knowledge.${id}`)}</span>
                {preview && (id === "mine" || id === "shared") && (
                  <small>
                    {
                      spaces.filter((s) => s.shared === (id === "shared"))
                        .length
                    }
                  </small>
                )}
              </button>
            ))}
          </nav>
        </aside>
      )}
      <div className="knowledge-content">
        {guideOpen ? (
          <KnowledgeGuide
            onBack={() => setGuideOpen(false)}
            onCreate={openCreate}
          />
        ) : (
          <>
            {!current && !sidebarOpen && (
              <button
                className="knowledge-expand-sidebar"
                aria-label={t("knowledge.expand_sidebar")}
                onClick={() => setSidebarOpen(true)}
              >
                <Icon name="sidebar" />
              </button>
            )}
            <header className="knowledge-header">
              <div>
                {current && (
                  <button
                    type="button"
                    className="knowledge-back focus-ring"
                    onClick={() => {
                      setCurrentId(null);
                      setPageTitle(null);
                    }}
                  >
                    <Icon name="arrow-left" />
                    {t("knowledge.back")}
                  </button>
                )}
                <h2
                  aria-label={
                    current
                      ? `${t("knowledge.title")}——${current.name}`
                      : t(`knowledge.${category}`)
                  }
                >
                  {current
                    ? `${t("knowledge.title")}——${current.name}`
                    : t(`knowledge.${category}`)}
                  {current && (
                    <span
                      className="knowledge-state"
                      data-ready={current.pages.length > 0}
                    >
                      <i />
                      {t(
                        current.files.some((file) => file.status === "pending")
                          ? "knowledge.pending"
                          : current.pages.length
                            ? "knowledge.ready"
                            : "knowledge.empty_status",
                      )}
                    </span>
                  )}
                </h2>
                {current && (
                  <>
                    <span className="knowledge-reader-owner">
                      {t("knowledge.author")} · {current.owner}
                    </span>
                    <p>{current.description}</p>
                  </>
                )}
              </div>
              <div className="knowledge-actions">
                {current && (
                  <>
                    <button
                      type="button"
                      className="knowledge-secondary"
                      disabled={!onUseSpace || current.chatEnabled === false}
                      onClick={() => onUseSpace?.(current)}
                    >
                      <Icon name="messages" />
                      {t("knowledge.add_to_chat")}
                    </button>
                    {!current.shared && (
                      <>
                        {current.files.some(
                          (file) =>
                            file.status === "pending" ||
                            file.status === "deleted",
                        ) && (
                          <button
                            type="button"
                            className="knowledge-secondary"
                            disabled={
                              !preview ||
                              !current.files.some(
                                (file) =>
                                  file.status === "pending" ||
                                  file.status === "deleted",
                              )
                            }
                            onClick={() => {
                              setOrganizeOnly(true);
                              setMaterialsOpen(true);
                            }}
                          >
                            {t("knowledge.start_organizing")}
                          </button>
                        )}
                        <button
                          type="button"
                          className="knowledge-primary"
                          disabled={!preview}
                          onClick={() => {
                            setOrganizeOnly(false);
                            setMaterialsOpen(true);
                          }}
                        >
                          <Icon name="plus" />
                          {t("knowledge.add_materials")}
                        </button>
                        <Menu.Root>
                          <Menu.Trigger
                            className="knowledge-secondary"
                            aria-label={t("knowledge.more_actions")}
                            disabled={!preview}
                          >
                            <Icon name="more" />
                          </Menu.Trigger>
                          <Menu.Portal>
                            <Menu.Positioner sideOffset={6}>
                              <Menu.Popup>
                                <Menu.Item
                                  onClick={() => {
                                    setEditing(true);
                                    setName(current.name);
                                    setDescription(current.description);
                                    setCreating(true);
                                  }}
                                >
                                  <Icon name="edit" />
                                  {t("knowledge.edit_space")}
                                </Menu.Item>
                                <Menu.Item
                                  variant="danger"
                                  onClick={() => setDeleting(true)}
                                >
                                  <Icon name="trash" />
                                  {t("knowledge.delete_space")}
                                </Menu.Item>
                              </Menu.Popup>
                            </Menu.Positioner>
                          </Menu.Portal>
                        </Menu.Root>
                      </>
                    )}
                    {current.shared && (
                      <button
                        className="knowledge-secondary"
                        disabled={!preview}
                        onClick={() => setDeleting(true)}
                      >
                        {t("knowledge.remove_shared")}
                      </button>
                    )}
                  </>
                )}
              </div>
            </header>
            {current ? (
              current.files.length === 0 && current.pages.length === 0 ? (
                <button
                  className="knowledge-empty-dropzone"
                  disabled={!preview || current.shared}
                  onClick={() => {
                    setOrganizeOnly(false);
                    setMaterialsOpen(true);
                  }}
                >
                  <Icon name="upload" />
                  <strong>{t("knowledge.drop_materials")}</strong>
                  <span>{t("knowledge.supported_materials")}</span>
                </button>
              ) : (
                <>
                  <div
                    className="knowledge-reader-tabs"
                    role="tablist"
                    aria-label={t("knowledge.contents")}
                    onKeyDown={(event) => {
                      if (
                        !["ArrowLeft", "ArrowRight", "Home", "End"].includes(
                          event.key,
                        )
                      )
                        return;
                      event.preventDefault();
                      const tabs = [
                        "files",
                        "wiki",
                        "graph",
                        "sharing",
                      ] as const;
                      const index =
                        event.key === "Home"
                          ? 0
                          : event.key === "End"
                            ? 3
                            : (tabs.indexOf(tab) +
                                (event.key === "ArrowRight" ? 1 : 3)) %
                              4;
                      setTab(tabs[index]);
                      setPageTitle(null);
                      setFileJump(null);
                      document
                        .getElementById(`knowledge-tab-${tabs[index]}`)
                        ?.focus();
                    }}
                  >
                    {(["files", "wiki", "graph", "sharing"] as const).map(
                      (id) => (
                        <button
                          type="button"
                          key={id}
                          role="tab"
                          aria-selected={tab === id}
                          tabIndex={tab === id ? 0 : -1}
                          aria-controls="knowledge-reader-content"
                          id={`knowledge-tab-${id}`}
                          className="focus-ring"
                          onClick={() => {
                            setTab(id);
                            setPageTitle(null);
                            setFileJump(null);
                          }}
                        >
                          <Icon
                            name={
                              id === "files"
                                ? "skill-file"
                                : id === "wiki"
                                  ? "book"
                                  : id === "graph"
                                    ? "radar"
                                    : "external-link"
                            }
                          />
                          {t(`knowledge.${id}`)}
                        </button>
                      ),
                    )}
                  </div>
                  <div
                    role="tabpanel"
                    id="knowledge-reader-content"
                    aria-labelledby={`knowledge-tab-${tab}`}
                  >
                    {tab === "graph" ? (
                      <KnowledgeGraphPanel key={current.id} space={current} />
                    ) : tab === "sharing" ? (
                      <KnowledgeSharingPanel
                        key={current.id}
                        space={current}
                        preview={preview}
                        onUpdate={updateSpace}
                        onRemove={() => setDeleting(true)}
                      />
                    ) : tab === "files" ? (
                      <KnowledgeFilesPanel
                        key={`${current.id}-${jumpRevision}`}
                        space={current}
                        editable={preview && !current.shared}
                        onUpdate={updateSpace}
                        jump={fileJump}
                        onReadWiki={readWiki}
                      />
                    ) : (
                      <KnowledgeWikiPanel
                        key={`${current.id}-${jumpRevision}`}
                        space={current}
                        jump={pageTitle}
                        onReadFile={readFile}
                      />
                    )}
                  </div>
                </>
              )
            ) : (
              <>
                <dl className="knowledge-overview">
                  <div>
                    <dt>
                      <Icon name="model" />
                      {t("knowledge.capacity")}
                    </dt>
                    <dd>
                      {preview ? `${(contentBytes / 1024).toFixed(1)} KB` : "—"}
                    </dd>
                    <p>{t("knowledge.capacity_hint")}</p>
                  </div>
                  <div>
                    <dt>
                      <Icon name="copy" />
                      {t("knowledge.material_count")}
                    </dt>
                    <dd>
                      {preview ? fileCount : "—"}
                      <span>{t("knowledge.material_unit")}</span>
                    </dd>
                    <p>
                      {t("knowledge.space_number", {
                        count: String(filtered.length),
                      })}
                    </p>
                  </div>
                  <div>
                    <dt>
                      <Icon name="book" />
                      {t("knowledge.organized")}
                    </dt>
                    <dd>
                      {preview ? pageCount : "—"}
                      <span>{t("knowledge.page_unit")}</span>
                    </dd>
                    <p>{t("knowledge.wiki_pages")}</p>
                  </div>
                </dl>
                <div className="knowledge-toolbar">
                  {category === "shared" && (
                    <button
                      className="knowledge-secondary"
                      disabled={!preview}
                      onClick={() =>
                        setSpaces((all) =>
                          all.map((space) =>
                            space.shared ? { ...space } : space,
                          ),
                        )
                      }
                    >
                      {t("knowledge.refresh_shared")}
                    </button>
                  )}
                  <button
                    type="button"
                    className="knowledge-primary focus-ring"
                    disabled={!preview}
                    onClick={category === "shared" ? addShared : openCreate}
                  >
                    <Icon name="plus" />
                    {t(
                      category === "shared"
                        ? "knowledge.add_shared"
                        : "knowledge.create",
                    )}
                  </button>
                </div>
                <div className="knowledge-grid">
                  <button
                    type="button"
                    className="knowledge-card knowledge-create-card focus-ring"
                    disabled={!preview}
                    onClick={category === "shared" ? addShared : openCreate}
                  >
                    <span>
                      <Icon name="plus" />
                    </span>
                    {t(
                      category === "shared"
                        ? "knowledge.add_shared"
                        : "knowledge.create",
                    )}
                  </button>
                  {filtered.map((space) => (
                    <article
                      className="knowledge-card"
                      key={space.id}
                      aria-label={space.name}
                    >
                      <button
                        className="knowledge-card-open focus-ring"
                        aria-label={t("knowledge.open", { name: space.name })}
                        onClick={() => {
                          setCurrentId(space.id);
                          setTab("files");
                        }}
                      />
                      <div className="knowledge-card-top">
                        <span className="knowledge-card-icon">
                          <Icon name="book" />
                        </span>
                        <h3>{space.name}</h3>
                        <span
                          className="knowledge-state"
                          data-ready={space.pages.length > 0}
                        >
                          <i />
                          {t(
                            space.pages.length
                              ? "knowledge.ready"
                              : space.files.length
                                ? "knowledge.pending"
                                : "knowledge.empty_status",
                          )}
                        </span>
                      </div>
                      <p>{space.description || t("knowledge.add_hint")}</p>
                      {space.shared && (
                        <span className="knowledge-shared-label">
                          {t("knowledge.shared_space")}
                        </span>
                      )}
                      <div className="knowledge-card-footer">
                        <span>
                          {t("knowledge.file_number", {
                            count: String(space.files.length),
                          })}
                        </span>
                        <span>
                          <Icon name="account" />
                          {space.owner}
                        </span>
                      </div>
                      <button type="button" className="knowledge-chat" disabled>
                        <Icon name="messages" />
                        {t("knowledge.use_chat")}
                      </button>
                    </article>
                  ))}
                  {category !== "shared" && (
                    <button
                      type="button"
                      className="knowledge-card knowledge-guide-card focus-ring"
                      onClick={() => setGuideOpen(true)}
                    >
                      <span className="knowledge-card-top">
                        <span className="knowledge-card-icon">
                          <Icon name="book" />
                        </span>
                        <Icon name="external-link" />
                      </span>
                      <strong>{t("knowledge.guide")}</strong>
                      <span>{t("knowledge.guide_hint")}</span>
                    </button>
                  )}
                  {!filtered.length && !preview && (
                    <div className="knowledge-empty">
                      <Icon name="book" />
                      <h3>{t("knowledge.no_spaces")}</h3>
                      <p>{t("knowledge.create_hint")}</p>
                    </div>
                  )}
                </div>
              </>
            )}
          </>
        )}
      </div>
      <Dialog.Root open={creating} onOpenChange={setCreating}>
        <Dialog.Portal>
          <Dialog.Backdrop />
          <Dialog.Popup
            className="knowledge-create-dialog"
            aria-describedby={undefined}
          >
            <div className="knowledge-dialog-title">
              <Dialog.Title>
                {t(editing ? "knowledge.edit_space" : "knowledge.create")}
              </Dialog.Title>
              <Dialog.Close aria-label={t("common.close")}>
                <Icon name="close" />
              </Dialog.Close>
            </div>
            <form
              onSubmit={(e) => {
                e.preventDefault();
                if (!name.trim()) return;
                if (editing && current) {
                  updateSpace({
                    ...current,
                    name: name.trim(),
                    description: description.trim(),
                  });
                  setCreating(false);
                  return;
                }
                const id = `preview-${Date.now()}`;
                setSpaces((all) => [
                  ...all,
                  {
                    id,
                    name: name.trim(),
                    description: description.trim(),
                    shared: false,
                    owner: t("knowledge.me"),
                    files: [],
                    pages: [],
                  },
                ]);
                setCreating(false);
                setCategory("mine");
                setCurrentId(id);
                setTab("files");
              }}
            >
              <label>
                {t("knowledge.name")}
                <small>{t("knowledge.required")}</small>
                <input
                  autoFocus
                  required
                  maxLength={60}
                  value={name}
                  onChange={(e) => setName(e.target.value)}
                  placeholder={t("knowledge.name_hint")}
                />
              </label>
              <label>
                {t("knowledge.description")}
                <small>{t("knowledge.optional")}</small>
                <input
                  maxLength={300}
                  value={description}
                  onChange={(e) => setDescription(e.target.value)}
                  placeholder={t("knowledge.description_hint")}
                />
              </label>
              <footer>
                <Dialog.Close type="button">{t("common.cancel")}</Dialog.Close>
                <button
                  className="knowledge-primary focus-ring"
                  type="submit"
                  disabled={!name.trim()}
                >
                  {t(editing ? "knowledge.save" : "knowledge.create")}
                </button>
              </footer>
            </form>
          </Dialog.Popup>
        </Dialog.Portal>
      </Dialog.Root>

      {current && materialsOpen && (
        <KnowledgeMaterialsDialog
          space={current}
          onUpdate={updateSpace}
          organizeOnly={organizeOnly}
          onClose={() => setMaterialsOpen(false)}
        />
      )}
      <Dialog.Root open={deleting} onOpenChange={setDeleting}>
        <Dialog.Portal>
          <Dialog.Backdrop />
          <Dialog.Popup className="knowledge-create-dialog">
            <Dialog.Title>
              {t(
                current?.shared
                  ? "knowledge.remove_shared"
                  : "knowledge.delete_space",
              )}
            </Dialog.Title>
            <Dialog.Description>
              {t("knowledge.delete_space_confirm", {
                name: current?.name ?? "",
              })}
            </Dialog.Description>
            <footer>
              <Dialog.Close>{t("common.cancel")}</Dialog.Close>
              <button
                className="knowledge-primary"
                onClick={() => {
                  setSpaces((all) =>
                    all.filter((space) => space.id !== currentId),
                  );
                  setCurrentId(null);
                  setDeleting(false);
                }}
              >
                {t("knowledge.confirm_delete")}
              </button>
            </footer>
          </Dialog.Popup>
        </Dialog.Portal>
      </Dialog.Root>
      <Dialog.Root open={receiving} onOpenChange={setReceiving}>
        <Dialog.Portal>
          <Dialog.Backdrop />
          <Dialog.Popup className="knowledge-create-dialog">
            <Dialog.Title>{t("knowledge.add_shared")}</Dialog.Title>
            <Dialog.Description>
              {t("knowledge.receive_description")}
            </Dialog.Description>
            <form
              onSubmit={(event) => {
                event.preventDefault();
                const match = /(?:knowledge\/|DEMO-)([a-z0-9_-]+)/i.exec(
                  shareInput,
                );
                const source =
                  match &&
                  initialSpaces.find(
                    (space) =>
                      space.id.toLowerCase() ===
                      match[1].toLowerCase().replace(/-\d+$/, ""),
                  );
                if (!source) {
                  setShareError(t("knowledge.share_invalid"));
                  return;
                }
                if (
                  spaces.some(
                    (space) => space.shared && space.name === source.name,
                  )
                ) {
                  setShareError(t("knowledge.share_exists"));
                  return;
                }
                setSpaces((all) => [
                  ...all,
                  {
                    ...structuredClone(source),
                    id: `received-${Date.now()}`,
                    shared: true,
                  },
                ]);
                setReceiving(false);
              }}
            >
              <textarea
                value={shareInput}
                rows={3}
                aria-label={t("knowledge.share_content")}
                placeholder={t("knowledge.share_content")}
                onChange={(e) => setShareInput(e.target.value)}
              />
              {shareError && <p role="alert">{shareError}</p>}
              <footer>
                <Dialog.Close type="button">{t("common.cancel")}</Dialog.Close>
                <button
                  className="knowledge-primary"
                  disabled={!shareInput.trim()}
                >
                  {t("knowledge.add")}
                </button>
              </footer>
            </form>
          </Dialog.Popup>
        </Dialog.Portal>
      </Dialog.Root>
      {dragging && (
        <div className="knowledge-drop-overlay">
          <Icon name="upload" />
          <strong>
            {t("knowledge.add_destination", { name: current?.name ?? "" })}
          </strong>
        </div>
      )}
    </section>
  );
}
