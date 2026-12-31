import type { ModelsView } from "../../contracts/contracts.ts";
import type { MarkdownWebLink } from "../../components/ai/Markdown.tsx";
import { SavedDataNotice } from "../../components/SavedDataNotice.tsx";
import { useI18n } from "../../i18n/context.ts";
import { supportsCustomProviders } from "../../stores/model-setup.ts";
import {
  CustomModelsSettings,
  type CustomModelActions,
} from "./CustomModelsSettings.tsx";

/**
 * The Settings page's Models section, under its heading: why the user-added
 * models cannot be used now, if so, and the models themselves.
 */
export function ModelSettingsContent({
  models,
  modelContext,
  webLink,
  customProviderCapabilities,
  disabled,
  executionDisabled,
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
} & CustomModelActions) {
  const { t } = useI18n();
  const customProviderSettingsAvailable = supportsCustomProviders(
    customProviderCapabilities,
  );
  return (
    <>
      {(models.persistenceHealth === "read_failed" ||
        models.persistenceHealth === "outcome_unknown") && (
        <SavedDataNotice
          message={t(`settings.models.${models.persistenceHealth}`)}
        />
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
