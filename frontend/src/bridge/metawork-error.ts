export type OwnedErrorName =
  | "AttachmentCleanupError"
  | "BridgeCommandTimeoutError"
  | "PreviewCapacityError"
  | "PreviewImageSecurityError"
  | "RendererBridgeContractError"
  | "WorkbenchScopeSupersededError";

export abstract class MetaWorkError extends Error {
  readonly #logName: OwnedErrorName;
  readonly #logMessage: string | null;

  protected constructor(
    name: OwnedErrorName,
    message: string,
    publicMessage: boolean,
  ) {
    super(message);
    this.#logName = name;
    // Capture only the audited constructor input. Error.message is writable.
    this.#logMessage = publicMessage ? message : null;
  }

  static diagnostic(value: unknown) {
    if (!(value instanceof MetaWorkError) || !(#logName in value)) return null;
    return { name: value.#logName, message: value.#logMessage };
  }
}
