import { useState, type Ref } from "react";
import { Button } from "../../components/ui/button.tsx";
import { useI18n } from "../../i18n/context.ts";
import { isStaleHostCommand } from "../../services/react/settled-value.ts";
import type { MemorySettingsPort } from "./hooks.ts";

/**
 * Settings' Memory section: the switch and what it means. The notes are not
 * listed here; the person reviews and changes them by telling MetaWork in a
 * Task. The Host's answers are the truth: the section reads the switch
 * again after every change.
 */
export function MemorySettings({
  port,
  disabled,
  headingRef,
}: {
  port: MemorySettingsPort;
  disabled: boolean;
  headingRef?: Ref<HTMLHeadingElement>;
}) {
  const { t } = useI18n();
  const memory = port.loading || port.failed ? null : port.memory?.value;
  const [switching, setSwitching] = useState(false);
  const [switchFailed, setSwitchFailed] = useState<
    "read_failed" | "switch_failed" | null
  >(null);

  async function setEnabled(enabled: boolean) {
    setSwitching(true);
    setSwitchFailed(null);
    try {
      const result = await port.setEnabled(enabled);
      // The switch shows, so "unavailable" is its file alone: not read at
      // start, and never written over.
      if (result.outcome !== "saved")
        setSwitchFailed(
          result.outcome === "unavailable" ? "read_failed" : "switch_failed",
        );
      port.reload();
    } catch (error) {
      if (isStaleHostCommand(error)) return;
      setSwitchFailed("switch_failed");
    } finally {
      setSwitching(false);
    }
  }

  return (
    <section id="settings-memory" className="settings-section">
      <div className="settings-section-heading">
        <h2 ref={headingRef} tabIndex={-1}>
          {t("settings.memory")}
        </h2>
      </div>
      <div className="settings-group">
        <div className="settings-instructions">
          <p>{t("settings.memory.help")}</p>
          <p>{t("settings.memory.manage")}</p>
          <p>{t("settings.memory.where")}</p>
          {port.loading ? (
            <p role="status">{t("settings.memory.loading")}</p>
          ) : null}
          {port.failed ? (
            <div className="settings-instructions-notice" role="alert">
              <p className="settings-instructions-error">
                {t("settings.memory.load_failed")}
              </p>
              <Button
                variant="secondary"
                size="sm"
                disabled={disabled}
                onClick={() => port.reload()}
              >
                {t("settings.memory.reload")}
              </Button>
            </div>
          ) : null}
          {memory?.state === "unavailable" ? (
            <p className="settings-instructions-error" role="status">
              {t("settings.memory.unavailable")}
            </p>
          ) : null}
          {memory?.state === "ready" ? (
            <>
              <label className="settings-memory-switch">
                <input
                  type="checkbox"
                  className="focus-ring"
                  checked={memory.enabled}
                  disabled={disabled || switching}
                  onChange={(event) =>
                    void setEnabled(event.currentTarget.checked)
                  }
                />
                {t("settings.memory.enabled")}
              </label>
              {switchFailed ? (
                <p className="settings-instructions-error" role="alert">
                  {t(`settings.memory.${switchFailed}`)}
                </p>
              ) : null}
            </>
          ) : null}
        </div>
      </div>
    </section>
  );
}
