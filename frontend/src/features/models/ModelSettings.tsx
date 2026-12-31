import type { ModelsView } from "../../contracts/contracts.ts";
import type { MarkdownWebLink } from "../../components/ai/Markdown.tsx";
import { useHostCommandPending } from "../../services/react/host-command.ts";
import { useHostSession } from "../../services/react/host.tsx";
import type { ModelConfiguration } from "./hooks.ts";
import { ModelSettingsContent } from "./ModelSettingsContent.tsx";

/**
 * The Settings page's Models section, as the app composes it: the models
 * the app's snapshot shows, and the configuration commands
 * (the one instance the app holds, useModelConfiguration). They are offered
 * while the session is available and no configuration command is in flight
 * (the shared key `models.configuration`).
 */
export function ModelSettings({
  models,
  customProviderCapabilities,
  configuration,
  webLink,
}: {
  models: ModelsView;
  customProviderCapabilities: {
    management: boolean;
    secretCapture: boolean;
    modelTest: boolean;
  };
  configuration: ModelConfiguration;
  /** Opens a provider's web pages in the system browser. */
  webLink: MarkdownWebLink;
}) {
  const { generation, unavailable } = useHostSession();
  const busy = useHostCommandPending("models.configuration");
  return (
    <ModelSettingsContent
      models={models}
      // The model settings hold only what the person typed; a security
      // epoch replaces the Host facts they are shown with, not the form.
      modelContext={generation}
      webLink={webLink}
      customProviderCapabilities={customProviderCapabilities}
      disabled={unavailable}
      executionDisabled={busy}
      onCreateCustomProvider={async (input) =>
        (await configuration.createCustomProvider(input)).accepted
      }
      onCreateBuiltinProvider={async (input) =>
        (await configuration.createBuiltinProvider(input)).accepted
      }
      onSaveCustomModel={(input) =>
        configuration.saveCustomModel(models, input)
      }
      onRemoveCustomModel={configuration.removeCustomModel}
      onTestCustomModel={configuration.testCustomModel}
    />
  );
}
