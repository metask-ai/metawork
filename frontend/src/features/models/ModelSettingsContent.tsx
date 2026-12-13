import type { ModelsView } from "../../contracts/contracts.ts";
import type { MarkdownWebLink } from "../../components/ai/Markdown.tsx";
import { ConfirmationNotice } from "../../components/ConfirmationNotice.tsx";
import { useI18n } from "../../i18n/context.ts";
import { isStaleHostCommand } from "../../services/react/settled-value.ts";
import { supportsCustomProviders } from "../../stores/model-setup.ts";
import {
  CustomModelsSettings,
  type CustomModelActions,
} from "./CustomModelsSettings.tsx";

/**
 * The Settings page's Models section, under its heading: the reset of a
 * stored configuration that needs recovery, the note that old credentials
 * were kept, and the user-added models.
 */
export function ModelSettingsContent({
  models,
  modelContext,
  webLink,
  customProviderCapabilities,
  disabled,
  executionDisabled,
  onResetModels,
  onCreateCustomProvider,
  onCreateBuiltinProvider,
  onSaveCustomModel,
  onRemoveCustomModel,
  onTestCustomModel,
}: {
  models: ModelsView;
  /** What the user-added models form belongs to: a new one, a new form. */
  modelContext: string;
  /** Opens a provider's web pages in the system browser. */
  webLink: MarkdownWebLink;
  customProviderCapabilities: {
    management: boolean;
    secretCapture: boolean;
    modelTest: boolean;
  };
  disabled: boolean;
  executionDisabled: boolean;
  onResetModels: () => Promise<boolean>;
} & CustomModelActions) {
  const { t } = useI18n();
  const customProviderSettingsAvailable = supportsCustomProviders(
    customProviderCapabilities,
  );
  return (
    <>
      {models.persistenceHealth === "recovery_required" && (
        <ConfirmationNotice
          className="task-persistence-error settings-model-reset-notice"
          message={t("settings.models_reset_message")}
          detail={t("settings.models_reset_detail")}
          actionLabel={t("settings.models_reset_action")}
          dialogTitle={t("settings.models_reset_dialog_title")}
          dialogDescription={t("settings.models_reset_dialog_body")}
          cancelLabel={t("common.cancel")}
          confirmLabel={t("settings.models_reset_confirm")}
          pendingLabel={t("settings.models_reset_pending")}
          failureMessage={t("settings.models_reset_failed")}
          actionAvailable
          disabled={disabled || executionDisabled}
          onConfirm={async () => {
            try {
              return (await onResetModels())
                ? null
                : t("settings.models_reset_failed");
            } catch (error) {
              // A result of an older generation shows nothing.
              if (isStaleHostCommand(error)) return undefined;
              throw error;
            }
          }}
        />
      )}
      {models.errorCode === "credentials_retained" && (
        <p className="projection-note" role="status">
          {t("settings.models_credentials_retained")}
        </p>
      )}
      {customProviderSettingsAvailable && (
        <CustomModelsSettings
          key={modelContext}
          models={models}
          disabled={disabled || executionDisabled}
          webLink={webLink}
          onCreateCustomProvider={onCreateCustomProvider}
          onCreateBuiltinProvider={onCreateBuiltinProvider}
          onSaveCustomModel={onSaveCustomModel}
          onRemoveCustomModel={onRemoveCustomModel}
          onTestCustomModel={onTestCustomModel}
        />
      )}
    </>
  );
}
