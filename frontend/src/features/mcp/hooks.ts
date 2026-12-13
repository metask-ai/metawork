import type {
  McpHttpConnectionInput,
  McpHttpDraftHeader,
  McpMutationResult,
  McpSecretSlot,
  McpStdioConnectionInput,
} from "../../contracts/contracts.ts";
import type { BridgeClient } from "../../services/client.ts";
import { useHostClient, useHostSession } from "../../services/react/host.tsx";

/** The Host requests of MCP: the narrow port this feature uses. */
type McpHost = Pick<
  BridgeClient,
  | "cancelMcpInstallation"
  | "probeMcpHttpDraft"
  | "verifyAndAddMcpHttpDraft"
  | "createMcpHttpServer"
  | "updateMcpStdioConnection"
  | "updateMcpHttpConnection"
  | "renameMcpServer"
  | "approveMcpConnection"
  | "captureMcpSecret"
  | "authorizeMcpOAuth"
  | "cancelMcpAuthorization"
  | "setMcpServerEnabled"
  | "setMcpAllowedTools"
  | "removeMcpServer"
  | "testMcpConnection"
  | "applyMcpConfiguration"
  | "refreshMcpCatalog"
>;

/**
 * How each MCP command reads the committed view after it, as App did:
 * `change` after a change the Host saved to the desired configuration,
 * `publish` after any result, both after a failure too.
 */
function useMcpRefresh() {
  const { refresh } = useHostSession();
  // The Host result is already committed. A failed follow-up refresh is
  // published by the connection owner, never reported as a failed operation.
  const committedView = () => refresh().catch(() => undefined);
  return {
    async change<
      T extends
        McpMutationResult | { outcome: "failed" | "busy" | "unavailable" },
    >(mutation: () => Promise<T>): Promise<T> {
      try {
        const result = await mutation();
        if ("desiredGeneration" in result && result.outcome !== "unchanged")
          await committedView();
        return result;
      } catch (error) {
        await committedView();
        throw error;
      }
    },
    async publish<T>(call: () => Promise<T>): Promise<T> {
      try {
        const result = await call();
        await committedView();
        return result;
      } catch (error) {
        await committedView();
        throw error;
      }
    },
  };
}

/** The commands of an MCP installation card. */
export function useMcpInstallationCommands() {
  const client: McpHost = useHostClient();
  const refresh = useMcpRefresh();
  return {
    cancelInstallation: (id: string, revision: string) =>
      refresh.change(() => client.cancelMcpInstallation(id, revision)),
    captureInstallation: (
      generation: string,
      id: string,
      slot: string,
      secret: string,
    ) =>
      refresh.change(() =>
        client.captureMcpSecret(
          generation,
          id,
          { kind: "installation_credential", name: slot },
          secret,
        ),
      ),
  };
}

/**
 * The commands of the MCP page. Each one that may change the desired
 * configuration names the generation of it the page read, which the Host
 * checks (a CAS condition, not a connection generation).
 */
export function useMcpCommands() {
  const client: McpHost = useHostClient();
  const refresh = useMcpRefresh();
  const installation = useMcpInstallationCommands();
  return {
    ...installation,
    probeHttpDraft: (
      generation: string,
      displayName: string,
      endpoint: string,
    ) => client.probeMcpHttpDraft(generation, displayName, endpoint),
    verifyAndAddHttpDraft: (
      generation: string,
      displayName: string,
      endpoint: string,
      headers: McpHttpDraftHeader[],
    ) =>
      refresh.change(() =>
        client.verifyAndAddMcpHttpDraft(
          generation,
          displayName,
          endpoint,
          headers,
        ),
      ),
    createOAuthHttp: (generation: string, input: McpHttpConnectionInput) =>
      refresh.change(() => client.createMcpHttpServer(generation, input)),
    updateStdio: (
      generation: string,
      serverId: string,
      input: McpStdioConnectionInput,
    ) =>
      refresh.change(() =>
        client.updateMcpStdioConnection(generation, serverId, input),
      ),
    updateHttp: (
      generation: string,
      serverId: string,
      input: McpHttpConnectionInput,
    ) =>
      refresh.change(() =>
        client.updateMcpHttpConnection(generation, serverId, input),
      ),
    rename: (generation: string, serverId: string, displayName: string) =>
      refresh.change(() =>
        client.renameMcpServer(generation, serverId, displayName),
      ),
    approve: (generation: string, serverId: string) =>
      refresh.change(() => client.approveMcpConnection(generation, serverId)),
    captureSecret: (
      generation: string,
      serverId: string,
      slot: McpSecretSlot,
      secret: string,
    ) =>
      refresh.change(() =>
        client.captureMcpSecret(generation, serverId, slot, secret),
      ),
    authorize: (generation: string, serverId: string) =>
      client.authorizeMcpOAuth(generation, serverId),
    cancelAuthorization: (operationId: string) =>
      client.cancelMcpAuthorization(operationId),
    setEnabled: (generation: string, serverId: string, enabled: boolean) =>
      refresh.change(() =>
        client.setMcpServerEnabled(generation, serverId, enabled),
      ),
    setAllowedTools: (
      generation: string,
      serverId: string,
      toolNames: string[],
    ) =>
      refresh.change(() =>
        client.setMcpAllowedTools(generation, serverId, toolNames),
      ),
    remove: (generation: string, serverId: string) =>
      refresh.change(() => client.removeMcpServer(generation, serverId)),
    test: (generation: string, serverId: string) =>
      refresh.publish(() => client.testMcpConnection(generation, serverId)),
    apply: (serverId?: string) =>
      refresh.publish(() => client.applyMcpConfiguration(serverId)),
    refresh: () => refresh.publish(() => client.refreshMcpCatalog()),
  };
}
