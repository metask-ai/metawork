import { useRef, type RefObject } from "react";
import { Button } from "../../components/ui/button.tsx";
import { Dialog } from "../../components/ui/dialog.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { accountReasonMessageId } from "../../i18n/account-error.ts";
import { useI18n, type MessageId } from "../../i18n/context.ts";
import { desktopPlatform } from "../../platform/keyboard.ts";
import type {
  ModelSetupReason,
  ModelSetupAction,
  ModelSetupNotice as Notice,
  SignInBanner,
} from "../../stores/model-setup.ts";
import type { ModelSetup } from "./hooks.ts";

const actionLabels: Record<ModelSetupAction, MessageId> = {
  start: "model_setup.start",
  login: "account.login",
  cancel: "model_setup.cancel_login",
  models: "settings.models",
  choose_model: "account.choose_model",
  refresh: "model_setup.retry",
  schedules: "model_setup.view_schedules",
  confirm: "account.retry_now",
};

const reasonMessages: Record<ModelSetupReason, MessageId> = {
  persistence: "model_setup.custom_models_unavailable",
  preparing: "model_setup.preparing",
  execution_unavailable: "model_setup.execution_unavailable",
  checking: "account.checking.title",
  unconfirmed: "model_setup.unconfirmed",
  authorizing: "model_setup.authorizing",
  loading: "model_setup.loading",
  recovering: "model_setup.recovering",
  unreachable: "model_setup.unreachable",
  sign_in: "model_setup.sign_in",
  no_models: "model_setup.no_models",
  account_suspended: "model_setup.account_suspended",
  catalog_failed: "model_setup.catalog_failed",
  model_unavailable: "model_setup.model_unavailable",
  model_locked: "model_setup.model_locked",
  choose: "model_setup.choose",
  provider_unavailable: "model_setup.provider_unavailable",
  required: "model_setup.required",
  schedule_unavailable: "model_setup.schedule_unavailable",
  schedule_failed: "model_setup.schedule_failed",
  schedule_unknown: "model_setup.schedule_unknown",
  resources_unavailable: "model_setup.resources_unavailable",
  custom_models_unavailable: "model_setup.custom_models_unavailable",
};

export function modelSetupMessage(notice: Notice): MessageId {
  return reasonMessages[notice.reason];
}

export function ModelSetupNotice({
  notice,
  disabled,
  onAction,
  onChooseSetup,
}: {
  notice: Notice;
  disabled: boolean;
  onAction: (action: ModelSetupAction) => void;
  onChooseSetup?: () => void;
}) {
  const { t } = useI18n();
  return (
    <div className="composer-model-notice" role="status">
      <span>{t(modelSetupMessage(notice))}</span>
      {notice.action && (
        <Button
          type="button"
          variant="ghost"
          size="sm"
          disabled={disabled}
          onClick={() => onAction(notice.action!)}
        >
          {t(actionLabels[notice.action])}
        </Button>
      )}
      {onChooseSetup && (
        <Button
          type="button"
          variant="ghost"
          size="sm"
          disabled={disabled}
          onClick={onChooseSetup}
        >
          {t("model_setup.other_options")}
        </Button>
      )}
    </div>
  );
}

/**
 * The sign-in notice under the input: the person is signing in, or the
 * account is signed out and, when the Host says, why the last sign-in did
 * not go through. It is not a live region: the account reads out a failed
 * sign-in once (features/account/hooks.ts).
 */
