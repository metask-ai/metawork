import { useEffect, useMemo, useRef, useState, type ReactNode } from "react";
import type {
  AccountView,
  ModelsView,
  AppSnapshot,
} from "../../contracts/contracts.ts";
import type { MarkdownWebLink } from "../../components/ai/Markdown.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { AlertDialog } from "../../components/ui/alert-dialog.tsx";
import { Button } from "../../components/ui/button.tsx";
import { DiagnosticDisclosure } from "../../components/ui/DiagnosticDisclosure.tsx";
import { Switch } from "../../components/ui/switch.tsx";
import { AccountAvatarIcon } from "../../components/AccountAvatarIcon.tsx";
import { ConfirmationNotice } from "../../components/ConfirmationNotice.tsx";
import { SignOutConfirmation } from "../../components/SignOutConfirmation.tsx";
import {
  SelectionMenu,
  type SelectionMenuOption,
} from "../../components/ui/SelectionMenu.tsx";
import { useI18n, type Locale, type MessageId } from "../../i18n/context.ts";
import {
  accountIdentityLabel,
  accountUnconfirmed,
} from "../../stores/account-identity.ts";
import {
  AccountRecharge,
  AccountUsageSummary,
} from "../../features/settings/AccountUsageSummary.tsx";
import {
  ArchivedTasks,
  type ArchivedTasksProps,
} from "../../features/settings/ArchivedTasks.tsx";
import {
  CustomModelsSettings,
  type CustomModelActions,
} from "../../features/settings/CustomModelsSettings.tsx";
import { supportsCustomProviders } from "../../stores/model-setup.ts";
import { isStaleHostCommand } from "../../services/react/settled-value.ts";
import {
  GlobalInstructionsSettings,
  type GlobalInstructionsActions,
} from "../../features/settings/GlobalInstructionsSettings.tsx";
import type { SettingsFocusTarget } from "../../stores/navigation.ts";

type SettingsSection =
  "general" | "account" | "models" | "instructions" | "archived" | "about";
