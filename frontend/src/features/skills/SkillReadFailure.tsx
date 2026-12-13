import { Button } from "../../components/ui/button.tsx";
import { useI18n, type MessageId } from "../../i18n/context.ts";

/**
 * Why a Skill scope could not be read, with a retry: the composer's and the
 * Skills page's (useSkillScope).
 */
export function SkillReadFailure({
  scope,
}: {
  scope: { error: MessageId | null; retry: () => void };
}) {
  const { t } = useI18n();
  return (
    scope.error && (
      <div role="alert" className="projection-note">
        {t("skills.read_failed")} {t(scope.error)}{" "}
        <Button
          type="button"
          size="sm"
          variant="secondary"
          onClick={scope.retry}
        >
          {t("skills.retry")}
        </Button>
      </div>
    )
  );
}
