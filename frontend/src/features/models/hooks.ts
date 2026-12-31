import { useEffect, useMemo, useRef, useState, type RefObject } from "react";
import type {
  AppSnapshot,
  ModelRef,
  ModelsView,
  ProviderCreateResult,
  ReasoningEffort,
  ReasoningEffortResult,
  TaskReasoningEffortResult,
} from "../../contracts/contracts.ts";
import type { MessageId } from "../../i18n/context.ts";
import type { BridgeClient } from "../../services/client.ts";
import type { ModelRequests } from "../../services/requests/models.ts";
import {
  useHostCommand,
  useHostCommandPending,
} from "../../services/react/host-command.ts";
import { useHostClient, useHostSession } from "../../services/react/host.tsx";
import {
  settledValue,
  StaleHostCommandError,
} from "../../services/react/settled-value.ts";
import type {
  CustomModelEditInput,
  CustomModelEditResult,
} from "./custom-model-edit.ts";
import {
  attentionStatus,
  type FeedbackToken,
  type ShellStatus,
  type StatusAudience,
} from "../../stores/feedback-state.ts";
import {
  customModelsUnavailableNotice,
  modelSetupNotice,
  signInBanner,
  supportsCustomProviders,
  type ModelSetupNotice,
  type SignInBanner,
} from "../../stores/model-setup.ts";
import type { ShellRoute } from "../../stores/navigation.ts";
import {
  readyModelOptions,
  type NewTaskModelOption,
  type NewTaskModelSelectionState,
} from "../../stores/new-task-model-selection.ts";
import { snapshotStore } from "../../stores/snapshot.ts";
import { editCustomModel } from "./edit-custom-model.ts";

/**
 * The operation feedback: an operation begins pending and
 * settles with its result. The feedback store's writer, which only the app
 * layer holds (R8), is handed in.
 */
export type ModelFeedback = {
  begin(source: string, audience: StatusAudience): FeedbackToken;
  settle(
    token: FeedbackToken,
    status: ShellStatus | null,
    diagnosticSecurityEpoch?: string,
  ): void;
};

function errorText(error: unknown) {
  return error instanceof Error ? error.message : String(error);
}

/** The Host requests of the models: the narrow port this feature uses. */
type ModelsHost = Pick<BridgeClient, "models">;

/**
 * The model configuration's commands, for the views that offer them. Each
 * answers once the committed view is read. A command the Host refused
 * answers `false`; one that failed, or that the session could not take,
 * rejects; one whose answer arrives in a newer generation rejects with
 * StaleHostCommandError, which the view shows nothing for. A provider
 * create answers its receipt: the source an accepted one committed and the
 * security epoch the Host answered in.
 */
export type ModelConfiguration = {
  /** Asks for the catalog again, with its feedback. */
  refreshCatalog(): void;
  createCustomProvider: (
    input: Parameters<ModelRequests["createCustomProvider"]>[0],
  ) => Promise<ProviderCreateResult>;
  createBuiltinProvider: (
    input: Parameters<ModelRequests["createBuiltinProvider"]>[0],
  ) => Promise<ProviderCreateResult>;
  /** Edits a user-added model as `models`, the view shown, has it. */
  saveCustomModel(
    models: ModelsView,
    input: CustomModelEditInput,
  ): Promise<CustomModelEditResult>;
  removeCustomModel(
    providerId: string,
    providerRevision: string,
    catalogGeneration: string,
    modelId: string,
  ): Promise<boolean>;
  testCustomModel(
    providerId: string,
    revision: string,
    modelId: string,
    sourceGeneration: string,
    catalogGeneration: string,
  ): Promise<boolean>;
};

/**
 * The model configuration commands: user-added providers and models and the
 * catalog refresh. One at a time,
 * under the shared key `models.configuration`, which the Settings page, the
 * model setup and the composer observe; useHostCommand owns their
 * generation checks. Each command, accepted or not, failed or not, awaits
 * the committed view in its generation before it answers.
 */
