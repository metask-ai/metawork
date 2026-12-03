import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n } from "../../i18n/context.ts";

export function SkillOptionContent({
  displayName,
  invocationName,
  description,
}: {
  displayName: string;
  invocationName: string;
  description: string;
}) {
  const { t } = useI18n();
  return (
    <span className="skill-option-content">
      <Icon name="skills" />
      <span className="skill-option-copy">
        <span className="skill-option-heading">
          <span className="skill-option-name">
            {displayName || invocationName}
          </span>
          <span className="skill-option-command">/{invocationName}</span>
        </span>
        <span
          className="skill-option-description"
          title={description || undefined}
        >
          {description || t("slash.no_description")}
        </span>
      </span>
    </span>
  );
}
