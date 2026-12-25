import type { NativeSdkJson } from "@native-sdk/cli";

import { commands } from "../../contracts/commands.ts";
import {
  decodeWebPageEvent,
  decodeWebPageOutcome,
  type WebPageAction,
  type WebPageBounds,
  type WebPageEvent,
} from "../../contracts/web-page.ts";

/** Sends one Host command through the client's transport and timeout. */
type HostInvoke = (command: string, payload: NativeSdkJson) => Promise<unknown>;
/** Subscribes to the raw `metawork:web-page` event. */
type PageEvents = (consume: (value: unknown) => void) => () => void;

/**
 * The requests of the Host's `metawork.host.webPages` namespace, which
 * manage the pages the Task panel shows, and the event that reports them. A
 * page is named by the identity its tab gave it, on this connection only;
 * the view that shows it is the Host's. The client exposes them as
 * `client.webPages`.
 */
export class WebPageRequests {
  readonly #invoke: HostInvoke;
  readonly #generation: () => string | undefined;
  readonly #events: PageEvents;
  constructor(
    invoke: HostInvoke,
    generation: () => string | undefined,
    events: PageEvents,
  ) {
    this.#invoke = invoke;
    this.#generation = generation;
    this.#events = events;
  }
  async #send(command: string, request: Record<string, NativeSdkJson>) {
    const generation = this.#generation();
    if (!generation) throw new Error("Host connection is unavailable");
    return decodeWebPageOutcome(
      await this.#invoke(command, { generation, ...request }),
    );
  }
  /** Opens an address in a page, a new one or one the Host holds. */
  open(pageId: string, url: string, bounds: WebPageBounds) {
    return this.#send(commands.openWebPage, { pageId, url, bounds });
  }
  /** Shows the page at `bounds`, and no other; null hides it. */
  place(pageId: string, bounds: WebPageBounds | null) {
    return this.#send(commands.placeWebPage, { pageId, bounds });
  }
  act(pageId: string, action: WebPageAction) {
    return this.#send(commands.actOnWebPage, { pageId, action });
  }
  close(pageId: string) {
    return this.#send(commands.closeWebPage, { pageId });
  }
  /**
   * Each event of this connection's pages, decoded. One that fails to
   * decode goes to `reject` and the subscription stays open.
   */
  onEvent(
    consume: (event: WebPageEvent) => void,
    reject: (error: unknown) => void,
  ) {
    return this.#events((value) => {
      let event: WebPageEvent;
      try {
        event = decodeWebPageEvent(value);
      } catch (error) {
        reject(error);
        return;
      }
      if (event.generation === this.#generation()) consume(event);
    });
  }
}
