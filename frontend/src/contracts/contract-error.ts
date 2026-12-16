import { MetaWorkError } from "./metawork-error.ts";
export type RendererBridgeContractErrorCode =
  "identity_mismatch" | "revision_mismatch" | "invalid_response";

export class RendererBridgeContractError extends MetaWorkError {
  readonly code: RendererBridgeContractErrorCode;

  constructor(code: RendererBridgeContractErrorCode, diagnostic: string) {
    // Diagnostics can contain values from a failed wire decode.
    super(
      "RendererBridgeContractError",
      `Renderer Bridge contract failed: ${diagnostic}`,
      false,
    );
    this.name = "RendererBridgeContractError";
    this.code = code;
  }
}

/** Only raised while decoding content of an identified, requested Task. */
export class TaskDetailContractError extends RendererBridgeContractError {
  readonly taskId: string;
  readonly securityEpoch: string;
  readonly revision: string;

  constructor(
    taskId: string,
    securityEpoch: string,
    revision: string,
    diagnostic: string,
  ) {
    super("invalid_response", diagnostic);
    this.taskId = taskId;
    this.securityEpoch = securityEpoch;
    this.revision = revision;
  }
}
