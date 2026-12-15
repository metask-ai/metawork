import type { NativeSdkJson } from "@native-sdk/cli";

import {
  decodeUpdateStatus,
  type UpdateStatus,
} from "../../contracts/update-status.ts";

/** Sends one SDK request through the client's transport and timeout. */
type SdkInvoke = (command: string, payload: NativeSdkJson) => Promise<unknown>;
/** Subscribes to the SDK's raw `updates:status` event. */
type StatusEvents = (consume: (text: unknown) => void) => () => void;
/**
 * The subscription to that event on the Native bridge, or null where the
 * page has none (a browser preview, a test without one).
 */
type StatusSource = () => StatusEvents | null;

/**
 * The Native SDK updater's requests (`native-sdk.updates.*`), which the SDK
 * answers itself: the built-in bridge policy lists exactly these five. A
 * refused request rejects with the updater's reason (`busy`, `not_ready`,
 * `restart_failed`, ...). Everything that happens after an accepted request
 * arrives as a status record. The client exposes them as `client.updates`;
 * a feature takes them as `Pick<BridgeClient, "updates">`.
 */
export class UpdateRequests {
  readonly #invoke: SdkInvoke;
  readonly #source: StatusSource;
  constructor(invoke: SdkInvoke, source: StatusSource) {
    this.#invoke = invoke;
    this.#source = source;
  }
  /**
   * Whether a Native bridge carries the updater here. Without one the page
   * neither subscribes nor reads a status: it has no updater to show.
   */
  available() {
    return this.#source() !== null;
  }
  async status(): Promise<UpdateStatus> {
    return decodeUpdateStatus(
      await this.#invoke("native-sdk.updates.status", {}),
    );
  }
  async check() {
    await this.#invoke("native-sdk.updates.check", {});
  }
  async download() {
    await this.#invoke("native-sdk.updates.download", {});
  }
  async cancel() {
    await this.#invoke("native-sdk.updates.cancel", {});
  }
  /** The app quits after the SDK accepts; a protected macOS install asks for approval first. */
  async restart() {
    await this.#invoke("native-sdk.updates.restart", {});
  }
  /**
   * Each status record the SDK posts, decoded. A record that fails to
   * decode goes to `reject` and the subscription stays open.
   */
  onStatus(
    consume: (status: UpdateStatus) => void,
    reject: (error: unknown) => void,
  ) {
    const events = this.#source();
    if (events === null) return () => {};
    return events((text) => {
      let status: UpdateStatus;
      try {
        status = decodeUpdateStatus(text);
      } catch (error) {
        reject(error);
        return;
      }
      consume(status);
    });
  }
}
