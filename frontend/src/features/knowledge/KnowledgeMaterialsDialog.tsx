import { useEffect, useRef, useState } from "react";
import { Dialog } from "../../components/ui/dialog.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n } from "../../i18n/context.ts";
import {
  type KnowledgeActions,
  type KnowledgeMaterial,
  type KnowledgeSpace,
} from "./knowledge-types.ts";

export function KnowledgeMaterialsDialog({
  space,
  actions,
  dropped,
  onClose,
  organizeOnly = false,
}: {
  space: KnowledgeSpace;
  actions: KnowledgeActions;
  /** Paths dropped just now; undefined where a drop cannot be taken. */
  dropped?: string[];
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
  const [rows, setRows] = useState<KnowledgeMaterial[]>([]);
  const [error, setError] = useState("");
  const [picking, setPicking] = useState(false);
  const fileTab = useRef<HTMLButtonElement>(null);
  function addItems(items: KnowledgeMaterial[]) {
    setRows((old) => {
      const byName = new Map(old.map((row) => [row.name, row]));
      for (const item of items) byName.set(item.name, item);
      return [...byName.values()];
    });
    setError("");
  }
  async function pick(folder: boolean, paths: string[] = []) {
    const more = rows.some((row) => "pick" in row);
    setPicking(true);
    const picked = await actions.pickMaterials?.(folder, paths, more);
    setPicking(false);
    if (!picked) return;
    if ("error" in picked) setError(picked.error);
    else if (picked.items.length) addItems(picked.items);
  }
  const taken = useRef<string[] | undefined>(undefined);
  useEffect(() => {
    if (!dropped?.length || taken.current === dropped) return;
    taken.current = dropped;
    void pick(false, dropped);
  }, [dropped]);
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
    actions.addMaterials?.(space.id, {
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
              <select
                value={agent}
                disabled={!actions.organize}
                onChange={(e) => setAgent(e.target.value)}
              >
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
                  onDragOver={(e) => e.preventDefault()}
                  onDrop={(e) => {
                    e.preventDefault();
                    e.stopPropagation();
                    setError(t("knowledge.drop_unsupported"));
                  }}
                >
                  {kind === "file" ? (
                    <>
                      <Icon name="upload" />
                      <h3>
                        {t(
                          dropped
                            ? "knowledge.drop_materials"
                            : "knowledge.add_materials",
                        )}
                      </h3>
                      <p>{t("knowledge.supported_materials")}</p>
                      <div>
                        <button
                          type="button"
                          className="knowledge-secondary"
                          onClick={() => void pick(false)}
                        >
                          {t("knowledge.select_files")}
                        </button>
                        <button
                          type="button"
                          className="knowledge-secondary"
                          onClick={() => void pick(true)}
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
              <span>{actions.organize && t("knowledge.organize_hint")}</span>
              <div>
                <button
                  type="button"
                  className="knowledge-secondary"
                  disabled={
                    rows.length > 0 &&
                    (picking ||
                      !!web.trim() ||
                      (agent === "custom" && !custom.trim()))
                  }
                  onClick={() => (rows.length ? commit(false) : onClose())}
                >
                  {t(rows.length ? "knowledge.done" : "common.cancel")}
                </button>
                <button
                  type="submit"
                  className="knowledge-primary"
                  disabled={
                    !actions.organize ||
                    picking ||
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
