import { DiagnosticDisclosure } from "../../components/ui/DiagnosticDisclosure.tsx";
import { Switch } from "../../components/ui/switch.tsx";
import { useI18n } from "../../i18n/context.ts";

/**
 * The automatic error reports switch, in the Settings page's General
 * section: what the reports carry and whether they are sent.
 */
export function AutomaticErrorReportsSettings({
  automaticErrorReports,
}: {
  automaticErrorReports: {
    enabled: boolean;
    set: (enabled: boolean) => void;
  };
}) {
  const { t } = useI18n();
  return (
    <section
      className="settings-group"
      aria-labelledby="settings-privacy-diagnostics-title"
    >
      <h3
        className="settings-group-label"
        id="settings-privacy-diagnostics-title"
      >
        {t("settings.privacy_diagnostics")}
      </h3>
      <div className="settings-preference-list">
        <div className="settings-row">
          <div className="min-w-0">
            <span className="settings-row-label" id="automatic-error-reports">
              {t("report.automatic_errors")}
            </span>
            <p id="automatic-error-reports-summary">
              {t("report.automatic_errors_summary")}
            </p>
            <DiagnosticDisclosure label={t("report.automatic_errors_details")}>
              <ul className="mt-1 max-w-[540px] list-disc space-y-1 ps-4 leading-normal">
                <li>
                  <strong className="font-medium">
                    {t("report.automatic_errors_model")}
                  </strong>{" "}
                  {t("report.automatic_errors_model_fields")}
                </li>
                <li>
                  <strong className="font-medium">
                    {t("report.automatic_errors_exit")}
                  </strong>{" "}
                  {t("report.automatic_errors_exit_fields")}
                </li>
                <li>
                  <strong className="font-medium">
                    {t("report.automatic_errors_shared")}
                  </strong>{" "}
                  {t("report.automatic_errors_shared_fields")}
                </li>
              </ul>
              <p>{t("report.automatic_errors_excluded")}</p>
            </DiagnosticDisclosure>
          </div>
          <Switch.Root
            className="mt-0.5 h-4 w-7 shrink-0 self-start data-checked:bg-(--metask-state-complete)"
            aria-labelledby="automatic-error-reports"
            aria-describedby="automatic-error-reports-summary"
            checked={automaticErrorReports.enabled}
            onCheckedChange={automaticErrorReports.set}
          >
            <Switch.Thumb className="size-3 data-checked:translate-x-3" />
          </Switch.Root>
        </div>
      </div>
    </section>
  );
}
