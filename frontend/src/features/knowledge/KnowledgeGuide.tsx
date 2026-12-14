import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n } from "../../i18n/context.ts";
export function KnowledgeGuide({
  available,
  onBack,
  onCreate,
}: {
  available: boolean;
  onBack: () => void;
  onCreate?: () => void;
}) {
  const { t } = useI18n();
  return (
    <div className="knowledge-guide-page">
      <button className="knowledge-back" onClick={onBack}>
        <Icon name="arrow-left" />
        {t("knowledge.back")}
      </button>
      <h2>{t("knowledge.guide")}</h2>
      {!available && <p>{t("knowledge.unavailable")}</p>}
      <article>
        {(
          ["start", "import", "ask", "generate", "share", "update"] as const
        ).map((id) => (
          <section key={id}>
            <h3>{t(`knowledge.guide_section_${id}`)}</h3>
            <p>{t(`knowledge.guide_body_${id}`)}</p>
            {id === "import" && onCreate && (
              <button className="knowledge-back" onClick={onCreate}>
                {t("knowledge.create")}
                <Icon name="arrow-right" />
              </button>
            )}
          </section>
        ))}
      </article>
    </div>
  );
}