export function useModelConfiguration(
  feedback: ModelFeedback,
  /** The connection's generation now, for an edit that sends several commands. */
  generationNow: { readonly current: string },
): ModelConfiguration {
  const client: ModelsHost = useHostClient();
  const { refresh } = useHostSession();
  const command = useHostCommand<{ accepted: boolean; errorCode: string }>({
    exclusive: true,
    refresh: true,
    refreshOnError: true,
  });

  function run<R extends { accepted: boolean; errorCode: string }>(
    invoke: () => Promise<R>,
  ) {
    return command.run(invoke, { key: "models.configuration" });
  }
  /** A command whose answer a view awaits. */
  async function configure(
    invoke: () => Promise<{ accepted: boolean; errorCode: string }>,
  ) {
    return (await settledValue(run(invoke))).accepted;
  }

  return {
    refreshCatalog() {
      // The feedback begins before the command is asked for, so a refresh
      // the session cannot take, or that another configuration command
      // holds back, shows that it failed. One that ends in a newer
      // generation settles nothing: the feedback was reset with it.
      const token = feedback.begin("models:catalog", { scope: "execution" });
      void run(() => client.models.refreshCatalog()).then((outcome) => {
        if (outcome.kind === "stale") return;
        feedback.settle(
          token,
          outcome.kind === "settled" && outcome.value.accepted
            ? null
            : attentionStatus("model_setup.catalog_failed", {
                scope: "execution",
              }),
        );
      });
    },
    createCustomProvider: (input) =>
      settledValue(run(() => client.models.createCustomProvider(input))),
    createBuiltinProvider: (input) =>
      settledValue(run(() => client.models.createBuiltinProvider(input))),
    async saveCustomModel(models, input) {
      let outcome: CustomModelEditResult = {
        accepted: false,
        applied: [],
        source: null,
        modelId: input.modelId,
        reviewRequired: true,
      };
      // The edit sends nothing in a newer generation than it began in. In its
      // own it waits: a key that is new to the Host empties the view, and
      // nothing is ready until the next one is read.
      const generation = generationNow.current;
      const checkGeneration = () => {
        if (generationNow.current !== generation)
          throw new StaleHostCommandError();
      };
      const inGeneration = async <R>(call: () => Promise<R>) => {
        checkGeneration();
        const result = await call();
        checkGeneration();
        return result;
      };
      await settledValue(
        run(async () => {
          outcome = await editCustomModel(
            {
              updateCustomProvider: (provider) =>
                inGeneration(() =>
                  client.models.updateCustomProvider(provider),
                ),
              replaceCustomProviderCredential: (...credential) =>
                inGeneration(() =>
                  client.models.replaceCustomProviderCredential(...credential),
                ),
              replaceCustomModel: (model) =>
                inGeneration(() => client.models.replaceCustomModel(model)),
            },
            models,
            async () => {
              await inGeneration(refresh);
              return snapshotStore.get()?.models ?? null;
            },
            input,
          );
          return {
            accepted: outcome.accepted,
            errorCode: outcome.accepted ? "none" : "invalid_provider",
          };
        }),
      );
      return outcome;
    },
    removeCustomModel: (
      providerId,
      providerRevision,
      catalogGeneration,
      modelId,
    ) =>
      configure(() =>
        client.models.removeCustomModel({
          selection: { sourceId: providerId, modelId },
          expectedProviderRevision: providerRevision,
          expectedCatalogGeneration: catalogGeneration,
        }),
      ),
    testCustomModel: (
      providerId,
      revision,
      modelId,
      sourceGeneration,
      catalogGeneration,
    ) =>
      configure(() =>
        client.models.testCustomModel(
          providerId,
          revision,
          modelId,
          sourceGeneration,
          catalogGeneration,
        ),
      ),
  };
}

/** The model the composer shows, as far as its effort choice reads it. */
type EffortModel = Pick<
  NewTaskModelOption,
  "selectionId" | "modelRef" | "reasoningEffort"
>;

/** Why an effort was not set, in the words of the menu it was chosen in. */
function effortRefusal(
  result: ReasoningEffortResult | TaskReasoningEffortResult,
): MessageId | null {
  if (result.accepted) return null;
  switch ("reason" in result ? result.reason : result.errorCode) {
    case "unavailable":
    case "model_selection_changed":
      return "model_picker.effort_unavailable";
    case "read_failed":
      return "model_picker.effort_read_failed";
    case "model_changed":
      return "mutation.reason.model_changed";
    case "persistence_outcome_unknown":
      return "model_picker.effort_unconfirmed";
    case "task_unavailable":
      return "mutation.reason.task_unavailable";
    case "history_busy":
      return "model_picker.effort_history_busy";
    case "history_unconfirmed":
      return "model_picker.effort_history_unconfirmed";
    case "approval_mode_changing":
      return "model_picker.effort_approval_changing";
    default:
      return "model_picker.effort_not_saved";
  }
}

type EffortHost = {
  models: Pick<BridgeClient["models"], "setReasoningEffort">;
  tasks: Pick<BridgeClient["tasks"], "setReasoningEffort">;
};

/**
 * The reasoning effort of the model the composer shows, for the Task shown
 * or, without one, for the new Tasks to come: one choice at a
 * time in a generation, with its feedback. A result or a
 * failure awaits the committed view in its generation before it shows; one
 * that ends in a newer generation shows nothing, and a choice can be made
 * at once in the new one.
 */
