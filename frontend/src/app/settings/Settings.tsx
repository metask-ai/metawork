import type { ReactNode } from "react";
import type { AppSnapshot } from "../../contracts/contracts.ts";
import type { MarkdownWebLink } from "../../components/ai/Markdown.tsx";
import { AboutSettingsContent } from "../../features/account/AboutSettingsContent.tsx";
import { AccountSettings } from "../../features/account/AccountSettings.tsx";
import type { AccountCommands } from "../../features/account/hooks.ts";
import type { UpdateControls } from "../../features/account/update-actions.ts";
import { AutomaticErrorReportsSettings } from "../../features/feedback/AutomaticErrorReportsSettings.tsx";
import { GlobalInstructions } from "../../features/instructions/GlobalInstructions.tsx";
import type { ModelConfiguration } from "../../features/models/hooks.ts";
import { ModelSettings } from "../../features/models/ModelSettings.tsx";
import {
  ArchivedTaskSettings,
  type ArchivedTaskSettingsProps,
} from "../../features/tasks/ArchivedTaskSettings.tsx";
import {
  AutomaticWorkspaceRootSetting,
  useAutomaticWorkspaceRootSetting,
} from "../../features/workspaces/AutomaticWorkspaceRootSetting.tsx";
import { useAutomaticWorkspaceRootCommands } from "../../features/workspaces/hooks.ts";
import { useHostSession } from "../../services/react/host.tsx";
import type { SettingsFocusTarget } from "../../stores/navigation.ts";
import { GeneralSettings } from "./GeneralSettings.tsx";
import { SettingsPage } from "./SettingsPage.tsx";

/**
 * The Settings page as the App opens it: each feature's section in its
 * place on the page (plan D8). What comes in is what only the App holds:
 * the snapshot it renders, the one instance of the account's and the
 * models' commands, the update controls, the task list's archive state and
 * commands, the T4 import row, the automatic error reports setting, and
 * where the page was opened for and how it closes.
 */
export function Settings({
  snapshot,
  focusTarget,
  onBack,
  onSectionChange,
  onCheckout,
  legacyImport,
  automaticErrorReports,
  account,
  modelConfiguration,
  updateControls,
  webLink,
  onOpenExternalLink,
  archive,
}: {
  snapshot: AppSnapshot;
  focusTarget: SettingsFocusTarget;
  onBack: () => void;
  onSectionChange: () => void;
  onCheckout: () => void;
  /** Transition T4: the row offering to import old credentials, if any. */
  legacyImport: ReactNode;
  automaticErrorReports: {
    enabled: boolean;
    set: (enabled: boolean) => void;
  };
  account: AccountCommands;
  modelConfiguration: ModelConfiguration;
  updateControls: UpdateControls;
  /** Opens a provider's web pages in the system browser. */
  webLink: MarkdownWebLink;
  onOpenExternalLink: (url: string) => Promise<boolean>;
  archive: Omit<ArchivedTaskSettingsProps, "tasks">;
}) {
  const { unavailable, generation } = useHostSession();
  const automaticWorkspaceRootCommands = useAutomaticWorkspaceRootCommands();
  // The row's command state lives with the page, not its section: what the
  // person asked for stays in flight while they look at another section.
  const automaticWorkspaceRoot = useAutomaticWorkspaceRootSetting(
    snapshot.automaticWorkspaceRoot,
    automaticWorkspaceRootCommands,
    generation,
  );
  return (
    <SettingsPage
      focusTarget={focusTarget}
      onBack={onBack}
      onSectionChange={onSectionChange}
      general={
        <GeneralSettings
          legacyImport={legacyImport}
          automaticWorkspaceRoot={
            <AutomaticWorkspaceRootSetting
              root={snapshot.automaticWorkspaceRoot}
              setting={automaticWorkspaceRoot}
              disabled={unavailable}
            />
          }
          privacy={
            <AutomaticErrorReportsSettings
              automaticErrorReports={automaticErrorReports}
            />
          }
        />
      }
      account={
        <AccountSettings
          account={snapshot.account}
          metaskStopTargets={snapshot.metaskStopTargets}
          commands={account}
        />
      }
      billing={(headingRef) => (
        <AccountSettings
          account={snapshot.account}
          metaskStopTargets={snapshot.metaskStopTargets}
          commands={account}
          billing={{ headingRef, onCheckout }}
        />
      )}
      models={
        <ModelSettings
          models={snapshot.models}
          revision={snapshot.revision}
          customProviderCapabilities={{
            management: snapshot.capabilities.customProviderManagement,
            secretCapture: snapshot.capabilities.customProviderSecretCapture,
            modelTest: snapshot.capabilities.customModelTest,
          }}
          configuration={modelConfiguration}
          webLink={webLink}
        />
      }
      instructions={(headingRef) => (
        <GlobalInstructions headingRef={headingRef} />
      )}
      archived={
        <ArchivedTaskSettings tasks={snapshot.taskIndex} {...archive} />
      }
      about={
        <AboutSettingsContent
          updates={snapshot.updates}
          updateControls={updateControls}
          onOpenExternalLink={onOpenExternalLink}
        />
      }
    />
  );
}
