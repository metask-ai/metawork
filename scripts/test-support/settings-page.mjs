// The Settings page for view tests, driven by one set of props.
//
// The page is the app layer's shell, and each section is its feature's
// view (plan D8): app/settings/Settings.tsx composes them from the App's
// hooks. The tests drive the views through props instead, so this returns a
// component that takes the props the page took before it was split, and
// gives each to the shell or to the view that now owns it. It composes the
// views as Settings.tsx does: the same slots, the automatic workspace root's
// state held with the page, and the Instructions and archived sections only
// when their props are given. The Instructions editor reads through the
// Host session in the App (useHostRead); here `globalInstructions` gives its
// `read` and `save` as plain functions, read once as the section opens and
// again on reload.
import { createElement, useCallback, useEffect, useState } from "react";

/** Loads the page's modules through `vite`; returns the page component. */
export async function loadSettingsPage(vite) {
  const [
    { SettingsPage },
    { GeneralSettings },
    { AccountSettingsContent },
    { RechargeMembership },
    { ModelSettingsContent },
    { ArchivedTasks },
    { GlobalInstructionsSettings },
    { AutomaticWorkspaceRootSetting, useAutomaticWorkspaceRootSetting },
    { AutomaticErrorReportsSettings },
  ] = await Promise.all(
    [
      "/src/app/settings/SettingsPage.tsx",
      "/src/app/settings/GeneralSettings.tsx",
      "/src/features/account/AccountSettingsContent.tsx",
      "/src/features/account/RechargeMembership.tsx",
      "/src/features/models/ModelSettingsContent.tsx",
      "/src/features/tasks/ArchivedTasks.tsx",
      "/src/features/instructions/GlobalInstructionsSettings.tsx",
      "/src/features/workspaces/AutomaticWorkspaceRootSetting.tsx",
      "/src/features/feedback/AutomaticErrorReportsSettings.tsx",
    ].map((path) => vite.ssrLoadModule(path)),
  );

  function InstructionsFromActions({ actions, disabled, headingRef }) {
    const [state, setState] = useState({
      read: null,
      loading: true,
      failed: false,
    });
    const reload = useCallback(() => {
      setState((current) => ({ ...current, loading: true, failed: false }));
      actions.read().then(
        (view) => setState({ read: { view }, loading: false, failed: false }),
        () => setState({ read: null, loading: false, failed: true }),
      );
    }, [actions]);
    useEffect(() => reload(), [reload]);
    return createElement(GlobalInstructionsSettings, {
      file: { ...state, reload },
      save: actions.save,
      disabled,
      headingRef,
    });
  }

  return function SettingsPageFixture(props) {
    const automaticWorkspaceRoot = useAutomaticWorkspaceRootSetting(
      props.automaticWorkspaceRoot,
      {
        choose: props.onChooseAutomaticWorkspaceRoot,
        reset: props.onResetAutomaticWorkspaceRoot,
        retry: props.onRetryAutomaticWorkspaceRoot,
      },
      // One connection generation: these views have no Host session.
      "1",
    );
    return createElement(SettingsPage, {
      focusTarget: props.focusTarget,
      initialSection: props.initialSection,
      onBack: props.onBack,
      general: createElement(GeneralSettings, {
        legacyImport: props.legacyImport,
        automaticWorkspaceRoot: createElement(AutomaticWorkspaceRootSetting, {
          root: props.automaticWorkspaceRoot,
          setting: automaticWorkspaceRoot,
          disabled: props.disabled,
        }),
        privacy:
          props.automaticErrorReports &&
          createElement(AutomaticErrorReportsSettings, {
            automaticErrorReports: props.automaticErrorReports,
          }),
      }),
      onSectionChange: props.onSectionChange,
      billing: (headingRef) =>
        createElement(RechargeMembership, {
          authenticated: props.account.state === "authenticated",
          disabled: props.disabled || props.accountDisabled,
          loginAvailable: props.account.actions.login,
          onLogin: props.onBeginLogin,
          onCheckout: props.onOpenRecharge,
          headingRef,
          feedback: props.accountFeedback,
        }),
      account: createElement(AccountSettingsContent, {
        account: props.account,
        metaskStopTargets: props.metaskStopTargets,
        accountFeedback: props.accountFeedback,
        accountDiagnostics: props.accountDiagnostics,
        disabled: props.disabled,
        accountDisabled: props.accountDisabled,
        cancelDisabled: props.cancelDisabled,
        onCancel: props.onCancel,
        onBeginLogin: props.onBeginLogin,
        onRetryRefresh: props.onRetryRefresh,
        onRefreshAccountSummary: props.onRefreshAccountSummary,
        onOpenRecharge: props.onOpenRecharge,
        onLogout: props.onLogout,
      }),
      models: createElement(ModelSettingsContent, {
        models: props.models,
        modelContext: props.modelContext,
        webLink: props.webLink,
        customProviderCapabilities: props.customProviderCapabilities,
        disabled: props.disabled,
        executionDisabled: props.executionDisabled,
        onResetModels: props.onResetModels,
        onCreateCustomProvider: props.onCreateCustomProvider,
        onCreateBuiltinProvider: props.onCreateBuiltinProvider,
        onSaveCustomModel: props.onSaveCustomModel,
        onRemoveCustomModel: props.onRemoveCustomModel,
        onTestCustomModel: props.onTestCustomModel,
      }),
      instructions:
        props.globalInstructions &&
        ((headingRef) =>
          createElement(InstructionsFromActions, {
            actions: props.globalInstructions,
            disabled: props.disabled,
            headingRef,
          })),
      archived:
        props.archiveManagement &&
        createElement(ArchivedTasks, props.archiveManagement),
      about: props.aboutContent,
    });
  };
}
