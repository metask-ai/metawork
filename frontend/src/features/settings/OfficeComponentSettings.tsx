import { useEffect, useState } from "react";
import type { BridgeClient } from "../../bridge/client.ts";
import type {
  ComponentAction,
  OfficeComponentView,
} from "../../bridge/office-component.ts";
import { Button } from "../../components/ui/button.tsx";
import { useI18n } from "../../i18n/context.ts";

export function OfficeComponentSettings({
  client,
  generation,
}: {
  client: Pick<
    BridgeClient,
    "describeOfficeComponent" | "changeOfficeComponent"
  >;
  generation: string;
}) {
  const { t, locale } = useI18n();
  const [view, setView] = useState<OfficeComponentView>();
  const [failed, setFailed] = useState(false);
  const [pending, setPending] = useState(false);
  const [refresh, setRefresh] = useState(0);
  useEffect(() => {
    let live = true;
    let timer: ReturnType<typeof setTimeout>;
    async function read() {
      try {
        const current = await client.describeOfficeComponent();
        if (!live) return;
        setView(current);
        setFailed(false);
        if (["downloading", "verifying", "installing"].includes(current.phase))
          timer = setTimeout(read, 350);
      } catch {
        if (live) setFailed(true);
      }
    }
    void read();
    return () => {
      live = false;
      clearTimeout(timer);
    };
  }, [client, generation, refresh]);

  const change = async (action: ComponentAction) => {
    if (!view || pending) return;
    setPending(true);
    try {
      await client.changeOfficeComponent(generation, view.revision, action);
      setRefresh((n) => n + 1);
    } catch {
      setFailed(true);
    } finally {
      setPending(false);
    }
  };
  const number = (n: number) => n.toLocaleString(locale);
  const action: ComponentAction =
    view?.phase === "ready"
      ? "reinstall"
      : view?.phase === "repair_required"
        ? "repair"
        : view &&
            ["downloading", "verifying", "installing"].includes(view.phase)
          ? "cancel"
          : "install";
  return (
    <section
      id="settings-components"
      className="settings-section"
      aria-labelledby="component-heading"
    >
      <div className="settings-section-heading">
        <h2 id="component-heading">{t("components.title")}</h2>
      </div>
      <div className="settings-group">
        <h3 className="settings-group-label">Office Python</h3>
        <div className="settings-preference-list">
          <div className="settings-row">
            {failed ? (
              <>
                <p role="status">{t("components.unavailable")}</p>
                <Button
                  variant="secondary"
                  size="sm"
                  onClick={() => setRefresh((n) => n + 1)}
                >
                  {t("components.reload")}
                </Button>
              </>
            ) : view ? (
              <>
                <div className="min-w-0">
                  <span className="settings-row-label">
                    {t("components.detail", {
                      version: view.version,
                      python: view.python,
                      download: number(view.bytes),
                      installed: number(view.installedBytes),
                    })}
                  </span>
                  <p role="status">
                    {t(`components.phase.${view.phase}`)}
                    {view.reason &&
                      ` · ${t(`components.reason.${view.reason}`)}`}
                  </p>
                  {view.phase === "downloading" && (
                    <p>
                      <progress
                        aria-label={t("components.phase.downloading")}
                        value={view.received}
                        max={view.bytes}
                      />{" "}
                      <span>
                        {number(view.received)} / {number(view.bytes)} B
                      </span>
                    </p>
                  )}
                </div>
                <Button
                  variant="secondary"
                  size="sm"
                  disabled={pending}
                  onClick={() => void change(action)}
                >
                  {t(`components.action.${action}`)}
                </Button>
              </>
            ) : (
              <p role="status">{t("components.loading")}</p>
            )}
          </div>
        </div>
      </div>
    </section>
  );
}
