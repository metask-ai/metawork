import type { NativeSdkJson } from "@native-sdk/cli";

import { commands } from "../../contracts/commands.ts";
import type {
  McpHttpConnectionInput,
  McpHttpDraftHeader,
  McpSecretSlot,
  McpStdioConnectionInput,
} from "../../contracts/contracts.ts";
import {
  decodeMcpAuthorizationCancelResult,
  decodeMcpAuthorizationResult,
  decodeMcpConfigurationApplyResult,
  decodeMcpConnectionTestResult,
  decodeMcpCreateResult,
  decodeMcpHttpDraftAddResult,
  decodeMcpHttpDraftProbeResult,
  decodeMcpMutationResult,
  decodeMcpRefreshResult,
} from "../../contracts/decode-contracts.ts";

/**
 * Sends one Host command through the client's transport, with its command
 * timeout, or with none when `timeoutMs` is 0.
 */
type HostInvoke = (
  command: string,
  payload: NativeSdkJson,
  timeoutMs?: number,
) => Promise<unknown>;

/**
 * Commands that wait on something outside MetaWork's timing, a remote
 * server's answer or the person's native approval, carry no command
 * timeout.
 */
const untimed = 0;

/**
 * The requests of the Host's `metawork.mcp` namespace (D13): what each one
 * sends and how its reply is decoded, named after its command. The client
 * exposes them as `client.mcp`; a feature takes them as
 * `Pick<BridgeClient, "mcp">`.
 */
export class McpRequests {
  readonly #invoke: HostInvoke;
  constructor(invoke: HostInvoke) {
    this.#invoke = invoke;
  }
  async cancelInstallation(serverId: string, installationRevision: string) {
    return decodeMcpMutationResult(
      await this.#invoke(commands.mcpCancelInstallation, {
        serverId,
        installationRevision,
      }),
    );
  }
  async createStdioServer(
    expectedDesiredGeneration: string,
    input: McpStdioConnectionInput,
  ) {
    return decodeMcpCreateResult(
      await this.#invoke(commands.mcpCreateStdioServer, {
        expectedDesiredGeneration,
        ...input,
      }),
    );
  }
  async probeHttpDraft(
    expectedDesiredGeneration: string,
    displayName: string,
    endpoint: string,
  ) {
    return decodeMcpHttpDraftProbeResult(
      await this.#invoke(
        commands.mcpProbeHttpDraft,
        {
          expectedDesiredGeneration,
          displayName,
          endpoint,
        },
        untimed,
      ),
    );
  }
  async verifyAndAddHttpDraft(
    expectedDesiredGeneration: string,
    displayName: string,
    endpoint: string,
    headers: McpHttpDraftHeader[],
  ) {
    return decodeMcpHttpDraftAddResult(
      await this.#invoke(
        commands.mcpVerifyAndAddHttpDraft,
        { expectedDesiredGeneration, displayName, endpoint, headers },
        untimed,
      ),
    );
  }
  async createHttpServer(
    expectedDesiredGeneration: string,
    input: McpHttpConnectionInput,
  ) {
    return decodeMcpCreateResult(
      await this.#invoke(commands.mcpCreateHttpServer, {
        expectedDesiredGeneration,
        ...input,
      }),
    );
  }
  async updateStdioConnection(
    expectedDesiredGeneration: string,
    serverId: string,
    input: McpStdioConnectionInput,
  ) {
    return decodeMcpMutationResult(
      await this.#invoke(commands.mcpUpdateStdioConnection, {
        expectedDesiredGeneration,
        serverId,
        ...input,
      }),
    );
  }
  async updateHttpConnection(
    expectedDesiredGeneration: string,
    serverId: string,
    input: McpHttpConnectionInput,
  ) {
    return decodeMcpMutationResult(
      await this.#invoke(commands.mcpUpdateHttpConnection, {
        expectedDesiredGeneration,
        serverId,
        ...input,
      }),
    );
  }
  async renameServer(
    expectedDesiredGeneration: string,
    serverId: string,
    displayName: string,
  ) {
    return decodeMcpMutationResult(
      await this.#invoke(commands.mcpRenameServer, {
        expectedDesiredGeneration,
        serverId,
        displayName,
      }),
    );
  }
  async setServerEnabled(
    expectedDesiredGeneration: string,
    serverId: string,
    enabled: boolean,
  ) {
    return decodeMcpMutationResult(
      await this.#invoke(commands.mcpSetServerEnabled, {
        expectedDesiredGeneration,
        serverId,
        enabled,
      }),
    );
  }
  async approveConnection(expectedDesiredGeneration: string, serverId: string) {
    return decodeMcpMutationResult(
      await this.#invoke(
        commands.mcpApproveConnection,
        {
          expectedDesiredGeneration,
          serverId,
        },
        untimed,
      ),
    );
  }
  async captureSecret(
    expectedDesiredGeneration: string,
    serverId: string,
    slot: McpSecretSlot,
    secret: string,
  ) {
    return decodeMcpMutationResult(
      await this.#invoke(commands.mcpCaptureSecret, {
        expectedDesiredGeneration,
        serverId,
        slot,
        secret,
      }),
    );
  }
  async authorizeOAuth(expectedDesiredGeneration: string, serverId: string) {
    return decodeMcpAuthorizationResult(
      await this.#invoke(commands.mcpAuthorizeOAuth, {
        expectedDesiredGeneration,
        serverId,
      }),
    );
  }
  async cancelAuthorization(operationId: string) {
    return decodeMcpAuthorizationCancelResult(
      await this.#invoke(commands.mcpCancelAuthorization, { operationId }),
    );
  }
  async setAllowedTools(
    expectedDesiredGeneration: string,
    serverId: string,
    toolNames: string[],
  ) {
    return decodeMcpMutationResult(
      await this.#invoke(commands.mcpSetAllowedTools, {
        expectedDesiredGeneration,
        serverId,
        toolNames,
      }),
    );
  }
  async removeServer(expectedDesiredGeneration: string, serverId: string) {
    return decodeMcpMutationResult(
      await this.#invoke(commands.mcpRemoveServer, {
        expectedDesiredGeneration,
        serverId,
      }),
    );
  }
  async refreshCatalog() {
    return decodeMcpRefreshResult(
      await this.#invoke(commands.mcpRefreshCatalog, {}),
    );
  }
  async applyConfiguration(serverId?: string) {
    return decodeMcpConfigurationApplyResult(
      await this.#invoke(
        commands.mcpApplyConfiguration,
        serverId === undefined ? {} : { serverId },
      ),
    );
  }
  async testConnection(expectedDesiredGeneration: string, serverId: string) {
    return decodeMcpConnectionTestResult(
      await this.#invoke(commands.mcpTestConnection, {
        expectedDesiredGeneration,
        serverId,
      }),
    );
  }
}
