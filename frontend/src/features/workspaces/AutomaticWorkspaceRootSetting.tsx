import { useEffect, useRef, useState, type RefObject } from "react";
import type { AppSnapshot } from "../../contracts/contracts.ts";
import { Button } from "../../components/ui/button.tsx";
import { useI18n, type MessageId } from "../../i18n/context.ts";

type AutomaticWorkspaceRoot = AppSnapshot["automaticWorkspaceRoot"];
export type AutomaticWorkspaceRootAction = "choose" | "reset" | "retry";
export type AutomaticWorkspaceRootMutationOutcome =
  "applied" | "cancelled" | false;
/**
 * The automatic workspace root's commands, each conditioned on the
 * generation of the root it was asked from.
 */
export type AutomaticWorkspaceRootActions = Record<
  AutomaticWorkspaceRootAction,
  (expectedGeneration: string) => Promise<AutomaticWorkspaceRootMutationOutcome>
>;

/** What the row shows of a command it asked for, and where focus returns. */
export type AutomaticWorkspaceRootSettingState = {
  pending: { action: AutomaticWorkspaceRootAction; generation: string } | null;
  failed: boolean;
  buttons: Record<
    AutomaticWorkspaceRootAction,
    RefObject<HTMLButtonElement | null>
  >;
  mutate(action: AutomaticWorkspaceRootAction): Promise<void>;
};

/**
 * The automatic workspace root row's command state. It lives as long as the
 * Settings page, not the General section: a command asked for stays in
 * flight, and its failure shown, while the person looks at another section
 * and comes back.
 */
export function useAutomaticWorkspaceRootSetting(
  automaticWorkspaceRoot: AutomaticWorkspaceRoot,
  actions: AutomaticWorkspaceRootActions,
): AutomaticWorkspaceRootSettingState {
  const [automaticRootPending, setAutomaticRootPending] = useState<{
    action: AutomaticWorkspaceRootAction;
    generation: string;
  } | null>(null);
  const [automaticRootMutationFailed, setAutomaticRootMutationFailed] =
    useState(false);
  const automaticRootChooseButton = useRef<HTMLButtonElement>(null);
  const automaticRootResetButton = useRef<HTMLButtonElement>(null);
  const automaticRootRetryButton = useRef<HTMLButtonElement>(null);
  const automaticRootGeneration = useRef(automaticWorkspaceRoot.generation);
  automaticRootGeneration.current = automaticWorkspaceRoot.generation;
  useEffect(() => {
    if (
      !automaticRootPending ||
      automaticRootPending.generation === automaticWorkspaceRoot.generation
    )
      return;
    const action = automaticRootPending.action;
    setAutomaticRootPending(null);
    setAutomaticRootMutationFailed(false);
    restoreAutomaticRootFocus(action);
  }, [automaticWorkspaceRoot.generation, automaticRootPending]);
  function restoreAutomaticRootFocus(action: AutomaticWorkspaceRootAction) {
    const origin =
      action === "choose"
        ? automaticRootChooseButton
        : action === "reset"
          ? automaticRootResetButton
          : automaticRootRetryButton;
    window.requestAnimationFrame(() =>
      (
        origin.current ??
        automaticRootChooseButton.current ??
        automaticRootResetButton.current ??
        automaticRootRetryButton.current
      )?.focus(),
    );
  }
  async function mutateAutomaticWorkspaceRoot(
    action: AutomaticWorkspaceRootAction,
  ) {
    if (automaticRootPending) return;
    const generation = automaticWorkspaceRoot.generation;
    setAutomaticRootMutationFailed(false);
    setAutomaticRootPending({ action, generation });
    const invoke =
      action === "choose"
        ? actions.choose
        : action === "reset"
          ? actions.reset
          : actions.retry;
    let outcome: AutomaticWorkspaceRootMutationOutcome;
    try {
      outcome = await invoke(generation);
    } catch {
      outcome = false;
    }
    // A canonical refresh can win the race with a lost/late command result.
    // Once generation advances, that Snapshot is authoritative for both the
    // value and the action state; never paint a stale local failure over it.
    if (automaticRootGeneration.current !== generation) return;
    if (outcome === "applied") return;
    setAutomaticRootPending(null);
    setAutomaticRootMutationFailed(outcome === false);
    restoreAutomaticRootFocus(action);
  }
  return {
    pending: automaticRootPending,
    failed: automaticRootMutationFailed,
    buttons: {
      choose: automaticRootChooseButton,
      reset: automaticRootResetButton,
      retry: automaticRootRetryButton,
    },
    mutate: mutateAutomaticWorkspaceRoot,
  };
}

