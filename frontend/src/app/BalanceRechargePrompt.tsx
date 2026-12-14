import { useEffect, useRef, useState } from "react";
import type { RunView } from "../contracts/contracts.ts";
import { Button } from "../components/ui/button.tsx";
import { Dialog } from "../components/ui/dialog.tsx";
import { Icon } from "../components/ui/Icon.tsx";
import { useI18n } from "../i18n/context.ts";

export function BalanceRechargePrompt({
  task,
  authenticated,
  synchronized,
  onOpenRecharge,
}: {
  task: { id: string; runs: RunView[] } | null;
  authenticated: boolean;
  synchronized: boolean;
  onOpenRecharge: () => void;
}) {
  const { t } = useI18n();
  const observed = useRef<{ taskId: string | null; running: Set<string> }>({
    taskId: null,
    running: new Set(),
  });
  const [pendingTaskId, setPendingTaskId] = useState<string | null>(null);
  const cancel = useRef<HTMLButtonElement>(null);
  useEffect(() => {
    const previous = observed.current;
    if (!authenticated || !synchronized || previous.taskId !== task?.id) {
      previous.running.clear();
      setPendingTaskId(null);
    }
    previous.taskId = task?.id ?? null;
    if (!authenticated || !synchronized || !task) return;
    const running = new Set<string>();
    for (const run of task.runs) {
      if (!run.terminal) {
        running.add(run.id);
      } else if (
        previous.running.has(run.id) &&
        run.terminal.outcome === "failed" &&
        run.terminal.feedback.reason === "metask_insufficient_balance" &&
        run.terminal.feedback.guidance === "recharge"
      ) {
        setPendingTaskId(task.id);
      }
    }
    previous.running = running;
  }, [task, authenticated, synchronized]);
  return (
    <Dialog.Root
      open={Boolean(
        pendingTaskId &&
        pendingTaskId === task?.id &&
        authenticated &&
        synchronized,
      )}
      onOpenChange={(open) => !open && setPendingTaskId(null)}
    >
      <Dialog.Portal>
        <Dialog.Backdrop />
        <Dialog.Popup initialFocus={cancel}>
          <div className="flex items-center justify-between gap-4">
            <Dialog.Title className="font-medium">
              {t("membership.insufficient_title")}
            </Dialog.Title>
            <Dialog.Close
              className="icon-button"
              aria-label={t("common.close")}
            >
              <Icon name="close" />
            </Dialog.Close>
          </div>
          <Dialog.Description className="leading-relaxed">
            {t("membership.insufficient_description")}
          </Dialog.Description>
          <div className="mt-2 flex justify-end gap-2">
            <Dialog.Close render={<Button ref={cancel} variant="secondary" />}>
              {t("membership.insufficient_later")}
            </Dialog.Close>
            <Button
              className="bg-(--ui-content-primary) text-(--ui-surface-panel) hover:bg-(--ui-content-primary)"
              onClick={() => {
                setPendingTaskId(null);
                onOpenRecharge();
              }}
            >
              {t("account.membership.top_up")}
            </Button>
          </div>
        </Dialog.Popup>
      </Dialog.Portal>
    </Dialog.Root>
  );
}
