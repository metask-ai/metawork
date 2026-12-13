import { commands } from "../contracts/commands.ts";
import { MetaWorkError } from "../contracts/metawork-error.ts";

/**
 * A Host command the client gave up waiting for. The Host may still have
 * applied it: callers read the committed view again and never replay it.
 * Its own module, so a feature can tell it apart without importing the
 * client (R7); services/client.ts raises it and exports it too.
 */
export class BridgeCommandTimeoutError extends MetaWorkError {
  readonly command: string;
  readonly timeoutMs: number;
  constructor(command: string, timeoutMs: number) {
    super(
      "BridgeCommandTimeoutError",
      `Native Host command timed out after ${timeoutMs} ms: ${command}`,
      Object.values(commands).some((known) => known === command),
    );
    this.name = "BridgeCommandTimeoutError";
    this.command = command;
    this.timeoutMs = timeoutMs;
  }
}
