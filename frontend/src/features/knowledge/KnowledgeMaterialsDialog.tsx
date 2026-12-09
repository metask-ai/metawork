import { useRef, useState } from "react";
import { Dialog } from "../../components/ui/dialog.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n } from "../../i18n/context.ts";
import {
  knowledgeDroppedFiles,
  type KnowledgeFile,
  type KnowledgeSpace,
} from "./knowledge-types.ts";

export function KnowledgeMaterialsDialog({
  space,
  onUpdate,
  onClose,
  organizeOnly = false,
}: {
  space: KnowledgeSpace;
  onUpdate: (space: KnowledgeSpace) => void;
  onClose: () => void;
  organizeOnly?: boolean;
}) {
  const { t } = useI18n();
  const [kind, setKind] = useState<"file" | "web">("file");
  const [web, setWeb] = useState("");
  const [agent, setAgent] = useState(space.agent ?? "general");
  const [custom, setCustom] = useState("");
  const [rows, setRows] = useState<KnowledgeFile[]>([]);
  const [error, setError] = useState("");
  const [dragging, setDragging] = useState(false);
  const fileTab = useRef<HTMLButtonElement>(null);
  const fileInput = useRef<HTMLInputElement>(null);
  const folderInput = useRef<HTMLInputElement>(null);
  function addFiles(files: File[]) {
    const next = files.map((file) => ({
      name: file.webkitRelativePath || file.name,
      size:
        file.size < 1024
          ? `${file.size} B`
          : `${Math.ceil(file.size / 1024)} KB`,
      status: "pending" as const,
    }));
    setRows((old) => [
      ...old,
      ...next.filter(
        (file) => !old.some((existing) => existing.name === file.name),
      ),
    ]);
    setError("");
  }
  function addWeb() {
    const urls = web.trim().split(/\s+/).filter(Boolean);
    if (!urls.length) return;
    if (
      urls.length > 10 ||
      urls.some((url) => {
        try {
          return !["http:", "https:"].includes(new URL(url).protocol);
        } catch {
          return true;
        }
      })
    ) {
      setError(t("knowledge.invalid_urls"));
      return;
    }
    setRows((old) => [
      ...old,
      ...urls
        .filter((url) => !old.some((file) => file.name === url))
        .map((url) => ({
          name: url,
          size: "—",
          kind: "web" as const,
          status: "pending" as const,
        })),
    ]);
    setWeb("");
    setError("");
  }
  function commit(organize: boolean) {
    const files = [
      ...space.files,
      ...rows.filter(
        (file) => !space.files.some((existing) => existing.name === file.name),
      ),
    ];
    onUpdate({
      ...space,
      agent: agent === "custom" ? custom.trim() : agent,
      files: organize
        ? files
            .filter((file) => file.status !== "deleted")
            .map((file) => ({ ...file, status: "ready" }))
        : files,
    });
    onClose();
  }
  return (
    <Dialog.Root
      open
      onOpenChange={(open) => {
        if (!open) {
          if (rows.length) commit(false);
          else onClose();
        }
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
                onClick={() => (rows.length ? commit(false) : onClose())}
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
                      onClick={() => setKind(value)}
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
                    const rows = await knowledgeDroppedFiles(e.dataTransfer);
                    setRows((old) => [
                      ...old,
                      ...rows.filter(
                        (file) =>
                          !old.some((existing) => existing.name === file.name),
                      ),
                    ]);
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
                    <small>{t("knowledge.status_pending")}</small>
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
                  onClick={() => (rows.length ? commit(false) : onClose())}
                >
                  {t(rows.length ? "knowledge.done" : "common.cancel")}
                </button>
                <button
                  type="submit"
                  className="knowledge-primary"
                  disabled={
                    (agent === "custom" && !custom.trim()) ||
                    ![...space.files, ...rows].some(
                      (file) =>
                        file.status === "pending" || file.status === "deleted",
                    )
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
