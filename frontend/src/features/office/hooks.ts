import type { OfficeAnswerAction } from "../../contracts/contracts.ts";
import type { BridgeClient } from "../../services/client.ts";
import { useHostCommand } from "../../services/react/host-command.ts";
import { useHostClient } from "../../services/react/host.tsx";
import { settledValue } from "../../services/react/settled-value.ts";

/** The Host requests of the Office card: the narrow port it uses. */
type OfficeHost = Pick<BridgeClient, "office">;

/**
 * The Office card's answer. Whatever the Host says, the card then reads the
 * committed view, which alone says what changed; a result of an older
 * generation rejects as stale (settledValue), and the card shows nothing
 * for it.
 */
export function useOfficeRequestCommands() {
  const client: OfficeHost = useHostClient();
  const command = useHostCommand({ refresh: true, refreshOnError: true });
  return {
    answer: (
      taskId: string,
      runId: string,
      requestId: string,
      revision: number,
      action: OfficeAnswerAction,
    ) =>
      settledValue(
        command.run(() =>
          client.office.answerRequest(
            taskId,
            runId,
            requestId,
            revision,
            action,
          ),
        ),
      ),
  };
}
