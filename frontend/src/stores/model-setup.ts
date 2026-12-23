import type {
  AccountErrorCode,
  AccountView,
  ModelsView,
  NewTaskAdmissionView,
  ModelRef,
} from "../contracts/contracts.ts";
import { accountUnconfirmed } from "./account-identity.ts";

export function supportsCustomProviders(capabilities: {
  management: boolean;
  secretCapture: boolean;
  modelTest: boolean;
}) {
  return (
    capabilities.management &&
    capabilities.secretCapture &&
    capabilities.modelTest
  );
}

export type ModelSetupAction =
  | "start"
  | "login"
  | "cancel"
  | "models"
  | "choose_model"
  | "refresh"
  | "schedules"
  | "confirm";
export type ModelSetupReason =
  | "persistence"
  | "preparing"
  | "execution_unavailable"
  | "checking"
  | "unconfirmed"
  | "authorizing"
  | "loading"
  | "recovering"
  | "unreachable"
  | "sign_in"
  | "no_models"
  | "account_suspended"
  | "catalog_failed"
  | "model_unavailable"
  | "model_locked"
  | "choose"
  | "provider_unavailable"
  | "schedule_unavailable"
  | "schedule_failed"
  | "schedule_unknown"
  | "resources_unavailable"
  | "custom_models_unavailable"
  | "required";
export type ModelSetupNotice = {
  reason: ModelSetupReason;
  action: ModelSetupAction | null;
};

/**
 * A note that never holds a choice back: while the Models store cannot be
 * trusted, Custom models wait for the next start and every other source
 * works on.
 */
export function customModelsUnavailableNotice(
  models: ModelsView,
): ModelSetupNotice | null {
  return models.persistenceHealth === "read_failed" ||
    models.persistenceHealth === "outcome_unknown"
    ? { reason: "custom_models_unavailable", action: "models" }
    : null;
}

/** Why Metask's connection holds this model back; other sources ignore it. */
export function metaskAdmission(
  admission: NewTaskAdmissionView,
  model: ModelRef | null | undefined,
): "recovering" | "unreachable" | null {
  return model?.sourceId === "metask" && admission.metask !== "none"
    ? admission.metask
    : null;
}

// Presentation only. Task admission and source-qualified selection stay with
// their existing owners; discovering another source never selects it.
export function modelSetupNotice({
  account,
  models,
  admission,
  selected,
  valid,
  locked = false,
  hasReadyModels,
  customProvidersAvailable,
  schedulesAvailable,
}: {
  account: AccountView;
  models: ModelsView;
  admission: NewTaskAdmissionView;
  selected: ModelRef | null;
  valid: boolean;
  /** The selected model is in the catalog, above the account's VIP level. */
  locked?: boolean;
  hasReadyModels: boolean;
  customProvidersAvailable: boolean;
  schedulesAvailable: boolean;
}): ModelSetupNotice | null {
  if (valid) {
    const reason = metaskAdmission(admission, selected);
    return reason && { reason, action: null };
  }
  // Only a Custom Provider stands on the Models store.
  if (
    models.persistenceHealth !== "ready" &&
    selected &&
    selected.sourceId !== "metask"
  )
    return { reason: "persistence", action: "models" };
  if (admission.reason === "shutting_down")
    return { reason: "preparing", action: null };

  const metask = models.providers.find((provider) => provider.id === "metask");
  const needsMetask =
    selected?.sourceId === "metask" ||
    (!selected && !hasReadyModels && models.customProviders.length === 0);
  if (needsMetask && accountUnconfirmed(account))
    return { reason: "unconfirmed", action: "confirm" };
  if (needsMetask && account.state === "checking")
    return { reason: "checking", action: null };
  if (needsMetask && account.state === "authorizing")
    return {
      reason: "authorizing",
      action: account.actions.cancel ? "cancel" : null,
    };
  if (
    models.availability === "loading" ||
    models.operation === "refreshing_catalog" ||
    (needsMetask && metask?.catalogState === "loading")
  )
    return { reason: "loading", action: null };
  if (needsMetask && account.state === "signed_out") {
    if (account.errorCode !== "none" && account.errorCode !== "user_cancelled")
      return {
        reason: "sign_in",
        action: "login",
      };
    if (selected) return { reason: "sign_in", action: "login" };
  }
  if (needsMetask && account.state === "authenticated") {
    if (metask?.errorCode === "no_models")
      return { reason: "no_models", action: "refresh" };
    // Asking again changes nothing: the Metask website says why.
    if (metask?.errorCode === "account_suspended")
      return { reason: "account_suspended", action: null };
    if (
      metask?.catalogState === "failed" ||
      metask?.catalogState === "unavailable"
    )
      return { reason: "catalog_failed", action: "refresh" };
    if (metask?.catalogState === "needs_authentication")
      return { reason: "execution_unavailable", action: "models" };
  }
  if (selected) {
    const customProvider = models.customProviders.find(
      (provider) => provider.id === selected.sourceId,
    );
    if (
      customProvider &&
      (!customProvider.enabled || customProvider.credentialStatus !== "ready")
    )
      return {
        reason: "provider_unavailable",
        action: customProvidersAvailable ? "models" : null,
      };
    return {
      reason: locked ? "model_locked" : "model_unavailable",
      action: hasReadyModels ? "choose_model" : "models",
    };
  }
  if (hasReadyModels)
    return {
      reason: "choose",
      action: hasReadyModels ? "choose_model" : "models",
    };
  if (models.customProviders.length > 0)
    return {
      reason: "provider_unavailable",
      action: customProvidersAvailable ? "models" : null,
    };
  if (account.state === "authenticated")
    return { reason: "no_models", action: "refresh" };
  return { reason: "required", action: "start" };
}

