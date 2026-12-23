/**
 * The one notice that damaged configuration files were set aside and started
 * again. The Host keeps what the user has not seen yet, so it comes back
 * until it is answered (docs/data-storage.md, "读不了怎么办").
 */
import { useCallback, useEffect, useState } from "react";

import { Icon } from "../../components/ui/Icon.tsx";
import { Button } from "../../components/ui/button.tsx";
import type { RecoveredConfig } from "../../contracts/config-recovery.ts";
import { useI18n } from "../../i18n/context.ts";
import type { BridgeClient } from "../../services/client.ts";

export type ConfigRecoveryControl = {
  configs: RecoveredConfig[];
  acknowledge: () => void;
};

/** What the user has not seen yet, read on each new connection. */
export function useConfigRecovery(
  client: Pick<
    BridgeClient,
    "describeConfigRecovery" | "acknowledgeConfigRecovery"
  >,
  connected: boolean,
  generation: string,
): ConfigRecoveryControl {
  const [configs, setConfigs] = useState<RecoveredConfig[]>([]);

  useEffect(() => {
    if (!connected) return;
    let current = true;
    void client
      .describeConfigRecovery()
      .then((next) => {
        if (current) setConfigs(next);
      })
      .catch(() => {});
    return () => {
      current = false;
    };
  }, [client, connected, generation]);

  const acknowledge = useCallback(() => {
    // Seen is seen: if the Host cannot record it, the next start asks again.
    setConfigs([]);
    void client.acknowledgeConfigRecovery(configs).catch(() => {});
  }, [client, configs]);

  return { configs, acknowledge };
}

export function ConfigRecoveryNotice({
  control: { configs, acknowledge },
  automaticWorkspaceRoot,
}: {
  control: ConfigRecoveryControl;
  /** Where new automatic workspaces go now. */
  automaticWorkspaceRoot: string | null;
}) {
  const { t } = useI18n();
  if (configs.length === 0) return null;
  return (
    <div className="task-persistence-error" role="alert">
      <Icon name="warning" />
      <div className="confirmation-notice-copy">
        <span>{t("config_recovery.title")}</span>
        {configs.map((config) => (
          <small key={config}>
            {config === "automatic_workspaces"
              ? t("config_recovery.automatic_workspaces", {
                  path:
                    automaticWorkspaceRoot ??
                    t("settings.automatic_workspace.location_unavailable"),
                })
              : t(`config_recovery.${config}`)}
          </small>
        ))}
      </div>
      <Button type="button" variant="secondary" size="sm" onClick={acknowledge}>
        {t("config_recovery.acknowledge")}
      </Button>
    </div>
  );
}
