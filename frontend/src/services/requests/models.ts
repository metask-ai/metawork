import type { NativeSdkJson } from "@native-sdk/cli";

import { commands } from "../../contracts/commands.ts";
import type {
  ModelMetadata,
  Protocol,
  ReasoningEffort,
} from "../../contracts/contracts.ts";
import {
  decodeExecutionCommandResult,
  decodeProviderCreateResult,
  decodeReasoningEffortResult,
} from "../../contracts/decode-contracts.ts";
import {
  decodeModelLoad,
  decodeModelRatios,
  type ModelMenuRead,
} from "../../contracts/model-menu.ts";

/** Sends one Host command through the client's transport and timeout. */
type HostInvoke = (command: string, payload: NativeSdkJson) => Promise<unknown>;

/**
 * The requests of the Host's `metawork.models` namespace: what each
 * one sends and how its reply is decoded, named after its command; those of
 * the `customProviders`, `builtinProviders` and `customModels` namespaces
 * within it keep the namespace in their name. The client exposes them as
 * `client.models`; a feature takes them as `Pick<BridgeClient, "models">`.
 */
export class ModelRequests {
  readonly #invoke: HostInvoke;
  #menuReads = 0;
  constructor(invoke: HostInvoke) {
    this.#invoke = invoke;
  }
  async refreshCatalog() {
    return decodeExecutionCommandResult(
      await this.#invoke(commands.modelsRefreshCatalog, {}),
    );
  }
  /**
   * How busy the Metask models are now, asked on the connection of
   * `generation`; the Host keeps no answer.
   */
  readLoad(generation: string) {
    return this.#readMenu(commands.modelsReadLoad, generation, decodeModelLoad);
  }
  /** How fast the Metask models use up quota now, asked like the load. */
  readRatios(generation: string) {
    return this.#readMenu(
      commands.modelsReadRatios,
      generation,
      decodeModelRatios,
    );
  }
  async #readMenu<T>(
    command: string,
    generation: string,
    decode: (value: unknown) => ModelMenuRead<T>,
  ) {
    const requestId = String(++this.#menuReads);
    const result = decode(
      await this.#invoke(command, { generation, requestId }),
    );
    if (result.requestId !== requestId)
      throw new Error("Host answered another model menu read");
    return result;
  }
  async setReasoningEffort(
    modelRef: { sourceId: string; modelId: string },
    reasoningEffort: ReasoningEffort,
  ) {
    return decodeReasoningEffortResult(
      await this.#invoke(commands.modelsSetReasoningEffort, {
        modelRef,
        reasoningEffort,
      }),
    );
  }
  async resetStore(expectedRevision: string) {
    return decodeExecutionCommandResult(
      await this.#invoke(commands.modelsResetStore, { expectedRevision }),
    );
  }
  async createCustomProvider(input: {
    displayName: string;
    protocol: Protocol;
    normalizedBaseUrl: string;
    apiKey: string;
    model?: { id: string; displayName?: string; metadata?: ModelMetadata };
  }) {
    return decodeProviderCreateResult(
      await this.#invoke(commands.customProviderCreate, {
        displayName: input.displayName,
        protocol: input.protocol,
        normalizedBaseUrl: input.normalizedBaseUrl,
        apiKey: input.apiKey,
        ...(input.model ? { model: input.model } : {}),
      }),
    );
  }
  async createBuiltinProvider(input: {
    providerId: string;
    baseUrl: string;
    apiKey: string;
    model?: { id: string; displayName?: string; metadata?: ModelMetadata };
  }) {
    return decodeProviderCreateResult(
      await this.#invoke(commands.builtinProviderCreate, input),
    );
  }
  async updateBuiltinProviderBaseUrl(input: {
    providerId: string;
    expectedProviderRevision: string;
    baseUrl: string;
  }) {
    return decodeExecutionCommandResult(
      await this.#invoke(commands.builtinProviderUpdateBaseUrl, input),
    );
  }
  async updateCustomProvider(input: {
    providerId: string;
    expectedProviderRevision: string;
    displayName: string;
    protocol: Protocol;
    normalizedBaseUrl: string;
  }) {
    return decodeExecutionCommandResult(
      await this.#invoke(commands.customProviderUpdate, input),
    );
  }
  async replaceCustomProviderCredential(
    providerId: string,
    expectedProviderRevision: string,
    apiKey: string,
  ) {
    return decodeExecutionCommandResult(
      await this.#invoke(commands.customProviderReplaceCredential, {
        providerId,
        expectedProviderRevision,
        apiKey,
      }),
    );
  }
  async removeCustomProvider(
    providerId: string,
    expectedProviderRevision: string,
  ) {
    return decodeExecutionCommandResult(
      await this.#invoke(commands.customProviderRemove, {
        providerId,
        expectedProviderRevision,
      }),
    );
  }
  async testCustomModel(
    sourceId: string,
    expectedProviderRevision: string,
    modelId: string,
    expectedSourceGeneration: string,
    expectedCatalogGeneration: string,
  ) {
    return decodeExecutionCommandResult(
      await this.#invoke(commands.customModelTest, {
        model: { sourceId, modelId },
        expectedProviderRevision,
        expectedSourceGeneration,
        expectedCatalogGeneration,
      }),
    );
  }
  async addCustomModel(input: {
    providerId: string;
    expectedProviderRevision: string;
    expectedCatalogGeneration: string;
    model: {
      id: string;
      displayName?: string;
      metadata?: ModelMetadata;
    };
  }) {
    return decodeExecutionCommandResult(
      await this.#invoke(commands.customModelAdd, input),
    );
  }
  async replaceCustomModel(input: {
    selection: {
      sourceId: string;
      modelId: string;
    };
    expectedProviderRevision: string;
    expectedCatalogGeneration: string;
    replacement: {
      id: string;
      displayName?: string;
      metadata?: ModelMetadata;
    };
  }) {
    return decodeExecutionCommandResult(
      await this.#invoke(commands.customModelReplace, input),
    );
  }
  async removeCustomModel(input: {
    selection: {
      sourceId: string;
      modelId: string;
    };
    expectedProviderRevision: string;
    expectedCatalogGeneration: string;
  }) {
    return decodeExecutionCommandResult(
      await this.#invoke(commands.customModelRemove, input),
    );
  }
}
