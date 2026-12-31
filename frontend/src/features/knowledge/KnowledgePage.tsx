import {
  KnowledgeGraphPanel,
  KnowledgeSharingPanel,
} from "./KnowledgeDetailPanels.tsx";
import { useEffect, useState, type ReactNode } from "react";
import { Icon } from "../../components/ui/Icon.tsx";
import { Dialog } from "../../components/ui/dialog.tsx";
import { useI18n } from "../../i18n/context.ts";

import "./knowledge.css";
import {
  knowledgeCounts,
  knowledgeState,
  knowledgeStateLabel,
  knowledgeTotal,
  type KnowledgeActions,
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
const tabs = ["files", "wiki", "graph", "sharing"] as const;

export function KnowledgePage({
  spaces,
  actions = {},
  notice,
  contents,
  onOpen,
  reading,
  onInspect,
  removal,
  onRemoving,
  status,
  dropped,
}: {
  spaces?: readonly KnowledgeSpace[];
  actions?: KnowledgeActions;
  /** Why there are no `spaces`, and what to do about it. */
  notice?: ReactNode;
  /** Stands in for the opened space's contents while they are not here. */
  contents?: ReactNode;
  /** The user opened a space, or left it. */
  onOpen?: (id: string | null) => void;
  /** Stands in for the contents of the file looked at. */
  reading?: ReactNode;
  /** The user looks at a file, or no longer does; a stable function. */
  onInspect?: (name: string | null) => void;
  /** What deleting the opened space takes; only a `ready` one is confirmed. */
  removal?: { text: string; ready: boolean };
  /** The user is asked whether to delete a space, or no longer is. */
  onRemoving?: (id: string | null) => void;
  /** What came of the last changes, above the page's own contents. */
  status?: ReactNode;
  /** The paths dropped last; undefined where a drop cannot be taken. */
  dropped?: string[];
}) {
  const { t } = useI18n();
  const available = spaces !== undefined;
  const canCreate = available && !!actions.create;
  const canReceive = available && !!actions.receive;
  const [category, setCategory] = useState<Category>("mine");
  const [currentId, setCurrentId] = useState<string | null>(null);
  const [tab, setTab] = useState<(typeof tabs)[number]>("files");
  const [pageTitle, setPageTitle] = useState<string | null>(null);
  const [creating, setCreating] = useState(false);
  const [name, setName] = useState("");
  const [description, setDescription] = useState("");
  const [sidebarOpen, setSidebarOpen] = useState(true);
  const [editing, setEditing] = useState(false);
  const [materialsSpaceId, setMaterialsSpaceId] = useState<string | null>(null);
  const [organizeOnly, setOrganizeOnly] = useState(false);
  const [deleting, setDeleting] = useState(false);
  const [saving, setSaving] = useState(false);
  const [formError, setFormError] = useState<string | null>(null);
  const [receiving, setReceiving] = useState(false);
  const [shareInput, setShareInput] = useState("");
  const [drop, setDrop] = useState<string[]>([]);
  const [dropRefused, setDropRefused] = useState(false);
  const [fileJump, setFileJump] = useState<string | null>(null);
  const [jumpRevision, setJumpRevision] = useState(0);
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
    setReceiving(true);
  }

  const current = spaces?.find((space) => space.id === currentId);
  const canAdd = !!current && !current.shared && !!actions.addMaterials;
  useEffect(() => {
    if (!dropped?.length || !canAdd || creating || deleting) return;
    setDrop(dropped);
    setOrganizeOnly(false);
    setMaterialsSpaceId(current.id);
  }, [dropped]);
  const openTabs = tabs.filter(
    (id) => !current?.unsupplied?.some((closed) => closed === id),
  );
  const filtered = (spaces ?? []).filter(
    (space) =>
      (category !== "mine" || !space.shared) &&
      (category !== "shared" || space.shared),
  );
  const contentBytes = knowledgeTotal(filtered, "bytes");
  const [guideOpen, setGuideOpen] = useState(false);
  function openCreate() {
    setGuideOpen(false);
    setEditing(false);
    setFormError(null);
    setName("");
    setDescription("");
    setCreating(true);
  }
  const fileCount = knowledgeTotal(filtered, "files");
  const pageCount = knowledgeTotal(filtered, "pages");
  function open(id: string | null) {
    setCurrentId(id);
    onOpen?.(id);
  }
  function askRemoval(asked: boolean) {
    setDeleting(asked);
    onRemoving?.(asked && current && !current.shared ? current.id : null);
  }
  async function save() {
    setSaving(true);
    setFormError(null);
    const refused =
      editing && current
        ? await actions.edit?.(current.id, name.trim(), description.trim())
        : await actions.create?.(name.trim(), description.trim());
    setSaving(false);
    if (refused) setFormError(refused);
    else setCreating(false);
  }
  function selectCategory(next: Category) {
    setCategory(next);
    open(null);
    setDropRefused(false);
    setPageTitle(null);
  }
  return (
    <section
      data-reader={Boolean(current)}
      data-sidebar-collapsed={!sidebarOpen}
      data-guide={guideOpen}
      onDragOver={(event) => {
        if (canAdd) event.preventDefault();
      }}
      onDrop={(event) => {
        // Where a drop can be taken, it does not come as an event.
        if (!canAdd) return;
        event.preventDefault();
        setDropRefused(true);
      }}
      className="knowledge-page"
      aria-label={t("knowledge.title")}
    >
      {!current && !guideOpen && (
        <aside className="knowledge-sidebar" inert={!sidebarOpen}>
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
                {spaces && (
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
            available={available}
            onBack={() => setGuideOpen(false)}
            onCreate={canCreate ? openCreate : undefined}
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
                      setDropRefused(false);
                      open(null);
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
                      data-ready={knowledgeState(current) === "ready"}
                    >
                      <i />
                      {t(knowledgeStateLabel[knowledgeState(current)])}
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
                      disabled={
                        !actions.useInChat || current.chatEnabled !== true
                      }
                      onClick={() => actions.useInChat?.(current.id)}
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
                              !actions.addMaterials || !actions.organize
                            }
                            onClick={() => {
                              setOrganizeOnly(true);
                              setMaterialsSpaceId(current.id);
                            }}
                          >
                            {t("knowledge.start_organizing")}
                          </button>
                        )}
                        <button
                          type="button"
                          className="knowledge-primary"
                          disabled={!actions.addMaterials}
                          onClick={() => {
                            setOrganizeOnly(false);
                            setMaterialsSpaceId(current.id);
                          }}
                        >
                          <Icon name="plus" />
                          {t("knowledge.add_materials")}
                        </button>
                        <Menu.Root>
                          <Menu.Trigger
                            className="knowledge-secondary"
                            aria-label={t("knowledge.more_actions")}
                            disabled={!actions.edit && !actions.remove}
                          >
                            <Icon name="more" />
                          </Menu.Trigger>
                          <Menu.Portal>
                            <Menu.Positioner sideOffset={6}>
                              <Menu.Popup>
                                <Menu.Item
                                  disabled={!actions.edit}
                                  onClick={() => {
                                    setEditing(true);
                                    setFormError(null);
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
                                  disabled={!actions.remove}
                                  onClick={() => askRemoval(true)}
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
                        disabled={!actions.remove}
                        onClick={() => askRemoval(true)}
                      >
                        {t("knowledge.remove_shared")}
                      </button>
                    )}
                  </>
                )}
              </div>
            </header>
            {status}
            {dropRefused && current && (
              <p role="alert">{t("knowledge.drop_unsupported")}</p>
            )}
            {current && contents ? (
              contents
            ) : current ? (
              current.files.length === 0 && current.pages.length === 0 ? (
                <button
                  className="knowledge-empty-dropzone"
                  disabled={!actions.addMaterials || current.shared}
                  onClick={() => {
                    setOrganizeOnly(false);
                    setMaterialsSpaceId(current.id);
                  }}
                >
                  <Icon name="upload" />
                  <strong>
                    {t(
                      dropped
                        ? "knowledge.drop_materials"
                        : "knowledge.add_materials",
                    )}
                  </strong>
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
                      const count = openTabs.length;
                      const index =
                        event.key === "Home"
                          ? 0
                          : event.key === "End"
                            ? count - 1
                            : (openTabs.indexOf(tab) +
                                (event.key === "ArrowRight" ? 1 : count - 1)) %
                              count;
                      setTab(openTabs[index]);
                      setPageTitle(null);
                      setFileJump(null);
                      document
                        .getElementById(`knowledge-tab-${openTabs[index]}`)
                        ?.focus();
                    }}
                  >
                    {tabs.map((id) => (
                      <button
                        type="button"
                        key={id}
                        role="tab"
                        aria-selected={tab === id}
                        disabled={!openTabs.includes(id)}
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
                    ))}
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
                        actions={actions}
                        onRemove={
                          actions.remove ? () => askRemoval(true) : undefined
                        }
                      />
                    ) : tab === "files" ? (
                      <KnowledgeFilesPanel
                        key={`${current.id}-${jumpRevision}`}
                        space={current}
                        onRemove={
                          current.shared ? undefined : actions.removeMaterials
                        }
                        jump={fileJump}
                        onReadWiki={readWiki}
                        reading={reading}
                        onInspect={onInspect}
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
                {!available &&
                  (notice ?? (
                    <p className="knowledge-unavailable">
                      {t("knowledge.unavailable")}
                    </p>
                  ))}
                <dl className="knowledge-overview">
                  <div>
                    <dt>
                      <Icon name="model" />
                      {t("knowledge.capacity")}
                    </dt>
                    <dd>
                      {available && contentBytes !== undefined
                        ? `${(contentBytes / 1024).toFixed(1)} KB`
                        : "—"}
                    </dd>
                    <p>{t("knowledge.capacity_hint")}</p>
                  </div>
                  <div>
                    <dt>
                      <Icon name="copy" />
                      {t("knowledge.material_count")}
                    </dt>
                    <dd>
                      {(available ? fileCount : undefined) ?? "—"}
                      {available && fileCount !== undefined && (
                        <span>{t("knowledge.material_unit")}</span>
                      )}
                    </dd>
                    <p>
                      {available &&
                        t("knowledge.space_number", {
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
                      {(available ? pageCount : undefined) ?? "—"}
                      {available && pageCount !== undefined && (
                        <span>{t("knowledge.page_unit")}</span>
                      )}
                    </dd>
                    <p>{t("knowledge.wiki_pages")}</p>
                  </div>
                </dl>
                <div className="knowledge-toolbar">
                  {category === "shared" && (
                    <button
                      className="knowledge-secondary"
                      disabled={!available || !actions.refreshShared}
                      onClick={actions.refreshShared}
                    >
                      {t("knowledge.refresh_shared")}
                    </button>
                  )}
                  <button
                    type="button"
                    className="knowledge-primary focus-ring"
                    disabled={category === "shared" ? !canReceive : !canCreate}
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
                    disabled={category === "shared" ? !canReceive : !canCreate}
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
                          open(space.id);
                          setPageTitle(null);
                          setFileJump(null);
                          setMaterialsSpaceId(null);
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
                          data-ready={knowledgeState(space) === "ready"}
                        >
                          <i />
                          {t(knowledgeStateLabel[knowledgeState(space)])}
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
                            count: String(knowledgeCounts(space).files ?? "—"),
                          })}
                        </span>
                        <span>
                          <Icon name="account" />
                          {space.owner}
                        </span>
                      </div>
                      <button
                        type="button"
                        className="knowledge-chat"
                        disabled={
                          !actions.useInChat || space.chatEnabled !== true
                        }
                        onClick={() => actions.useInChat?.(space.id)}
                      >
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
                  {!filtered.length && available && (
                    <div className="knowledge-empty">
                      <Icon name="book" />
                      <h3>{t("knowledge.no_spaces")}</h3>
                      {category === "mine" && canCreate && (
                        <p>{t("knowledge.create_hint")}</p>
                      )}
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
                if (!name.trim() || saving) return;
                if (editing) {
                  if (!current || current.shared || !actions.edit) return;
                } else if (!canCreate) return;
                void save();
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
              {formError && <p role="alert">{formError}</p>}
              <footer>
                <Dialog.Close type="button">{t("common.cancel")}</Dialog.Close>
                <button
                  className="knowledge-primary focus-ring"
                  type="submit"
                  disabled={!name.trim() || saving}
                >
                  {t(editing ? "knowledge.save" : "knowledge.create")}
                </button>
              </footer>
            </form>
          </Dialog.Popup>
        </Dialog.Portal>
      </Dialog.Root>

      {current &&
        !current.shared &&
        actions.addMaterials &&
        current.id === materialsSpaceId && (
          <KnowledgeMaterialsDialog
            key={current.id}
            space={current}
            actions={actions}
            dropped={dropped && drop}
            organizeOnly={organizeOnly}
            onClose={() => {
              setDrop([]);
              setMaterialsSpaceId(null);
            }}
          />
        )}
      <Dialog.Root open={deleting} onOpenChange={askRemoval}>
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
              {(!current?.shared && removal?.text) ||
                t("knowledge.delete_space_confirm", {
                  name: current?.name ?? "",
                })}
            </Dialog.Description>
            <footer>
              <Dialog.Close>{t("common.cancel")}</Dialog.Close>
              <button
                className="knowledge-primary"
                disabled={!current?.shared && removal?.ready === false}
                onClick={() => {
                  if (!current || !actions.remove) return;
                  actions.remove(current.id);
                  askRemoval(false);
                }}
              >
                {t("knowledge.confirm_delete")}
              </button>
            </footer>
          </Dialog.Popup>
        </Dialog.Portal>
      </Dialog.Root>
      <Dialog.Root
        open={receiving}
        onOpenChange={(open) => {
          setReceiving(open);
          if (!open) setShareInput("");
        }}
      >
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
                if (!canReceive || !shareInput.trim()) return;
                actions.receive?.(shareInput.trim());
                setShareInput("");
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
    </section>
  );
}
