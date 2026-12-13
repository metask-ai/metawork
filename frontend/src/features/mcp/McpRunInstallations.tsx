import type {
  McpInstallation,
  McpInstallationOperation,
} from "../../contracts/contracts.ts";
import { useI18n } from "../../i18n/context.ts";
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
 * started, and the notice of one the Host rejected. The app composes it
 * into the Task view, which owns the slot.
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
  return (
    <>
      {installation.operations
        .filter(
          (operation) =>
            operation.taskId === taskId && operation.runId === runId,
        )
        .map((operation) => (
          <RunInstallationCard
            key={operation.serverId}
            operation={operation}
            disabled={disabled}
            secretMaxBytes={secretMaxBytes}
          />
        ))}
      {installation.notice?.taskId === taskId &&
        installation.notice.runId === runId && (
          <p role="status">{t("mcp.install.rejected")}</p>
        )}
    </>
  );
}