/** The General section's row for the automatic workspace root. */
export function AutomaticWorkspaceRootSetting({
  root: automaticWorkspaceRoot,
  setting,
  disabled,
}: {
  root: AutomaticWorkspaceRoot;
  setting: AutomaticWorkspaceRootSettingState;
  disabled: boolean;
}) {
  const { t } = useI18n();
  const {
    pending: automaticRootPending,
    failed: automaticRootMutationFailed,
    mutate: mutateAutomaticWorkspaceRoot,
  } = setting;
  const automaticRootChooseButton = setting.buttons.choose;
  const automaticRootResetButton = setting.buttons.reset;
  const automaticRootRetryButton = setting.buttons.retry;
  const automaticRootDisplay =
    automaticWorkspaceRoot.canonicalRoot ??
    t("settings.automatic_workspace.location_unavailable");
  const automaticRootHasAttention = automaticWorkspaceRoot.health !== "ready";
  const automaticRootHealthMessage: MessageId =
    automaticWorkspaceRoot.health === "write_failed" &&
    automaticWorkspaceRoot.canonicalRoot === null
      ? "settings.automatic_workspace.health.write_failed_no_active"
      : `settings.automatic_workspace.health.${automaticWorkspaceRoot.health}`;
  return (
    <div className="settings-row settings-automatic-root-row">
      <div className="settings-automatic-root-copy">
        <span className="settings-row-label">
          {t("settings.automatic_workspace.title")}
        </span>
        <p>{t("settings.automatic_workspace.help")}</p>
        <div className="settings-automatic-root-value">
          <code
            className="settings-automatic-root-location"
            title={automaticRootDisplay}
          >
            {automaticRootDisplay}
          </code>
          {automaticWorkspaceRoot.mode === "system_default" ? (
            <span className="settings-automatic-root-default">
              {t("settings.automatic_workspace.system_default")}
            </span>
          ) : null}
        </div>
        {automaticRootHasAttention ? (
          <p className="settings-automatic-root-health" role="status">
            {t(automaticRootHealthMessage)}
          </p>
        ) : null}
        {automaticRootMutationFailed && !automaticRootHasAttention ? (
          <p className="settings-automatic-root-error" role="alert">
            {t("settings.automatic_workspace.command_failed")}
          </p>
        ) : null}
      </div>
      <div className="settings-automatic-root-actions">
        {automaticWorkspaceRoot.canChoose ? (
          <Button
            ref={automaticRootChooseButton}
            variant="secondary"
            size="sm"
            disabled={disabled || automaticRootPending !== null}
            onClick={() => void mutateAutomaticWorkspaceRoot("choose")}
          >
            {automaticRootPending?.action === "choose"
              ? t("settings.automatic_workspace.choosing")
              : t("settings.automatic_workspace.choose")}
          </Button>
        ) : null}
        {automaticWorkspaceRoot.canReset ? (
          <Button
            ref={automaticRootResetButton}
            variant="secondary"
            size="sm"
            disabled={disabled || automaticRootPending !== null}
            onClick={() => void mutateAutomaticWorkspaceRoot("reset")}
          >
            {automaticRootPending?.action === "reset"
              ? t("settings.automatic_workspace.resetting")
              : t("settings.automatic_workspace.reset")}
          </Button>
        ) : null}
        {automaticWorkspaceRoot.canRetry ? (
          <Button
            ref={automaticRootRetryButton}
            variant="secondary"
            size="sm"
            disabled={disabled || automaticRootPending !== null}
            onClick={() => void mutateAutomaticWorkspaceRoot("retry")}
          >
            {automaticRootPending?.action === "retry"
              ? t("settings.automatic_workspace.retrying")
              : t("settings.automatic_workspace.retry")}
          </Button>
        ) : null}
      </div>
    </div>
  );
}