type AutomaticWorkspaceRootAction = "choose" | "reset" | "retry";
type AutomaticWorkspaceRootMutationOutcome = "applied" | "cancelled" | false;
export function SettingsPage({
  legacyImport,
  archiveManagement,
  globalInstructions,
  aboutContent,
  automaticErrorReports,
  account,
  metaskStopTargets,
  accountFeedback,
  accountDiagnostics,
  models,
  modelContext,
  webLink,
  automaticWorkspaceRoot,
  customProviderCapabilities,
  focusTarget,
  initialSection = "general",
  disabled,
  accountDisabled,
  executionDisabled,
  cancelDisabled,
  onBack,
  onResetModels,
  onChooseAutomaticWorkspaceRoot,
  onResetAutomaticWorkspaceRoot,
  onRetryAutomaticWorkspaceRoot,
  onCancel,
  onCreateCustomProvider,
  onCreateBuiltinProvider,
  onSaveCustomModel,
  onRemoveCustomModel,
  onTestCustomModel,
  onBeginLogin,
  onRetryRefresh,
  onRefreshAccountSummary,
  onOpenRecharge,
  onLogout,
}: {
  /** Transition T4: the row offering to import old credentials, if any. */
  legacyImport?: ReactNode;
  archiveManagement?: ArchivedTasksProps;
  globalInstructions?: GlobalInstructionsActions;
  aboutContent: ReactNode;
  automaticErrorReports?: {
    enabled: boolean;
    set: (enabled: boolean) => void;
  };
  account: AccountView;
  metaskStopTargets: number;
  accountFeedback?: ReactNode;
  accountDiagnostics?: ReactNode;
  models: ModelsView;
  modelContext: string;
  /** Opens a provider's web pages in the system browser. */
  webLink: MarkdownWebLink;
  automaticWorkspaceRoot: AppSnapshot["automaticWorkspaceRoot"];
  customProviderCapabilities: {
    management: boolean;
    secretCapture: boolean;
    modelTest: boolean;
  };
  focusTarget: SettingsFocusTarget;
  initialSection?: SettingsSection;
  disabled: boolean;
  accountDisabled: boolean;
  executionDisabled: boolean;
  cancelDisabled: boolean;
  onBack: () => void;
  onResetModels: () => Promise<boolean>;
  onChooseAutomaticWorkspaceRoot: (
    expectedGeneration: string,
  ) => Promise<AutomaticWorkspaceRootMutationOutcome>;
  onResetAutomaticWorkspaceRoot: (
    expectedGeneration: string,
  ) => Promise<AutomaticWorkspaceRootMutationOutcome>;
  onRetryAutomaticWorkspaceRoot: (
    expectedGeneration: string,
  ) => Promise<AutomaticWorkspaceRootMutationOutcome>;
  onCancel: () => void;
  onBeginLogin: () => void;
  onRetryRefresh: () => void;
  onRefreshAccountSummary: () => void;
  onOpenRecharge: () => void;
  onLogout: () => void;
} & CustomModelActions) {
  const { locale, setLocale, t } = useI18n();
  const aboutTitle = t("settings.about_product", { product: t("app.name") });
  const customProviderSettingsAvailable = supportsCustomProviders(
    customProviderCapabilities,
  );
  const [activeSection, setActiveSection] =
    useState<SettingsSection>(initialSection);
  const [automaticRootPending, setAutomaticRootPending] = useState<{
    action: AutomaticWorkspaceRootAction;
    generation: string;
  } | null>(null);
  const [automaticRootMutationFailed, setAutomaticRootMutationFailed] =
    useState(false);
  const content = useRef<HTMLDivElement>(null);
  const title = useRef<HTMLHeadingElement>(null);
  const generalHeading = useRef<HTMLHeadingElement>(null);
  const accountHeading = useRef<HTMLHeadingElement>(null);
  const modelsHeading = useRef<HTMLHeadingElement>(null);
  const instructionsHeading = useRef<HTMLHeadingElement>(null);
  const aboutHeading = useRef<HTMLHeadingElement>(null);
  const automaticRootChooseButton = useRef<HTMLButtonElement>(null);
  const automaticRootResetButton = useRef<HTMLButtonElement>(null);
  const automaticRootRetryButton = useRef<HTMLButtonElement>(null);
  const automaticRootGeneration = useRef(automaticWorkspaceRoot.generation);
  automaticRootGeneration.current = automaticWorkspaceRoot.generation;
  const authenticated = account.state === "authenticated";
  const unconfirmed = accountUnconfirmed(account);
  const accountIdentityTitle = authenticated
    ? accountIdentityLabel(account, t("account.signed_in"))
    : account.state === "checking"
      ? t(unconfirmed ? "account.unconfirmed.title" : "account.checking.title")
      : account.state === "authorizing"
        ? t("account.authorizing.title")
        : t("account.sign_in_required.title");
  const accountIdentityBody =
    account.state === "checking"
      ? t(unconfirmed ? "account.unconfirmed.body" : "account.checking.body")
      : account.state === "authorizing"
        ? t("account.authorizing.body")
        : t("account.sign_in_required.body");
  const languageOptions = useMemo<SelectionMenuOption[]>(
    () => [
      { value: "en-US", label: t("app.language.en-US") },
      { value: "zh-CN", label: t("app.language.zh-CN") },
      ...(import.meta.env.DEV
        ? [{ value: "pseudo", label: t("app.language.pseudo") }]
        : []),
    ],
    [t],
  );
  useEffect(() => {
    if (focusTarget === "archived") {
      setActiveSection("archived");
    } else if (focusTarget === "models") {
      setActiveSection("models");
    } else if (focusTarget === "account") {
      setActiveSection("account");
    }
  }, [focusTarget]);
  useEffect(() => {
    const frame = window.requestAnimationFrame(() => {
      if (activeSection === "general" && focusTarget === "title") {
        generalHeading.current?.focus();
      } else if (activeSection === "account") {
        accountHeading.current?.focus();
      } else if (activeSection === "models") {
        modelsHeading.current?.focus();
      } else if (activeSection === "instructions") {
        instructionsHeading.current?.focus();
      } else if (activeSection === "about") {
        aboutHeading.current?.focus();
      }
    });
    return () => window.cancelAnimationFrame(frame);
  }, [activeSection, focusTarget]);
  useEffect(() => {
    content.current?.scrollTo?.({ top: 0, behavior: "auto" });
  }, [activeSection]);
  useEffect(() => {
    if (
      !automaticRootPending ||
      automaticRootPending.generation === automaticWorkspaceRoot.generation
    )
      return;
    const action = automaticRootPending.action;
    setAutomaticRootPending(null);
    setAutomaticRootMutationFailed(false);
    restoreAutomaticRootFocus(action);
  }, [automaticWorkspaceRoot.generation, automaticRootPending]);
  function restoreAutomaticRootFocus(action: AutomaticWorkspaceRootAction) {
    const origin =
      action === "choose"
        ? automaticRootChooseButton
        : action === "reset"
          ? automaticRootResetButton
          : automaticRootRetryButton;
    window.requestAnimationFrame(() =>
      (
        origin.current ??
        automaticRootChooseButton.current ??
        automaticRootResetButton.current ??
        automaticRootRetryButton.current
      )?.focus(),
    );
  }
  async function mutateAutomaticWorkspaceRoot(
    action: AutomaticWorkspaceRootAction,
  ) {
    if (automaticRootPending) return;
    const generation = automaticWorkspaceRoot.generation;
    setAutomaticRootMutationFailed(false);
    setAutomaticRootPending({ action, generation });
    const invoke =
      action === "choose"
        ? onChooseAutomaticWorkspaceRoot
        : action === "reset"
          ? onResetAutomaticWorkspaceRoot
          : onRetryAutomaticWorkspaceRoot;
    let outcome: AutomaticWorkspaceRootMutationOutcome;
    try {
      outcome = await invoke(generation);
    } catch {
      outcome = false;
    }
    // A canonical refresh can win the race with a lost/late command result.
    // Once generation advances, that Snapshot is authoritative for both the
    // value and the action state; never paint a stale local failure over it.
    if (automaticRootGeneration.current !== generation) return;
    if (outcome === "applied") return;
    setAutomaticRootPending(null);
    setAutomaticRootMutationFailed(outcome === false);
    restoreAutomaticRootFocus(action);
  }
  const automaticRootDisplay =
    automaticWorkspaceRoot.canonicalRoot ??
    t("settings.automatic_workspace.location_unavailable");
  const automaticRootHasAttention = automaticWorkspaceRoot.health !== "ready";
  const automaticRootHealthMessage: MessageId =
    automaticWorkspaceRoot.health === "write_failed" &&
    automaticWorkspaceRoot.canonicalRoot === null
      ? "settings.automatic_workspace.health.write_failed_no_active"
      : `settings.automatic_workspace.health.${automaticWorkspaceRoot.health}`;
  return (
    <div
      className="settings-page"
      role="dialog"
      aria-modal="true"
      aria-labelledby="settings-page-title"
      tabIndex={-1}
      onKeyDown={(event) => {
        if (event.key !== "Escape" || event.defaultPrevented) return;
        const nestedOverlay = (event.target as HTMLElement).closest(
          '[role="menu"], [role="listbox"], [role="dialog"], [role="alertdialog"]',
        );
        if (nestedOverlay && nestedOverlay !== event.currentTarget) return;
        event.preventDefault();
        onBack();
      }}
    >
      <header className="settings-header">
        <div className="settings-back-slot">
          <button className="settings-back focus-ring" onClick={onBack}>
            <Icon name="arrow-left" />
            {t("settings.back")}
          </button>
        </div>
      </header>

      <div className="settings-layout">
        <nav className="settings-nav" aria-label={t("settings.sections")}>
          <a
            className="focus-ring"
            href="#settings-general"
            aria-current={activeSection === "general" ? "location" : undefined}
            onClick={(event) => {
              event.preventDefault();
              setActiveSection("general");
            }}
          >
            <span className="settings-nav-icon" aria-hidden="true">
              <Icon name="settings" />
            </span>
            <span>{t("settings.general")}</span>
          </a>
          <a
            className="focus-ring"
            href="#settings-account"
            aria-current={activeSection === "account" ? "location" : undefined}
            onClick={(event) => {
              event.preventDefault();
              setActiveSection("account");
            }}
          >
            <span className="settings-nav-icon" aria-hidden="true">
              <Icon name="account" />
            </span>
            <span>{t("settings.account")}</span>
          </a>
          <a
            className="focus-ring"
            href="#settings-models"
            aria-current={activeSection === "models" ? "location" : undefined}
            onClick={(event) => {
              event.preventDefault();
              setActiveSection("models");
            }}
          >
            <span className="settings-nav-icon" aria-hidden="true">
              <Icon name="model" />
            </span>
            <span>{t("settings.models")}</span>
          </a>
          {globalInstructions && (
            <a
              className="focus-ring"
              href="#settings-instructions"
              aria-current={
                activeSection === "instructions" ? "location" : undefined
              }
              onClick={(event) => {
                event.preventDefault();
                setActiveSection("instructions");
              }}
            >
              <span className="settings-nav-icon" aria-hidden="true">
                <Icon name="instructions" />
              </span>
              <span>{t("settings.instructions")}</span>
            </a>
          )}
          <a
            className="focus-ring"
            href="#settings-archived"
            aria-current={activeSection === "archived" ? "location" : undefined}
            onClick={(event) => {
              event.preventDefault();
              setActiveSection("archived");
            }}
          >
            <span className="settings-nav-icon" aria-hidden="true">
              <Icon name="archive" />
            </span>
            <span>{t("settings.archived_tasks")}</span>
          </a>
          <a
            className="focus-ring"
            href="#settings-about"
            aria-current={activeSection === "about" ? "location" : undefined}
            onClick={(event) => {
              event.preventDefault();
              setActiveSection("about");
            }}
          >
            <span className="settings-nav-icon" aria-hidden="true">
              <Icon name="info" />
            </span>
            <span>{t("settings.about")}</span>
          </a>
        </nav>

        <div ref={content} className="settings-content">
          <h1
            id="settings-page-title"
            ref={title}
            className="sr-only"
            tabIndex={-1}
          >
            {t("settings.title")}
          </h1>
          {activeSection === "instructions" && globalInstructions && (
            <GlobalInstructionsSettings
              actions={globalInstructions}
              disabled={disabled}
              headingRef={instructionsHeading}
            />
          )}
          {activeSection === "archived" && archiveManagement && (
            <ArchivedTasks {...archiveManagement} />
          )}
          {activeSection === "about" && (
            <section
              id="settings-about"
              className="settings-section"
              aria-labelledby="settings-about-title"
            >
              <div className="settings-section-heading">
                <h2 id="settings-about-title" ref={aboutHeading} tabIndex={-1}>
                  {aboutTitle}
                </h2>
              </div>
              {aboutContent}
            </section>
          )}
          {activeSection === "general" && (
            <section id="settings-general" className="settings-section">
              <div className="settings-section-heading">
                <h2 ref={generalHeading} tabIndex={-1}>
                  {t("settings.general")}
                </h2>
              </div>
              <div className="settings-group">
                <h3 className="settings-group-label">
                  {t("settings.general_basics")}
                </h3>
                <div className="settings-preference-list">
                  <div className="settings-row">
                    <div>
                      <label htmlFor="settings-language">
                        {t("app.language")}
                      </label>
                      <p>{t("settings.language_help")}</p>
                    </div>
                    <SelectionMenu
                      triggerId="settings-language"
                      value={locale}
                      options={languageOptions}
                      placeholder={t("app.language")}
                      ariaLabel={t("app.language")}
                      disabled={false}
                      triggerClassName="settings-control settings-control-compact"
                      onValueChange={(value) => setLocale(value as Locale)}
                    />
                  </div>
                  {legacyImport}
                  <div className="settings-row settings-automatic-root-row">
                    <div className="settings-automatic-root-copy">
                      <span className="settings-row-label">
                        {t("settings.automatic_workspace.title")}
                      </span>
                      <p>{t("settings.automatic_workspace.help")}</p>
                      <div className="settings-automatic-root-value">
                        <code
                          className="settings-automatic-root-location"
                          title={automaticRootDisplay}
                        >
                          {automaticRootDisplay}
                        </code>
                        {automaticWorkspaceRoot.mode === "system_default" ? (
                          <span className="settings-automatic-root-default">
                            {t("settings.automatic_workspace.system_default")}
                          </span>
                        ) : null}
                      </div>
                      {automaticRootHasAttention ? (
                        <p
                          className="settings-automatic-root-health"
                          role="status"
                        >
                          {t(automaticRootHealthMessage)}
                        </p>
                      ) : null}
                      {automaticRootMutationFailed &&
                      !automaticRootHasAttention ? (
                        <p
                          className="settings-automatic-root-error"
                          role="alert"
                        >
                          {t("settings.automatic_workspace.command_failed")}
                        </p>
                      ) : null}
                    </div>
                    <div className="settings-automatic-root-actions">
                      {automaticWorkspaceRoot.canChoose ? (
                        <Button
                          ref={automaticRootChooseButton}
                          variant="secondary"
                          size="sm"
                          disabled={disabled || automaticRootPending !== null}
                          onClick={() =>
                            void mutateAutomaticWorkspaceRoot("choose")
                          }
                        >
                          {automaticRootPending?.action === "choose"
                            ? t("settings.automatic_workspace.choosing")
                            : t("settings.automatic_workspace.choose")}
                        </Button>
                      ) : null}
                      {automaticWorkspaceRoot.canReset ? (
                        <Button
                          ref={automaticRootResetButton}
                          variant="secondary"
                          size="sm"
                          disabled={disabled || automaticRootPending !== null}
                          onClick={() =>
                            void mutateAutomaticWorkspaceRoot("reset")
                          }
                        >
                          {automaticRootPending?.action === "reset"
                            ? t("settings.automatic_workspace.resetting")
                            : t("settings.automatic_workspace.reset")}
                        </Button>
                      ) : null}
                      {automaticWorkspaceRoot.canRetry ? (
                        <Button
                          ref={automaticRootRetryButton}
                          variant="secondary"
                          size="sm"
                          disabled={disabled || automaticRootPending !== null}
                          onClick={() =>
                            void mutateAutomaticWorkspaceRoot("retry")
                          }
                        >
                          {automaticRootPending?.action === "retry"
                            ? t("settings.automatic_workspace.retrying")
                            : t("settings.automatic_workspace.retry")}
                        </Button>
                      ) : null}
                    </div>
                  </div>
                </div>
              </div>
              {automaticErrorReports && (
                <section
                  className="settings-group"
                  aria-labelledby="settings-privacy-diagnostics-title"
                >
                  <h3
                    className="settings-group-label"
                    id="settings-privacy-diagnostics-title"
                  >
                    {t("settings.privacy_diagnostics")}
                  </h3>
                  <div className="settings-preference-list">
                    <div className="settings-row">
                      <div className="min-w-0">
                        <span
                          className="settings-row-label"
                          id="automatic-error-reports"
                        >
                          {t("report.automatic_errors")}
                        </span>
                        <p id="automatic-error-reports-summary">
                          {t("report.automatic_errors_summary")}
                        </p>
                        <DiagnosticDisclosure
                          label={t("report.automatic_errors_details")}
                        >
                          <ul className="mt-1 max-w-[540px] list-disc space-y-1 ps-4 leading-normal">
                            <li>
                              <strong className="font-medium">
                                {t("report.automatic_errors_model")}
                              </strong>{" "}
                              {t("report.automatic_errors_model_fields")}
                            </li>
                            <li>
                              <strong className="font-medium">
                                {t("report.automatic_errors_exit")}
                              </strong>{" "}
                              {t("report.automatic_errors_exit_fields")}
                            </li>
                            <li>
                              <strong className="font-medium">
                                {t("report.automatic_errors_shared")}
                              </strong>{" "}
                              {t("report.automatic_errors_shared_fields")}
                            </li>
                          </ul>
                          <p>{t("report.automatic_errors_excluded")}</p>
                        </DiagnosticDisclosure>
                      </div>
                      <Switch.Root
                        className="mt-0.5 h-4 w-7 shrink-0 self-start data-checked:bg-(--metask-state-complete)"
                        aria-labelledby="automatic-error-reports"
                        aria-describedby="automatic-error-reports-summary"
                        checked={automaticErrorReports.enabled}
                        onCheckedChange={automaticErrorReports.set}
                      >
                        <Switch.Thumb className="size-3 data-checked:translate-x-3" />
                      </Switch.Root>
                    </div>
                  </div>
                </section>
              )}
            </section>
          )}

          {activeSection === "account" && (
            <section id="settings-account" className="settings-section">
              <div className="settings-section-heading">
                <h2 ref={accountHeading} tabIndex={-1}>
                  {t("settings.account")}
                </h2>
              </div>

              <div className="settings-group">
                <h3 className="settings-group-label">
                  {t("settings.account_profile")}
                </h3>
                <div
                  className="settings-identity-row"
                  data-session-state={account.state}
                >
                  <span
                    className="settings-avatar"
                    data-avatar-icon="person"
                    aria-hidden="true"
                  >
                    <AccountAvatarIcon />
                  </span>
                  <div className="settings-identity-copy">
                    <strong title={accountIdentityTitle}>
                      {accountIdentityTitle}
                    </strong>
                    {authenticated ? (
                      <div className="settings-identity-meta">
                        {account.emailHint &&
                        account.emailHint !== accountIdentityTitle ? (
                          <span title={account.emailHint}>
                            {account.emailHint}
                          </span>
                        ) : null}
                        {account.phoneHint &&
                        account.phoneHint !== accountIdentityTitle ? (
                          <span title={account.phoneHint}>
                            {account.phoneHint}
                          </span>
                        ) : null}
                      </div>
                    ) : (
                      <span>{accountIdentityBody}</span>
                    )}
                  </div>
                  {authenticated &&
                  account.summary.usageEligibility !== "disabled" ? (
                    <AccountRecharge
                      disabled={disabled || accountDisabled}
                      onRecharge={onOpenRecharge}
                    />
                  ) : null}
                  {account.actions.cancel ? (
                    <Button
                      className="settings-identity-action"
                      variant="secondary"
                      size="sm"
                      disabled={cancelDisabled}
                      onClick={onCancel}
                    >
                      {t("common.cancel")}
                    </Button>
                  ) : account.actions.retry ||
                    account.actions.login ||
                    account.actions.clear ? (
                    <div className="settings-identity-action settings-identity-actions">
                      {account.actions.retry ? (
                        <Button
                          variant="secondary"
                          size="sm"
                          disabled={disabled || accountDisabled}
                          onClick={onRetryRefresh}
                        >
                          {t(
                            authenticated
                              ? "account.retry_refresh"
                              : "account.retry_now",
                          )}
                        </Button>
                      ) : null}
                      {account.actions.login ? (
                        <Button
                          variant="secondary"
                          size="sm"
                          disabled={disabled || accountDisabled}
                          onClick={onBeginLogin}
                        >
                          {t(
                            account.state === "signed_out"
                              ? "account.login"
                              : "account.login_again",
                          )}
                        </Button>
                      ) : null}
                      {account.actions.clear ? (
                        <Button
                          variant="secondary"
                          size="sm"
                          disabled={disabled || accountDisabled}
                          onClick={onLogout}
                        >
                          {t("account.clear_residue")}
                        </Button>
                      ) : null}
                    </div>
                  ) : null}
                </div>
              </div>

              {accountFeedback}
              {accountDiagnostics}

              {authenticated && (
                <AccountUsageSummary
                  summary={account.summary}
                  disabled={disabled || accountDisabled}
                  onRefresh={onRefreshAccountSummary}
                />
              )}

              {account.actions.logout && (
                <div className="settings-group">
                  <AlertDialog.Root>
                    <AlertDialog.Trigger
                      render={
                        <Button variant="danger" size="lg" className="w-full" />
                      }
                      disabled={disabled || accountDisabled}
                    >
                      {t("account.logout")}
                    </AlertDialog.Trigger>
                    <SignOutConfirmation
                      disabled={disabled || accountDisabled}
                      stopTargets={metaskStopTargets}
                      onLogout={onLogout}
                    />
                  </AlertDialog.Root>
                </div>
              )}
            </section>
          )}

          {activeSection === "models" && (
            <section id="settings-models" className="settings-section">
              <div className="settings-section-heading">
                <h2 ref={modelsHeading} tabIndex={-1}>
                  {t("settings.models")}
                </h2>
              </div>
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
            </section>
          )}
        </div>
      </div>
    </div>
  );
}
