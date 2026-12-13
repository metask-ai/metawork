import type {
  McpHttpConnectionInput,
  McpHttpDraftHeader,
  McpMutationResult,
  McpSecretSlot,
  McpStdioConnectionInput,
} from "../../contracts/contracts.ts";
import type { BridgeClient } from "../../services/client.ts";
import {
  useHostCommand,
  type HostCommandOptions,
  type HostCommandOutcome,
} from "../../services/react/host-command.ts";
import { useHostClient } from "../../services/react/host.tsx";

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

/** What a command that may change the desired configuration returns. */
type McpChange =
  McpMutationResult | { outcome: "failed" | "busy" | "unavailable" };

/**
 * A change reads the committed view again when the Host saved one to the
 * desired configuration, and after a failure.
 */
const change: HostCommandOptions<McpChange> = {
  refresh: (result) =>
    "desiredGeneration" in result && result.outcome !== "unchanged",
  refreshOnError: true,
};
/** Test, apply and the catalog refresh read it after any result. */
const publish: HostCommandOptions<unknown> = {
  refresh: true,
  refreshOnError: true,
};
/** Probe, authorize and cancelling an authorization read nothing. */
const request: HostCommandOptions<unknown> = {};

/**
 * What a view awaits: the command's value, or its error thrown; a command
 * the session could not take was not sent, and fails. A result of an older
 * generation never arrives: the view that awaits it belongs to that
 * generation (the feature keys it by generation), so nothing after its
 * await may run.
 */
async function settledValue<T>(
  outcome: Promise<HostCommandOutcome<T>>,
): Promise<T> {
  const result = await outcome;
  switch (result.kind) {
    case "settled":
      return result.value;
    case "failed":
      throw result.error;
    case "stale":
      return new Promise<T>(() => undefined);
    case "busy":
    case "unavailable":
      throw new Error("The Host session cannot take the command now");
  }
}

type Send<T> = <R extends T>(call: () => Promise<R>) => Promise<R>;

/** Sends commands through one useHostCommand, as a view awaits them. */
function useSend<T>(options: HostCommandOptions<T>): Send<T> {
  const command = useHostCommand(options);
  return (call) => settledValue(command.run(call));
}

function installationCommands(client: McpHost, send: Send<McpChange>) {
  return {
    cancelInstallation: (id: string, revision: string) =>
      send(() => client.cancelMcpInstallation(id, revision)),
    captureInstallation: (
      generation: string,
      id: string,
      slot: string,
      secret: string,
    ) =>
      send(() =>
        client.captureMcpSecret(
          generation,
          id,
          { kind: "installation_credential", name: slot },
          secret,
        ),
      ),
  };
}

/** The commands of an MCP installation card. */
export function useMcpInstallationCommands() {
  const client: McpHost = useHostClient();
  return installationCommands(client, useSend(change));
}

/**
 * The commands of the MCP page. Each one that may change the desired
 * configuration names the generation of it the page read, which the Host
 * checks (a CAS condition, not a connection generation).
 */
export function useMcpCommands() {
  const client: McpHost = useHostClient();
  const changed = useSend(change);
  const published = useSend(publish);
  const requested = useSend(request);
  return {
    ...installationCommands(client, changed),
    probeHttpDraft: (
      generation: string,
      displayName: string,
      endpoint: string,
    ) =>
      requested(() =>
        client.probeMcpHttpDraft(generation, displayName, endpoint),
      ),
    verifyAndAddHttpDraft: (
      generation: string,
      displayName: string,
      endpoint: string,
      headers: McpHttpDraftHeader[],
    ) =>
      changed(() =>
        client.verifyAndAddMcpHttpDraft(
          generation,
          displayName,
          endpoint,
          headers,
        ),
      ),
    createOAuthHttp: (generation: string, input: McpHttpConnectionInput) =>
      changed(() => client.createMcpHttpServer(generation, input)),
    updateStdio: (
      generation: string,
      serverId: string,
      input: McpStdioConnectionInput,
    ) =>
      changed(() =>
        client.updateMcpStdioConnection(generation, serverId, input),
      ),
    updateHttp: (
      generation: string,
      serverId: string,
      input: McpHttpConnectionInput,
    ) =>
      changed(() =>
        client.updateMcpHttpConnection(generation, serverId, input),
      ),
    rename: (generation: string, serverId: string, displayName: string) =>
      changed(() => client.renameMcpServer(generation, serverId, displayName)),
    approve: (generation: string, serverId: string) =>
      changed(() => client.approveMcpConnection(generation, serverId)),
    captureSecret: (
      generation: string,
      serverId: string,
      slot: McpSecretSlot,
      secret: string,
    ) =>
      changed(() =>
        client.captureMcpSecret(generation, serverId, slot, secret),
      ),
    authorize: (generation: string, serverId: string) =>
      requested(() => client.authorizeMcpOAuth(generation, serverId)),
    cancelAuthorization: (operationId: string) =>
      requested(() => client.cancelMcpAuthorization(operationId)),
    setEnabled: (generation: string, serverId: string, enabled: boolean) =>
      changed(() => client.setMcpServerEnabled(generation, serverId, enabled)),
    setAllowedTools: (
      generation: string,
      serverId: string,
      toolNames: string[],
    ) =>
      changed(() => client.setMcpAllowedTools(generation, serverId, toolNames)),
    remove: (generation: string, serverId: string) =>
      changed(() => client.removeMcpServer(generation, serverId)),
    test: (generation: string, serverId: string) =>
      published(() => client.testMcpConnection(generation, serverId)),
    apply: (serverId?: string) =>
      published(() => client.applyMcpConfiguration(serverId)),
    refresh: () => published(() => client.refreshMcpCatalog()),
  };
}
