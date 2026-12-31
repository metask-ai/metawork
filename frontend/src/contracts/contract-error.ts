import { MetaWorkError, type OwnedErrorName } from "./metawork-error.ts";
export type RendererBridgeContractErrorCode =
  "identity_mismatch" | "revision_mismatch" | "invalid_response";

export class RendererBridgeContractError extends MetaWorkError {
  readonly code: RendererBridgeContractErrorCode;

  constructor(
    code: RendererBridgeContractErrorCode,
    diagnostic: string,
    // A diagnostic can be the Host's own words, so a log has none of it but
    // where a subclass is only ever given what it may say.
    logged: { name: OwnedErrorName; message: boolean } = {
      name: "RendererBridgeContractError",
      message: false,
    },
  ) {
    super(
      logged.name,
      `Renderer Bridge contract failed: ${diagnostic}`,
      logged.message,
    );
    this.name = "RendererBridgeContractError";
    this.code = code;
  }
}

/**
 * Only raised while decoding content of an identified, requested Task. Its
 * diagnostic is the decoder's (`wire-codec.ts`): a field and the rule it
 * breaks, never what the field held, so the log says which.
 */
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
    super("invalid_response", diagnostic, {
      name: "TaskDetailContractError",
      message: true,
    });
    this.taskId = taskId;
    this.securityEpoch = securityEpoch;
    this.revision = revision;
  }
}
