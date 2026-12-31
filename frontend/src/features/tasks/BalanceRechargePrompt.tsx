import { useRef, useState, type RefObject } from "react";
import { Button } from "../../components/ui/button.tsx";
import { Dialog } from "../../components/ui/dialog.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n } from "../../i18n/context.ts";
import {
  answerRechargePrompt,
  beginRechargePrompt,
  observeRechargePrompt,
  rechargePromptOpen,
  type RechargePromptTask,
} from "./recharge-prompt.ts";

/**
 * Asks once to top up when the current Run of the conversation in view
 * fails for the Metask balance (recharge-prompt.ts). The conversation mounts
 * it for a signed-in, synchronized view only, and keys it so that another
 * Task, account or connection begins again. Top up is the account's own
 * recharge, handed in; the Run's card keeps its own button after the prompt
 * is answered.
 */
export function BalanceRechargePrompt({
  task,
  covered,
  busy,
  returnFocus,
  onOpenRecharge,
}: {
  task: RechargePromptTask;
  /** Whether the App holds something over the conversation. */
  covered: boolean;
  /** An account command is in flight. */
  busy: boolean;
  /**
   * Where focus returns when the prompt closes: the Composer. A prompt that
   * hides under a cover leaves focus to what covers it.
   */
  returnFocus: RefObject<HTMLElement | null>;
  /** Opens the recharge page for the Run the prompt asks about. */
  onOpenRecharge: (runId: string) => void;
}) {
  const { t } = useI18n();
  const cancel = useRef<HTMLButtonElement>(null);
  const [prompt, setPrompt] = useState(() => beginRechargePrompt(task));
  // Takes in each view as it renders, so a Run that ends asks in the same
  // render, and an end is never taken in twice.
  const observed = observeRechargePrompt(prompt, task, covered);
  if (observed !== prompt) setPrompt(observed);
  const open = rechargePromptOpen(observed, task, covered);
  const answer = () => setPrompt(answerRechargePrompt);

  return (
    <Dialog.Root open={open} onOpenChange={(nextOpen) => !nextOpen && answer()}>
      <Dialog.Portal>
        <Dialog.Backdrop />
        <Dialog.Popup
          initialFocus={cancel}
          finalFocus={() => (covered ? false : returnFocus.current)}
        >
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
                const runId = observed.asking;
                answer();
                if (runId !== null) onOpenRecharge(runId);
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
