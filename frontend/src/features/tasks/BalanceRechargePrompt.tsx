import { useEffect, useRef, useState, type RefObject } from "react";
import type { TaskView } from "../../contracts/contracts.ts";
import { Button } from "../../components/ui/button.tsx";
import { Dialog } from "../../components/ui/dialog.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n } from "../../i18n/context.ts";

/**
 * Asks once to top up when the current Run of the conversation in view
 * fails for the Metask balance. The conversation mounts it for a signed-in,
 * synchronized view with nothing over it only, and keys it so that another
 * Task, account or connection begins again: a terminal snapshot alone (for
 * example when loading history) never opens the dialog. Top up is the
 * account's own recharge, handed in; the Run's card keeps its own button
 * after the prompt is answered.
 */
export function BalanceRechargePrompt({
  task,
  busy,
  returnFocus,
  onOpenRecharge,
}: {
  task: Pick<TaskView, "currentRunId" | "runs">;
  busy: boolean;
  returnFocus: RefObject<HTMLElement | null>;
  onOpenRecharge: () => void;
}) {
  const { t } = useI18n();
  const cancel = useRef<HTMLButtonElement>(null);
  const run =
    task.runs.find((item) => item.id === task.currentRunId) ?? task.runs.at(-1);
  const insufficient =
    run?.terminal?.outcome === "failed" &&
    run.terminal.feedback.reason === "metask_insufficient_balance" &&
    run.terminal.feedback.guidance === "recharge";
  const runningId = run && !run.terminal ? run.id : null;
  const [observedRunId, setObservedRunId] = useState<string | null>(null);
  const open = insufficient && observedRunId === run.id;
  useEffect(() => {
    if (!open) setObservedRunId(runningId);
  }, [runningId, open]);

  return (
    <Dialog.Root
      open={open}
      onOpenChange={(nextOpen) => !nextOpen && setObservedRunId(null)}
    >
      <Dialog.Portal>
        <Dialog.Backdrop />
        <Dialog.Popup initialFocus={cancel} finalFocus={returnFocus}>
          <div className="flex items-center justify-between gap-4">
            <Dialog.Title className="font-medium">
              {t("run.recharge_prompt.title")}
            </Dialog.Title>
            <Dialog.Close
              className="icon-button"
              aria-label={t("common.close")}
            >
              <Icon name="close" />
            </Dialog.Close>
          </div>
          <Dialog.Description className="leading-relaxed">
            {t("run.recharge_prompt.description")}
          </Dialog.Description>
          <div className="mt-2 flex justify-end gap-2">
            <Dialog.Close render={<Button ref={cancel} variant="secondary" />}>
              {t("run.recharge_prompt.later")}
            </Dialog.Close>
            <Button
              className="bg-(--ui-content-primary) text-(--ui-surface-panel) hover:bg-(--ui-content-primary)"
              disabled={busy}
              title={t("settings.account_recharge_browser_hint")}
              onClick={() => {
                setObservedRunId(null);
                onOpenRecharge();
              }}
            >
              <Icon name="external-link" />
              {t("run.recharge_prompt.open")}
            </Button>
          </div>
        </Dialog.Popup>
      </Dialog.Portal>
    </Dialog.Root>
  );
}
