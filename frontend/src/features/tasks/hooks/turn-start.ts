import { useHostClient } from "../../../services/react/host.tsx";

export function useTurnStartAnswer() {
  const client = useHostClient();
  return async (
    taskId: string,
    operationId: string,
    revision: string,
    answer: "retry" | "continue_without",
  ): Promise<boolean> => {
    const result = await client.tasks.answerTurnStart(
      taskId,
      operationId,
      revision,
      answer,
    );
    return result.answered;
  };
}