function SignInNotice({
  banner,
  disabled,
  onAction,
  onChooseSetup,
  onDismiss,
}: {
  banner: SignInBanner;
  disabled: boolean;
  onAction: (action: ModelSetupAction) => void;
  onChooseSetup?: () => void;
  onDismiss: (attemptId: string) => void;
}) {
  const { t } = useI18n();
  if (banner.kind === "authorizing")
    return (
      <div className="composer-model-notice composer-sign-in-notice">
        <Icon name="account" />
        <span>{t("model_setup.authorizing")}</span>
        {banner.cancel && (
          <Button
            type="button"
            variant="ghost"
            size="sm"
            disabled={disabled}
            onClick={() => onAction("cancel")}
          >
            {t("model_setup.cancel_login")}
          </Button>
        )}
      </div>
    );
  const { failure, dismissible } = banner;
  const reason = failure?.code
    ? accountReasonMessageId(failure.code, desktopPlatform())
    : null;
  return (
    <div className="composer-model-notice composer-sign-in-notice">
      <Icon name="account" />
      <span>
        {failure?.own && (
          <strong className="composer-sign-in-title">
            {t("account.sign_in_incomplete")}
          </strong>
        )}
        {reason ? t(reason) : failure?.own ? null : t("model_setup.sign_in")}
      </span>
      <Button
        type="button"
        variant="ghost"
        size="sm"
        disabled={disabled}
        onClick={() => onAction("login")}
      >
        {t("account.login")}
      </Button>
      {onChooseSetup && (
        <Button
          type="button"
          variant="ghost"
          size="sm"
          disabled={disabled}
          onClick={onChooseSetup}
        >
          {t("model_setup.other_options")}
        </Button>
      )}
      {dismissible && (
        <Button
          type="button"
          variant="ghost"
          size="sm"
          className="composer-sign-in-dismiss"
          aria-label={t("feedback.dismiss")}
          title={t("feedback.dismiss")}
          onClick={() => onDismiss(dismissible)}
        >
          <Icon name="close" />
        </Button>
      )}
    </div>
  );
}

/**
 * The model setup's notices under the input: the sign-in notice in place
 * of the sign-in and authorizing ones, then the others.
 */
export function ModelSetupNotices({
  setup,
  onAction,
}: {
  setup: ModelSetup;
  onAction: (action: ModelSetupAction) => void;
}) {
  const banner = setup.signInBanner;
  const signIn =
    setup.notice?.reason === "sign_in" ||
    setup.notice?.reason === "authorizing";
  return (
    <>
      {banner && (
        <SignInNotice
          banner={banner}
          disabled={setup.noticeDisabled}
          onAction={onAction}
          onChooseSetup={
            banner.kind === "signed_out" && setup.customProvidersAvailable
              ? setup.openSetup
              : undefined
          }
          onDismiss={setup.dismissSignInBanner}
        />
      )}
      {setup.notice && !signIn && (
        <ModelSetupNotice
          notice={setup.notice}
          disabled={setup.noticeDisabled}
          onAction={onAction}
          onChooseSetup={
            setup.notice.action === "login" && setup.customProvidersAvailable
              ? setup.openSetup
              : undefined
          }
        />
      )}
      {setup.customModelsNotice && (
        <ModelSetupNotice
          notice={setup.customModelsNotice}
          disabled={setup.customModelsNoticeDisabled}
          onAction={onAction}
        />
      )}
    </>
  );
}

export function ModelSetupDialog({
  open,
  customProvidersAvailable,
  returnFocus,
  disabled,
  onClose,
  onLogin,
  onConfigure,
}: {
  open: boolean;
  customProvidersAvailable: boolean;
  returnFocus: RefObject<HTMLElement | null>;
  disabled: boolean;
  onClose: () => void;
  onLogin: () => void;
  onConfigure: () => void;
}) {
  const { t } = useI18n();
  const loginButton = useRef<HTMLButtonElement>(null);
  return (
    <Dialog.Root
      open={open}
      onOpenChange={(next) => {
        if (!next) onClose();
      }}
    >
      <Dialog.Portal>
        <Dialog.Backdrop />
        <Dialog.Popup
          className="model-setup-dialog"
          initialFocus={loginButton}
          finalFocus={returnFocus}
        >
          <Dialog.Close
            className="model-setup-close"
            aria-label={t("common.close")}
          >
            <Icon name="close" />
          </Dialog.Close>
          <Dialog.Title>{t("model_setup.title")}</Dialog.Title>
          <Dialog.Description>
            {t(
              customProvidersAvailable
                ? "model_setup.body"
                : "model_setup.body_metask",
            )}
          </Dialog.Description>
          <div className="model-setup-actions">
            <Button
              ref={loginButton}
              type="button"
              size="lg"
              disabled={disabled}
              onClick={onLogin}
            >
              {t("account.login")}
            </Button>
            {customProvidersAvailable && (
              <Button
                type="button"
                variant="secondary"
                size="lg"
                disabled={disabled}
                onClick={onConfigure}
              >
                {t("model_setup.configure")}
              </Button>
            )}
            <Button type="button" variant="ghost" size="md" onClick={onClose}>
              {t("model_setup.skip")}
            </Button>
          </div>
        </Dialog.Popup>
      </Dialog.Portal>
    </Dialog.Root>
  );
}
