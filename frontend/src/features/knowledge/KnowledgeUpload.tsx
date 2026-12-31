import { Icon } from "../../components/ui/Icon.tsx";
import type { SpaceUpload, UploadItem } from "../../contracts/knowledge.ts";
import { useI18n } from "../../i18n/context.ts";

const count = (upload: SpaceUpload, ...statuses: UploadItem["status"][]) =>
  upload.items.filter((item) => statuses.includes(item.status)).length;

/** The materials on their way into a space, and what came of each. */
export function KnowledgeUpload({
  upload,
  space,
  onStop,
  onClose,
}: {
  upload: SpaceUpload;
  space: string;
  onStop: () => void;
  onClose: () => void;
}) {
  const { t } = useI18n();
  const left = count(upload, "waiting", "sending");
  return (
    <section
      className="knowledge-upload"
      aria-label={t("knowledge.add_destination", { name: space })}
    >
      <div className="knowledge-notice" role="status">
        <p>
          {upload.running
            ? t("knowledge.uploading", {
                name: space,
                done: String(upload.items.length - left),
                total: String(upload.items.length),
              })
            : t("knowledge.uploaded", {
                name: space,
                added: String(count(upload, "added")),
                skipped: String(count(upload, "skipped")),
                rest: String(
                  upload.items.length - count(upload, "added", "skipped"),
                ),
              })}
        </p>
        <button
          type="button"
          className="knowledge-secondary"
          onClick={upload.running ? onStop : onClose}
        >
          {t(upload.running ? "knowledge.upload_stop" : "common.close")}
        </button>
      </div>
      <ul className="knowledge-upload-rows">
        {upload.items.map((item) => (
          <li key={item.name}>
            <Icon name="skill-file" />
            <span title={item.name}>{item.name}</span>
            <small>
              {item.message ??
                t(`knowledge.upload_${item.reason ?? item.status}`)}
            </small>
          </li>
        ))}
      </ul>
    </section>
  );
}
