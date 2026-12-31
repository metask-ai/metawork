import type { NativeSdkJson } from "@native-sdk/cli";

import { commands } from "../../contracts/commands.ts";
import {
  decodeKnowledgeFileContent,
  decodeKnowledgeFiles,
  decodeKnowledgeMeasures,
  decodeKnowledgeSpaces,
  decodeKnowledgeStart,
} from "../../contracts/knowledge.ts";

/** Sends one Host command through the client's transport, waiting `atLeastMs`. */
type HostInvoke = (
  command: string,
  payload: NativeSdkJson,
  atLeastMs?: number,
) => Promise<unknown>;

/** Past the time the Host itself gives one read (knowledge_coordinator.zig). */
const readTimeoutMs = 45_000;

/**
 * The requests of the Host's `metawork.knowledge` namespace: what each one
 * sends and how its reply is decoded. The client exposes them as
 * `client.knowledge`; a feature takes them as
 * `Pick<BridgeClient, "knowledge">`.
 */
export class KnowledgeRequests {
  readonly #invoke: HostInvoke;
  #reads = 0;
  constructor(invoke: HostInvoke) {
    this.#invoke = invoke;
  }
  /** Starts using knowledge spaces with the account the user was shown. */
  async start(accountId: string) {
    return decodeKnowledgeStart(
      await this.#invoke(commands.knowledgeStart, { accountId }),
    );
  }
  /**
   * Every read names the account whose page asks: the Host answers no other.
   * `fresh` asks past what the service remembers of its last answer.
   */
  listSpaces(generation: string, accountId: string, fresh: boolean) {
    return this.#read(
      commands.knowledgeListSpaces,
      { generation, accountId, fresh },
      decodeKnowledgeSpaces,
    );
  }
  /** The figures of the spaces last listed. */
  readMeasures(generation: string, accountId: string) {
    return this.#read(
      commands.knowledgeReadMeasures,
      { generation, accountId },
      decodeKnowledgeMeasures,
    );
  }
  listFiles(generation: string, accountId: string, spaceId: string) {
    return this.#read(
      commands.knowledgeListFiles,
      { generation, accountId, spaceId },
      decodeKnowledgeFiles,
    );
  }
  /** What can be read of one file, by the name the list gave it. */
  readFile(
    generation: string,
    accountId: string,
    spaceId: string,
    name: string,
  ) {
    return this.#read(
      commands.knowledgeReadFile,
      { generation, accountId, spaceId, name },
      decodeKnowledgeFileContent,
    );
  }
  async #read<T extends { requestId: string }>(
    command: string,
    payload: Record<string, NativeSdkJson>,
    decode: (value: unknown) => T,
  ) {
    const requestId = String(++this.#reads);
    const result = decode(
      await this.#invoke(command, { ...payload, requestId }, readTimeoutMs),
    );
    if (result.requestId !== requestId)
      throw new Error("Host answered another knowledge read");
    return result;
  }
}
