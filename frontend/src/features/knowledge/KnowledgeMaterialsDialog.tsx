import { useRef, useState } from "react";
import { Dialog } from "../../components/ui/dialog.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n } from "../../i18n/context.ts";
import {
  knowledgeDroppedFiles,
  type KnowledgeMaterial,
  type MaterialSelection,
  type KnowledgeSpace,
} from "./knowledge-types.ts";

export function KnowledgeMaterialsDialog({
  space,
  onSubmit,
  initialItems,
  onClose,
  organizeOnly = false,
}: {
  space: KnowledgeSpace;
  onSubmit: (id: string, selection: MaterialSelection) => void;
  initialItems: KnowledgeMaterial[];
  onClose: () => void;
  organizeOnly?: boolean;
}) {
  const { t } = useI18n();
  const [kind, setKind] = useState<"file" | "web">("file");
  const [web, setWeb] = useState("");
  const [agent, setAgent] = useState(
    space.agent === "research" ? "research" : "general",
  );
  const [custom, setCustom] = useState("");
  const [rows, setRows] = useState<KnowledgeMaterial[]>(initialItems);
  const [error, setError] = useState("");
  const [dragging, setDragging] = useState(false);
  const fileTab = useRef<HTMLButtonElement>(null);
  const fileInput = useRef<HTMLInputElement>(null);
  const folderInput = useRef<HTMLInputElement>(null);
  function addItems(items: KnowledgeMaterial[]) {
    setRows((old) => {
      const byName = new Map(old.map((row) => [row.name, row]));
      for (const item of items) byName.set(item.name, item);
      return [...byName.values()];
    });
    setError("");
  }
  function addFiles(files: File[]) {
    addItems(
      files.map((file) => ({
        name: file.webkitRelativePath || file.name,
        file,
      })),
    );
  }
  function addWeb() {
    const urls = web.trim().split(/\s+/).filter(Boolean);
    if (!urls.length) return;
    if (
      urls.length > 10 ||
      urls.some((url) => {
        try {
          const parsed = new URL(url);
          return (
            !["http:", "https:"].includes(parsed.protocol) ||
            !!parsed.username ||
            !!parsed.password
          );
        } catch {
          return true;
        }
      })
    ) {
      setError(t("knowledge.invalid_urls"));
      return;
    }
    addItems(urls.map((url) => ({ name: url, url })));
    setWeb("");
  }
  function commit(organize: boolean) {
    if (space.shared || web.trim() || (agent === "custom" && !custom.trim()))
      return;
    if (
      !rows.length &&
      (!organize ||
        !space.files.some(
          (file) => file.status === "pending" || file.status === "deleted",
        ))
    )
      return;
    onSubmit(space.id, {
      items: rows,
      organizer: agent === "custom" ? custom.trim() : agent,
      organize,
    });
    onClose();
  }
  return (
    <Dialog.Root
      open
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
    >
      <Dialog.Portal>
        <Dialog.Backdrop />
        <Dialog.Popup
          className="knowledge-material-dialog"
          initialFocus={organizeOnly ? undefined : fileTab}
        >
          <form
            onSubmit={(e) => {
              e.preventDefault();
              commit(true);
            }}
          >
            <header className="knowledge-dialog-title">
              <Dialog.Title>
                {t(
                  organizeOnly
                    ? "knowledge.organize_materials"
                    : "knowledge.add_materials",
                )}
              </Dialog.Title>
              <button
                type="button"
                aria-label={t("common.close")}
                onClick={onClose}
              >
                <Icon name="close" />
              </button>
            </header>
            <Dialog.Description>
              {t("knowledge.add_destination", { name: space.name })}
            </Dialog.Description>
            <label className="knowledge-form-label">
              {t("knowledge.organizer")}
              <select value={agent} onChange={(e) => setAgent(e.target.value)}>
                <option value="general">
                  {t("knowledge.general_organizer")}
                </option>
                <option value="research">
                  {t("knowledge.research_organizer")}
                </option>
                <option value="custom">
                  {t("knowledge.custom_organizer")}
                </option>
              </select>
            </label>
            {agent === "custom" ? (
              <label className="knowledge-form-label">
                {t("knowledge.custom_requirements")}
                <textarea
                  required
                  value={custom}
                  rows={3}
                  maxLength={2000}
                  onChange={(e) => setCustom(e.target.value)}
                />
              </label>
            ) : (
              <p className="knowledge-organizer-description">
                {t(
                  agent === "research"
                    ? "knowledge.research_description"
                    : "knowledge.general_description",
                )}
              </p>
            )}
            {!organizeOnly && (
              <>
                <div
                  className="knowledge-import-tabs"
                  role="tablist"
                  aria-label={t("knowledge.material_method")}
                >
                  {(["file", "web"] as const).map((value) => (
                    <button
                      type="button"
                      key={value}
                      role="tab"
                      ref={value === "file" ? fileTab : undefined}
                      aria-selected={kind === value}
                      onClick={() => {
                        setKind(value);
                        setError("");
                      }}
                    >
                      {t(
                        value === "file"
                          ? "knowledge.files_folders"
                          : "knowledge.web_links",
                      )}
                    </button>
                  ))}
                </div>
                <div
                  className="knowledge-import-area"
                  data-dragging={dragging}
                  onDragOver={(e) => {
                    e.preventDefault();
                    e.stopPropagation();
                    setDragging(true);
                  }}
                  onDragLeave={() => setDragging(false)}
                  onDrop={async (e) => {
                    e.preventDefault();
                    e.stopPropagation();
                    setDragging(false);
                    try {
                      addItems(await knowledgeDroppedFiles(e.dataTransfer));
                    } catch {
                      setError(t("knowledge.drop_error"));
                    }
                  }}
                >
                  {kind === "file" ? (
                    <>
                      <Icon name="upload" />
                      <h3>{t("knowledge.drop_materials")}</h3>
                      <p>{t("knowledge.supported_materials")}</p>
                      <div>
                        <button
                          type="button"
                          className="knowledge-secondary"
                          onClick={() => fileInput.current?.click()}
                        >
                          {t("knowledge.select_files")}
                        </button>
                        <button
                          type="button"
                          className="knowledge-secondary"
                          onClick={() => folderInput.current?.click()}
                        >
                          {t("knowledge.select_folder")}
                        </button>
                      </div>
                    </>
                  ) : (
                    <>
                      <textarea
                        rows={4}
                        value={web}
                        onChange={(e) => setWeb(e.target.value)}
                        aria-label={t("knowledge.web_links")}
                        placeholder={t("knowledge.web_placeholder")}
                      />
                      <button
                        type="button"
                        className="knowledge-secondary"
                        disabled={!web.trim()}
                        onClick={addWeb}
                      >
                        {t("knowledge.extract_web")}
                      </button>
                    </>
                  )}
                </div>
                <input
                  hidden
                  type="file"
                  multiple
                  ref={fileInput}
                  aria-label={t("knowledge.select_files")}
                  onChange={(e) => {
                    addFiles(Array.from(e.target.files ?? []));
                    e.target.value = "";
                  }}
                />
                <input
                  hidden
                  type="file"
                  multiple
                  ref={folderInput}
                  aria-label={t("knowledge.select_folder")}
                  {...{ webkitdirectory: "" }}
                  onChange={(e) => {
                    addFiles(Array.from(e.target.files ?? []));
                    e.target.value = "";
                  }}
                />
              </>
            )}
            {rows.length > 0 && (
              <ul className="knowledge-upload-rows">
                {rows.map((file) => (
                  <li key={file.name}>
                    <Icon name="skill-file" />
                    <span>{file.name}</span>
                    <button
                      aria-label={t("knowledge.remove_item", {
                        name: file.name,
                      })}
                      type="button"
                      onClick={() =>
                        setRows((old) => old.filter((item) => item !== file))
                      }
                    >
                      <Icon name="close" />
                    </button>
                  </li>
                ))}
              </ul>
            )}
            {error && <p role="alert">{error}</p>}
            <footer>
              <span>{t("knowledge.organize_hint")}</span>
              <div>
                <button
                  type="button"
                  className="knowledge-secondary"
                  disabled={
                    rows.length > 0 &&
                    (!!web.trim() || (agent === "custom" && !custom.trim()))
                  }
                  onClick={() => (rows.length ? commit(false) : onClose())}
                >
                  {t(rows.length ? "knowledge.done" : "common.cancel")}
                </button>
                <button
                  type="submit"
                  className="knowledge-primary"
                  disabled={
                    (agent === "custom" && !custom.trim()) ||
                    !!web.trim() ||
                    (!rows.length &&
                      !space.files.some(
                        (file) =>
                          file.status === "pending" ||
                          file.status === "deleted",
                      ))
                  }
                >
                  {t("knowledge.organize_materials")}
                </button>
              </div>
            </footer>
          </form>
        </Dialog.Popup>
      </Dialog.Portal>
    </Dialog.Root>
  );
}
