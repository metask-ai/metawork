import type { ReactNode } from "react";
import type { AppSnapshot } from "../../contracts/contracts.ts";
import type { MarkdownWebLink } from "../../components/ai/Markdown.tsx";
import { AboutSettingsContent } from "../../features/account/AboutSettingsContent.tsx";
import { AccountSettings } from "../../features/account/AccountSettings.tsx";
import type { AccountCommands } from "../../features/account/hooks.ts";
import type { Updates } from "../../features/account/update-model.ts";
import { AutomaticErrorReportsSettings } from "../../features/feedback/AutomaticErrorReportsSettings.tsx";
import { GlobalInstructions } from "../../features/instructions/GlobalInstructions.tsx";
import { Memory } from "../../features/memory/Memory.tsx";
import type { ModelConfiguration } from "../../features/models/hooks.ts";
import { ModelSettings } from "../../features/models/ModelSettings.tsx";
import { ArchivedTaskSettings } from "../../features/tasks/ArchivedTaskSettings.tsx";
import { SharedFolderSetting } from "../../features/tasks/SharedFolderSetting.tsx";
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
 * place on the page. What comes in is what only the App holds:
 * the snapshot it renders, the one instance of the account's and the
 * models' commands, the updater, the T4 import row, the automatic
 * error reports setting, what records whether new Tasks are shared, and where the page was opened for and how it
 * closes. The archived tasks section takes the Task list's state from the
 * TaskListProvider the App puts above the page.
 */
export function Settings({
  snapshot,
  focusTarget,
  onSectionChange,
  onBack,
  settingsReadFailed,
  legacyImport,
  automaticErrorReports,
  onShareNewTasks,
  account,
  modelConfiguration,
  updates,
  webLink,
  onOpenExternalLink,
}: {
  snapshot: AppSnapshot;
  focusTarget: SettingsFocusTarget;
  /** The section shown, as it changes. */
  onSectionChange?: (section: string) => void;
  onBack: () => void;
  /** The Host could not read the settings it keeps, and changes none. */
  settingsReadFailed: boolean;
  /** Transition T4: the row offering to import old credentials, if any. */
  legacyImport: ReactNode;
  automaticErrorReports: {
    enabled: boolean;
    set: (enabled: boolean) => void;
  };
  /** Records whether new Tasks are shared; false when that failed. */
  onShareNewTasks: (share: boolean) => Promise<boolean>;
  account: AccountCommands;
  modelConfiguration: ModelConfiguration;
  updates: Updates;
  /** Opens a provider's web pages in the system browser. */
  webLink: MarkdownWebLink;
  onOpenExternalLink: (url: string) => Promise<boolean>;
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
      onSectionChange={onSectionChange}
      onBack={onBack}
      general={
        <GeneralSettings
          readFailed={settingsReadFailed}
          legacyImport={legacyImport}
          automaticWorkspaceRoot={
            <AutomaticWorkspaceRootSetting
              root={snapshot.automaticWorkspaceRoot}
              setting={automaticWorkspaceRoot}
              disabled={unavailable}
            />
          }
          sharedFolder={
            <SharedFolderSetting
              shared={snapshot.newTasksShared}
              notShared={snapshot.newTasksNotShared}
              disabled={unavailable || settingsReadFailed}
              onShareNewTasks={onShareNewTasks}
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
      models={
        <ModelSettings
          models={snapshot.models}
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
      memory={(headingRef) => <Memory headingRef={headingRef} />}
      archived={<ArchivedTaskSettings tasks={snapshot.taskIndex} />}
      about={
        <AboutSettingsContent
          updates={updates}
          onOpenExternalLink={onOpenExternalLink}
        />
      }
    />
  );
}