export function useReasoningEffort() {
  const client: EffortHost = useHostClient();
  const command = useHostCommand<
    ReasoningEffortResult | TaskReasoningEffortResult
  >({
    exclusive: true,
    refresh: true,
    refreshOnError: true,
  });
  async function select(
    option: EffortModel | undefined,
    effort: ReasoningEffort,
    taskId: string | null,
  ) {
    if (!option?.reasoningEffort) return;
    const audience: StatusAudience =
      taskId === null ? { scope: "execution" } : { scope: "task", taskId };
    await command.run(
      (): Promise<ReasoningEffortResult | TaskReasoningEffortResult> =>
        taskId === null
          ? client.models.setReasoningEffort(option.modelRef, effort)
          : client.tasks.setReasoningEffort(taskId, option.modelRef, effort),
      {
        // One choice for a Task at a time, its model's included.
        key: taskId === null ? undefined : `task:${taskId}`,
        feedback: {
          source:
            taskId === null
              ? `model-effort:${option.selectionId}`
              : `task-model:${taskId}`,
          audience,
          settle: (result) => {
            if (result.kind === "failed")
              return attentionStatus(
                "model_picker.effort_not_saved",
                audience,
                {
                  diagnostic: errorText(result.error),
                },
              );
            const refusal = effortRefusal(result.value);
            return refusal && attentionStatus(refusal, audience);
          },
        },
      },
    );
  }
  return { pending: command.pending, select };
}

/** What the model setup reads from where the person is and what they hold. */
export type ModelSetupInput<Draft> = {
  /** The snapshot the App shows. */
  snapshot: AppSnapshot;
  newTaskModel: NewTaskModelSelectionState;
  /** The model the person asked for in the New task draft, if any. */
  requestedModel: ModelRef | null;
  newTaskDraftActive: boolean;
  route: ShellRoute;
  settingsOpen: boolean;
  searchOpen: boolean;
  confirmDelete: boolean;
  /** The composer's draft: one with content defers the introduction. */
  draft: Draft;
  draftHasContent: (draft: Draft) => boolean;
  /** Whether the Host has recorded the introduction as handled, as far as known. */
  introduced: boolean;
  /** Has the Host record the introduction as handled. */
  recordIntroduction: () => void;
  /** Where focus returns when nothing else had it as setup opened. */
  composer: RefObject<HTMLElement | null>;
};

/** The model setup: its notices and the introduction dialog. */
export type ModelSetup = {
  /** The introduction dialog is asked open. */
  open: boolean;
  /** Shown over the New task draft in the workbench, nothing over it. */
  dialogOpen: boolean;
  /** Where focus returns when the dialog closes. */
  returnFocus: RefObject<HTMLElement | null>;
  /** The account or the model configuration has a command in flight. */
  disabled: boolean;
  customProvidersAvailable: boolean;
  /** Why the New task draft cannot use a model yet, and what to do. */
  notice: ModelSetupNotice | null;
  noticeDisabled: boolean;
  /**
   * The sign-in notice, in place of the sign-in and authorizing notices,
   * or after the person's own sign-in failed with no Metask model needed.
   */
  signInBanner: SignInBanner | null;
  /** Hides the sign-in notice of the failed sign-in it names, this session. */
  dismissSignInBanner(attemptId: string): void;
  /** Why user-added models are unavailable, when they are. */
  customModelsNotice: ModelSetupNotice | null;
  customModelsNoticeDisabled: boolean;
  /** Opens the introduction, returning focus where it was. */
  openSetup(): void;
  /** Ends the introduction: recorded as handled, and closed. */
  finish(): void;
  /** Closes the introduction without recording it. */
  hide(): void;
};

/**
 * The model setup of the New task draft: the notice that says why no model
 * can be used yet, and the introduction dialog, which opens on its own once
 * for a signed-out person with nothing configured when nothing else holds
 * their attention, and is recorded as handled by the Host.
 */