/**
 * Why the account is signed out, as the Host says it: the person's own
 * sign-in that failed (the attempt its receipt named), or a sign-in the Host
 * ended on its own (an expired login, a saved one it could not read). A
 * background renewal that failed while signed in never shows here: the Host
 * records no attempt for it and keeps the account signed in. Null when
 * signed out for no reason, after a cancelled sign-in, or after a sign-out
 * whose own result is the Account settings' to show.
 */
export type SignInFailure = {
  /** The person's own sign-in, by the attempt the Host recorded for it. */
  own: boolean;
  /** Why, as the Host's code; null when the Host gave none. */
  code: AccountErrorCode | null;
  /** The attempt the person's own sign-in was; null for the Host's. */
  attemptId: string | null;
};

function signInReasonCode(code: AccountErrorCode): AccountErrorCode | null {
  if (
    code === "none" ||
    code === "user_cancelled" ||
    code === "credential_store_delete_failed" ||
    code === "credential_store_delete_locked" ||
    code === "credential_store_delete_denied"
  )
    return null;
  return code;
}

export function signInFailure(account: AccountView): SignInFailure | null {
  if (account.state !== "signed_out") return null;
  const attempt = account.attempt;
  if (attempt?.action === "begin_login" && attempt.outcome === "failed")
    return {
      own: true,
      code: signInReasonCode(attempt.errorCode),
      attemptId: attempt.id,
    };
  const code = signInReasonCode(account.errorCode);
  return code === null ? null : { own: false, code, attemptId: null };
}

/**
 * The sign-in notice in the notice area under the input. It takes the place
 * of the model setup's own sign-in and authorizing notices while a Metask
 * model needs the account, and then says why the last sign-in did not go
 * through. With no Metask model needed (the person uses a model of their
 * own), it shows only after the person's own sign-in failed, and the person
 * can dismiss it: `dismissible` names that attempt, and a dismissed one
 * (`dismissedAttempt`, held by the Renderer session) shows nothing more.
 */
export type SignInBanner =
  | { kind: "authorizing"; cancel: boolean }
  | {
      kind: "signed_out";
      failure: SignInFailure | null;
      dismissible: string | null;
    };

export function signInBanner(
  account: AccountView,
  notice: ModelSetupNotice | null,
  dismissedAttempt: string | null,
): SignInBanner | null {
  if (notice?.reason === "authorizing")
    return { kind: "authorizing", cancel: notice.action === "cancel" };
  const failure = signInFailure(account);
  if (notice?.reason === "sign_in")
    return { kind: "signed_out", failure, dismissible: null };
  if (failure?.own && failure.attemptId !== dismissedAttempt)
    return { kind: "signed_out", failure, dismissible: failure.attemptId };
  return null;
}
