import type { NativeSdkJson } from "@native-sdk/cli";

import { commands } from "../../contracts/commands.ts";
import {
  decodeKnowledgeChange,
  decodeKnowledgeFileContent,
  decodeKnowledgeFiles,
  decodeKnowledgeMeasures,
  decodeKnowledgePicked,
  decodeKnowledgeSpaces,
  decodeKnowledgeStart,
  decodeKnowledgeUpload,
} from "../../contracts/knowledge.ts";

/** Sends one Host command through the client's transport, waiting `atLeastMs`. */
type HostInvoke = (
  command: string,
  payload: NativeSdkJson,
  atLeastMs?: number,
) => Promise<unknown>;

/** Whose page asks, and on which connection. */
export type KnowledgePageKey = { generation: string; accountId: string };
export type SpaceDraft = { name: string; description: string };

/** Past the time the Host itself gives one read (knowledge_coordinator.zig). */
const readTimeoutMs = 45_000;
/** And past the time it gives one change. */
const changeTimeoutMs = 95_000;

/**
 * The requests of the Host's `metawork.knowledge` namespace: what each one
 * sends and how its reply is decoded. The client exposes them as
 * `client.knowledge`; a feature takes them as
 * `Pick<BridgeClient, "knowledge">`.
 */
export class KnowledgeRequests {
  readonly #invoke: HostInvoke;
  readonly #invokeUntimed: HostInvoke;
  #reads = 0;
  constructor(invoke: HostInvoke, invokeUntimed: HostInvoke) {
    this.#invoke = invoke;
    this.#invokeUntimed = invokeUntimed;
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
  create(page: KnowledgePageKey, draft: SpaceDraft) {
    return this.#change(commands.knowledgeCreate, { ...page, ...draft });
  }
  edit(page: KnowledgePageKey, spaceId: string, draft: SpaceDraft) {
    return this.#change(commands.knowledgeEdit, { ...page, spaceId, ...draft });
  }
  /**
   * Deletes an own space the user confirmed by its number, or leaves a shared
   * one. For an own space without a number the answer is what to confirm.
   */
  remove(page: KnowledgePageKey, spaceId: string, confirmation: string | null) {
    const payload = { ...page, spaceId, confirmation };
    return this.#change(commands.knowledgeRemove, payload);
  }
  /** Takes a file, or a folder with all it holds, out of an own space. */
  removeMaterial(
    page: KnowledgePageKey,
    spaceId: string,
    path: string,
    folder: boolean,
  ) {
    const payload = { ...page, spaceId, path, folder };
    return this.#change(commands.knowledgeRemoveMaterial, payload);
  }
  #change(command: string, payload: Record<string, NativeSdkJson>) {
    return this.#read(command, payload, decodeKnowledgeChange, changeTimeoutMs);
  }
  /**
   * Takes the `dropped` paths, or without any opens the system's dialog;
   * nothing chosen is an empty answer. `more` adds to what was picked before.
   */
  pickMaterials(
    page: KnowledgePageKey,
    folder: boolean,
    dropped: string[],
    more: boolean,
  ) {
    return this.#read(
      commands.knowledgePickMaterials,
      { ...page, folder, dropped, more },
      decodeKnowledgePicked,
      null,
    );
  }
  /** Adds picked files, by their ids, and web links to an own space. */
  beginUpload(
    page: KnowledgePageKey,
    spaceId: string,
    picks: string[],
    links: string[],
  ) {
    return this.#read(
      commands.knowledgeBeginUpload,
      { ...page, spaceId, picks, links },
      decodeKnowledgeUpload,
    );
  }
  /** The latest upload, which the Host itself knows. */
  readUpload(page: KnowledgePageKey) {
    return this.#read(
      commands.knowledgeReadUpload,
      page,
      decodeKnowledgeUpload,
    );
  }
  stopUpload(page: KnowledgePageKey) {
    return this.#read(
      commands.knowledgeStopUpload,
      page,
      decodeKnowledgeUpload,
    );
  }
  /** `timeoutMs` is null for an answer the user takes their time for. */
  async #read<T extends { requestId: string }>(
    command: string,
    payload: Record<string, NativeSdkJson>,
    decode: (value: unknown) => T,
    timeoutMs: number | null = readTimeoutMs,
  ) {
    const requestId = String(++this.#reads);
    const request = { ...payload, requestId };
    const result = decode(
      await (timeoutMs === null
        ? this.#invokeUntimed(command, request)
        : this.#invoke(command, request, timeoutMs)),
    );
    if (result.requestId !== requestId)
      throw new Error("Host answered another knowledge read");
    return result;
  }
}