export function useModelSetup<Draft>(
  input: ModelSetupInput<Draft>,
): ModelSetup {
  const {
    snapshot,
    newTaskModel,
    requestedModel,
    newTaskDraftActive,
    route,
    settingsOpen,
    searchOpen,
    confirmDelete,
    draft,
    draftHasContent,
  } = input;
  const { unavailable } = useHostSession();
  const accountBusy = useHostCommandPending("account");
  const accountCancelBusy = useHostCommandPending("account.cancel");
  const configurationBusy = useHostCommandPending("models.configuration");
  const [open, setOpen] = useState(false);
  // The failed sign-in whose notice the person dismissed, this session.
  const [dismissedAttempt, setDismissedAttempt] = useState<string | null>(null);
  // Handled in this window before the Host has recorded it.
  const [dismissed, setDismissed] = useState(false);
  const returnFocus = useRef<HTMLElement | null>(null);
  const [composing, setComposing] = useState(false);
  // The Host keeps whether the introduction was handled. Until it answers,
  // the introduction does not open on its own.
  const handled = dismissed || input.introduced;
  const hasReadyModels = useMemo(
    () =>
      [...snapshot.models.providers, ...snapshot.models.customProviders].some(
        (provider) =>
          readyModelOptions(snapshot.models, provider.id).length > 0,
      ),
    [snapshot.models],
  );
  const customProvidersAvailable = supportsCustomProviders({
    management: snapshot.capabilities.customProviderManagement,
    secretCapture: snapshot.capabilities.customProviderSecretCapture,
    modelTest: snapshot.capabilities.customModelTest,
  });
  const notice =
    unavailable || !newTaskDraftActive
      ? null
      : modelSetupNotice({
          account: snapshot.account,
          models: snapshot.models,
          admission: snapshot.newTaskAdmission,
          selected:
            newTaskModel.intent?.targetModelRef ??
            requestedModel ??
            snapshot.models.defaultSelection,
          valid: newTaskModel.valid,
          locked: newTaskModel.vipLock !== null,
          hasReadyModels,
          customProvidersAvailable,
          schedulesAvailable:
            snapshot.capabilities.scheduledTasks ||
            snapshot.capabilities.scheduledTaskRecoveryAvailable,
        });
  const customModelsNotice =
    unavailable || !newTaskDraftActive || notice?.reason === "persistence"
      ? null
      : customModelsUnavailableNotice(snapshot.models);
  const banner = unavailable
    ? null
    : signInBanner(snapshot.account, notice, dismissedAttempt);
  function remember() {
    if (handled) return;
    setDismissed(true);
    input.recordIntroduction();
  }
  function finish() {
    remember();
    setOpen(false);
  }
  function openSetup() {
    returnFocus.current =
      document.activeElement instanceof HTMLElement &&
      document.activeElement !== document.body
        ? document.activeElement
        : input.composer.current;
    setOpen(true);
  }
  useEffect(() => {
    const start = () => setComposing(true);
    const end = () => setComposing(false);
    document.addEventListener("compositionstart", start);
    document.addEventListener("compositionend", end);
    return () => {
      document.removeEventListener("compositionstart", start);
      document.removeEventListener("compositionend", end);
    };
  }, []);
  useEffect(() => {
    if (unavailable) return;
    if (hasReadyModels || newTaskModel.valid) {
      remember();
      // Available alternatives suppress automatic onboarding; they do not
      // dismiss a dialog the user opened to resolve an unusable selection.
      if (newTaskModel.valid && open) setOpen(false);
      return;
    }
    if (
      handled ||
      open ||
      route !== "workbench" ||
      !newTaskDraftActive ||
      settingsOpen ||
      searchOpen ||
      confirmDelete ||
      accountBusy ||
      configurationBusy ||
      composing ||
      draftHasContent(draft) ||
      document.querySelector(
        '[role="dialog"], [role="alertdialog"], [role="menu"]',
      ) ||
      snapshot.account.state !== "signed_out" ||
      (snapshot.account.errorCode !== "none" &&
        snapshot.account.errorCode !== "user_cancelled") ||
      snapshot.models.customProviders.length > 0 ||
      snapshot.capabilities.scheduledTaskRecoveryAvailable ||
      requestedModel !== null ||
      (notice?.action !== "start" && notice?.action !== "login")
    )
      return;
    openSetup();
  }, [
    unavailable,
    hasReadyModels,
    newTaskModel.valid,
    handled,
    open,
    route,
    newTaskDraftActive,
    settingsOpen,
    searchOpen,
    confirmDelete,
    accountBusy,
    configurationBusy,
    composing,
    draft,
    snapshot.account.state,
    snapshot.account.errorCode,
    snapshot.models.customProviders.length,
    snapshot.capabilities.scheduledTaskRecoveryAvailable,
    requestedModel,
    notice?.action,
  ]);
  return {
    open,
    dialogOpen:
      open &&
      route === "workbench" &&
      newTaskDraftActive &&
      !settingsOpen &&
      !searchOpen &&
      !unavailable,
    returnFocus,
    disabled: accountBusy || configurationBusy,
    customProvidersAvailable,
    notice,
    noticeDisabled:
      unavailable ||
      accountBusy ||
      configurationBusy ||
      accountCancelBusy ||
      (notice?.action === "confirm" && !snapshot.account.actions.retry),
    customModelsNotice,
    customModelsNoticeDisabled: unavailable || configurationBusy,
    signInBanner: banner,
    dismissSignInBanner: setDismissedAttempt,
    openSetup,
    finish,
    hide: () => setOpen(false),
  };
}
