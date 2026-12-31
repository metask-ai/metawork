import { useEffect, useState } from "react";
import { useHostClient } from "../../../services/react/host.tsx";
import type { TaskRequests } from "../../../services/requests/tasks.ts";
import {
  completionAcknowledgementCandidate,
  completionReminderSuppressionTaskId,
} from "../completion-receipt.ts";

/** The one Host request the receipt sends. */
type CompletionHost = { tasks: Pick<TaskRequests, "markCompletionSeen"> };

/** Where the Task shows, as completionAcknowledgementCandidate reads it. */
export type CompletionView = Parameters<
  typeof completionAcknowledgementCandidate
>[0];

/**
 * The completion receipt: the latest completed Run of a Task the person has
 * in front of them, in the foreground and with nothing over it, is marked
 * seen with the Host, once. Its reminder in the Task list hides meanwhile;
 * if the Host does not mark it, the reminder comes back. An answer about an
 * acknowledgement that has ended, the Task gone from view or a newer
 * completion seen, changes nothing: that also drops the answers of an older
 * connection generation, whose snapshot the App no longer shows.
 *
 * Returns the Task whose completion reminder the Task list hides.
 */
export function useCompletionReceipt(view: CompletionView): string | null {
  const client: CompletionHost = useHostClient();
  const [failure, setFailure] = useState<string | null>(null);
  const acknowledgement = completionAcknowledgementCandidate(view);
  useEffect(() => {
    if (acknowledgement === null) return;
    const { taskId, runId, key } = acknowledgement;
    let current = true;
    setFailure((failed) => (failed === key ? null : failed));
    void client.tasks
      .markCompletionSeen(taskId, runId)
      .then(({ marked }) => {
        if (current && !marked) setFailure(key);
      })
      .catch(() => {
        if (current) setFailure(key);
      });
    return () => {
      current = false;
    };
    // The key names the acknowledgement; the rest of it follows the key.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [client, acknowledgement?.key]);
  return completionReminderSuppressionTaskId(acknowledgement, failure);
}
