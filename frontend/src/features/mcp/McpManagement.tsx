import type { ReactNode } from "react";
import { useHostSession } from "../../services/react/host.tsx";
import { useStore } from "../../stores/react/use-store.ts";
import { snapshotStore } from "../../stores/snapshot.ts";
import { McpPage } from "./McpPage.tsx";
import { useMcpCommands } from "./hooks.ts";

/**
 * The MCP page as the app mounts it: the committed snapshot, the session
 * and the Host commands. The app hands in what the plugin pages share: their
 * navigation, their loading page and their search.
 *
 * The page belongs to one connection generation. A new one shows a page of
 * its own, keyed by it, which is what clearing the snapshot at a generation
 * change already did whenever it rendered between the two generations: what
 * the old page had in flight, open or typed goes with it. The result of a
 * command the old page sent never reaches it (hooks.ts).
 */
export function McpManagement({
  pluginNavigation,
  loading,
  query,
  onQuery,
}: {
  pluginNavigation: ReactNode;
  /** Shown until the committed snapshot has the MCP management view. */
  loading: ReactNode;
  query: string;
  onQuery: (query: string) => void;
}) {
  const snapshot = useStore(snapshotStore);
  const { generation, unavailable } = useHostSession();
  const commands = useMcpCommands();
  if (!snapshot?.mcp) return loading;
  return (
    <McpPage
      key={generation}
      pluginNavigation={pluginNavigation}
      management={snapshot.mcp}
      installationOperations={snapshot.mcpInstallation.operations}
      onCancelInstallation={commands.cancelInstallation}
      onCaptureInstallation={commands.captureInstallation}
      capabilities={{
        connectionApproval: snapshot.capabilities.mcpConnectionApproval,
        secretCapture: snapshot.capabilities.mcpSecretCapture,
        secretMaxBytes: snapshot.capabilities.mcpSecretMaxBytes,
        oauth: snapshot.capabilities.mcpOAuth,
      }}
      query={query}
      disabled={unavailable || !snapshot.capabilities.mcpManagement}
      onQuery={onQuery}
      onProbeHttpDraft={commands.probeHttpDraft}
      onVerifyAndAddHttpDraft={commands.verifyAndAddHttpDraft}
      onCreateOAuthHttp={commands.createOAuthHttp}
      onUpdateStdio={commands.updateStdio}
      onUpdateHttp={commands.updateHttp}
      onRename={commands.rename}
      onApprove={commands.approve}
      onCaptureSecret={commands.captureSecret}
      onAuthorize={commands.authorize}
      onCancelAuthorization={commands.cancelAuthorization}
      onSetEnabled={commands.setEnabled}
      onSetAllowedTools={commands.setAllowedTools}
      onRemove={commands.remove}
      onTest={commands.test}
      onApply={commands.apply}
      onRefresh={commands.refresh}
    />
  );
}
