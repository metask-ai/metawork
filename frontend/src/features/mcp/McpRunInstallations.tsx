import type {
  McpInstallation,
  McpInstallationOperation,
} from "../../contracts/contracts.ts";
import { useI18n } from "../../i18n/context.ts";
import { useHostSession } from "../../services/react/host.tsx";
import { McpInstallationCard } from "./McpInstallationCard.tsx";
import { useMcpInstallationCommands } from "./hooks.ts";

function RunInstallationCard(props: {
  operation: McpInstallationOperation;
  disabled: boolean;
  secretMaxBytes: number;
}) {
  const commands = useMcpInstallationCommands();
  return (
    <McpInstallationCard
      {...props}
      onCancelInstallation={commands.cancelInstallation}
      onCaptureInstallation={commands.captureInstallation}
    />
  );
}

/**
 * What MCP shows under one Run of a Task: the installations that Run
 * started which still show (mcpAtRun), and the notice of one the Host
 * rejected. The app composes it into the Task view, which owns the slot.
 *
 * A card belongs to one connection generation, as the MCP page does: a new
 * one shows a card of its own, so nothing the old one had in flight stays
 * pending, and its result never reaches the new one (hooks.ts).
 */
export function McpRunInstallations({
  installation,
  taskId,
  runId,
  disabled,
  secretMaxBytes,
}: {
  installation: McpInstallation;
  taskId: string;
  runId: string;
  disabled: boolean;
  secretMaxBytes: number;
}) {
  const { t } = useI18n();
  const { generation } = useHostSession();
  const { operations, notice } = mcpAtRun(installation, taskId, runId);
  return (
    <>
      {operations.map((operation) => (
        <RunInstallationCard
          key={`${generation}:${operation.serverId}`}
          operation={operation}
          disabled={disabled}
          secretMaxBytes={secretMaxBytes}
        />
      ))}
      {notice && (
        <p role="status">
          {t(
            notice.action === "remove"
              ? "mcp.install.remove_not_done"
              : "mcp.install.rejected",
          )}
        </p>
      )}
    </>
  );
}

/**
 * The installations one Run of a Task shows, and the Host's notice for it.
 * An installation shows while it is under way, waits for the user, failed
 * or found no tools; one that is ready or cancelled leaves the conversation,
 * and the MCP page tells its result. The app asks this whether a Run has
 * anything to show, so what it decides is what the Run shows.
 */
export function mcpAtRun(
  installation: McpInstallation,
  taskId: string,
  runId: string,
) {
  const { notice } = installation;
  return {
    operations: installation.operations.filter(
      (operation) =>
        operation.taskId === taskId &&
        operation.runId === runId &&
        operation.phase !== "ready" &&
        operation.phase !== "cancelled",
    ),
    notice: notice?.taskId === taskId && notice.runId === runId ? notice : null,
  };
}
