import { useCallback, useMemo, useRef, useState, type RefObject } from "react";
import type {
  AppSnapshot,
  ApprovalMode,
  HandoffSource,
  InboxMessage,
  InboxTaskView,
  ModelRef,
  NewTaskModelSelectionIntent,
  TaskCreateReason,
  TaskRunInput,
  WorkspaceView,
} from "../../../contracts/contracts.ts";
import type { WireOriginalMessage } from "../../../contracts/drafts.ts";
import { useI18n, type MessageId } from "../../../i18n/context.ts";
import type { BridgeClient } from "../../../services/client.ts";
import {
  useHostClient,
  useHostSession,
} from "../../../services/react/host.tsx";
import {
  handoffDraftKey,
  handoffRecord,
  matchingDrafts,
  newHandoffDraft,
  restoredHandoffDraft,
  type HandoffDraft,
} from "../../../stores/handoff-drafts.ts";
import { snapshotStore } from "../../../stores/snapshot.ts";
import { newComposerOperationId } from "../drafts.ts";
import type { HostDraftStore } from "../host-drafts.ts";
import {
  composerDraftUnsent,
  composerDraftWithinLimits,
  runInputSkill,
  type ComposerDraft,
} from "../slash.ts";
import type { DraftAudience } from "./attachments.ts";
import type { ComposerDrafts } from "./drafts.ts";
import type { ComposerNavigation, ComposerSubmission } from "./submission.ts";

/** The Host requests the handoff sends itself. */
type HandoffHost = {
  tasks: Pick<BridgeClient["tasks"], "create" | "reconcileHandoff">;
} & Pick<BridgeClient, "readInboxTask">;

function mutationReasonMessageId(reason: TaskCreateReason): MessageId {
  return `mutation.reason.${reason}`;
}

/**
 * What a handoff's draft sends: its own content, with the inbox message
 * quoted when the person keeps it. Null when the two are too long together.
 */
export function handoffInput(
  draft: ComposerDraft,
  originalMessage?: WireOriginalMessage,
) {
  if (!originalMessage?.included) return draft;
  const quoting = {
    ...draft,
    quotes: [
      { source: "inbox" as const, text: originalMessage.text },
      ...draft.quotes,
    ],
  };
  return composerDraftWithinLimits(quoting) ? quoting : null;
}

export type HandoffDraftInput = {
  /** The drafts the Host keeps for this page (app/host-drafts.ts). */
  draftStore: HostDraftStore;
  /** The inbox account the snapshot shows. */
  accountScope: string | null;
  newTaskDraftActive: boolean;
};

/**
 * Which inbox handoff the new task's draft shows, if any, and what is in
 * flight for it. The handoff's draft has its own slot, so
 * `useComposerDrafts` holds this to know which draft shows.
 */
export function useHandoffDraft(input: HandoffDraftInput) {
  const { draftStore, accountScope, newTaskDraftActive } = input;
  const [handoffId, setHandoffId] = useState<string | null>(null);
  const [handoffNotice, setHandoffNotice] = useState<MessageId | null>(null);
  const handoffRequest = useRef<string | null>(null);
  const [handoffBusy, setHandoffBusy] = useState(false);
  const handoffDrafts = useMemo(
    () =>
      draftStore
        .handoffRecords()
        .map(({ operationId, record }) =>
          restoredHandoffDraft(
            operationId,
            draftStore.storeIdentity ?? "",
            record,
          ),
        ),
    // The store's version names every change to its records.
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [draftStore, draftStore.version],
  );
  const handoff = newTaskDraftActive
    ? handoffDrafts.find(
        (d) => d.operationId === handoffId && d.source.account === accountScope,
      )
    : undefined;
  const handoffLocked = Boolean(handoff?.pendingWorkspace || handoffBusy);
  return {
    draftStore,
    handoffId,
    setHandoffId,
    handoffNotice,
    setHandoffNotice,
    handoffRequest,
    handoffBusy,
    setHandoffBusy,
    handoffDrafts,
    /** The handoff the new task's draft shows. */
    handoff,
    /** A creation is in flight or its outcome is unknown. */
    handoffLocked,
  };
}

export type ComposerHandoffInput = {
  /** The snapshot the App renders: the inbox's binding. */
  snapshot: AppSnapshot;
  newTaskDraftActive: boolean;
  drafts: ComposerDrafts;
  /** The connection's generation now, for the continuations after an await. */
  generationNow: { readonly current: string };
  /** Who is looking at the draft (hooks/attachments.ts). */
  audience: RefObject<DraftAudience>;
  submission: ComposerSubmission;
  /** The new task draft's choices, which a handoff sets. */
  setNewTaskApprovalOverride(mode: ApprovalMode | null): void;
  setNewTaskRequestedModel(model: ModelRef | null): void;
  navigation: ComposerNavigation;
};

/** One handoff's creation, from `submitRun`, once its draft was admitted. */
export type HandoffCreation = {
  input: TaskRunInput;
  scope: string;
  generation: string;
  workspace: WorkspaceView | undefined;
  intent: NewTaskModelSelectionIntent | null;
  approvalMode: ApprovalMode;
};

/**
 * The inbox handoff in the new task's draft: a new task's
 * draft with a source. The inbox's controls start and resume it; this
 * writes its record, creates its Task with the source, checks a creation
 * whose outcome was lost, and moves its draft to the Task it made.
 */
export function useComposerHandoff(input: ComposerHandoffInput) {
  const { snapshot, submission, navigation } = input;
  const {
    taskDrafts,
    newTaskDrafts,
    composerDraftScope,
    composerDraftScopeRef,
  } = input.drafts;
  const {
    draftStore,
    handoffId,
    setHandoffId,
    handoffNotice,
    setHandoffNotice,
    handoffRequest,
    handoffBusy,
    setHandoffBusy,
    handoffDrafts,
    handoff,
    handoffLocked,
  } = input.drafts.handoffDraft;
  const { t } = useI18n();
  const client: HandoffHost = useHostClient();
  const { refresh: refreshSnapshot } = useHostSession();
  const bridgeGenerationRef = input.generationNow;
  const attachmentAudience = input.audience;
  function rememberHandoff(draft: HandoffDraft) {
    draftStore.set(
      { kind: "handoff", operationId: draft.operationId },
      handoffRecord(draft),
    );
  }
  const verifyDraftAliases = useCallback(
    (source: HandoffSource, storeId: string, title: string) => {
      try {
        const saved = draftStore
          .handoffRecords()
          .map(({ operationId, record }) =>
            restoredHandoffDraft(
              operationId,
              draftStore.storeIdentity ?? "",
              record,
            ),
          );
        for (const draft of matchingDrafts(
          saved,
          source.account,
          storeId,
          source.referenced,
          source.canonical,
        )) {
          if (draft.pendingWorkspace) continue;
          const aliases = [
            ...new Set([...draft.aliases, source.referenced, source.canonical]),
          ];
          if (
            aliases.length === draft.aliases.length &&
            draft.source.canonical === source.canonical &&
            draft.title === title
          )
            continue;
          rememberHandoff({
            ...draft,
            title,
            aliases,
            source: { ...draft.source, canonical: source.canonical },
          });
        }
      } catch {
        setHandoffNotice("handoff.store_failed");
      }
    },
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [draftStore],
  );
  /**
   * The Composer's part of showing a handoff's draft: no draft waits for a
   * Task any more, and the draft's choices are the handoff's. The App
   * closes the inbox's Task and shows the new task's draft with it.
   */
  function show(draft: HandoffDraft) {
    submission.forgetDraftSource();
    setHandoffNotice(null);
    setHandoffId(draft.operationId);
    input.setNewTaskApprovalOverride(null);
    input.setNewTaskRequestedModel(draft.model);
  }
  /** Starts a handoff's draft for an inbox Task; `open` shows it. */
  function start(
    source: HandoffSource,
    storeId: string,
    task: InboxTaskView,
    message: InboxMessage | undefined,
    open: (draft: HandoffDraft) => void,
  ) {
    const { draft, originalMessage } = newHandoffDraft(
      newComposerOperationId(),
      source,
      storeId,
      task.name,
      message,
    );
    try {
      const initial = {
        kind: "text" as const,
        text: t("handoff.task_prompt", { id: source.canonical }),
        quotes: [],
      };
      if (!composerDraftWithinLimits(initial)) {
        setHandoffNotice("handoff.prompt_too_long");
        return;
      }
      rememberHandoff(draft);
      newTaskDrafts.startDraft(
        handoffDraftKey(draft.operationId),
        initial,
        originalMessage,
      );
      open(draft);
    } catch {
      setHandoffNotice("handoff.store_failed");
    }
  }
  async function finishDraftCreation(
    draft: HandoffDraft,
    id: string,
    recovered: boolean,
  ) {
    const key = handoffDraftKey(draft.operationId);
    // A recovery transfers the unsent input only to an empty composer, so
    // the Task's own draft is read before it is compared.
    if (recovered) await taskDrafts.loadDraft(id);
    const recoveredInput = recovered
      ? handoffInput(
          newTaskDrafts.getDraft(key),
          newTaskDrafts.originalMessage(key),
        )
      : null;
    // If both drafts have edits, leave the source available for explicit use.
    const keepSource =
      recovered &&
      (!recoveredInput || composerDraftUnsent(taskDrafts.getDraft(id)));
    // The Task's draft is on disk before the handoff's slot and its record
    // go: until then they are the only copy that outlives this window.
    const saved =
      keepSource ||
      !recoveredInput ||
      (await taskDrafts.persistDraft(id, recoveredInput).catch(() => false));
    if (!keepSource && saved) {
      newTaskDrafts.discardDraft(key);
      draftStore.set({ kind: "handoff", operationId: draft.operationId }, null);
    }
    setHandoffId(null);
    setHandoffNotice(
      recovered && !recoveredInput
        ? "handoff.quote_failed"
        : keepSource
          ? "handoff.both_drafts"
          : !saved
            ? "handoff.store_failed"
            : recovered
              ? "handoff.recovered"
              : null,
    );
    submission.retainTask(id);
    submission.forgetDraftSource();
    navigation.selectTaskWhenListed(id);
    navigation.showWorkbench();
    void refreshSnapshot().catch(() => undefined);
  }
  async function reconcileDraft() {
    if (!handoff || !handoff.pendingWorkspace || handoffRequest.current) return;
    const draft = handoff;
    const generation = bridgeGenerationRef.current;
    const scope = composerDraftScope;
    const binding = snapshot.inbox.binding;
    handoffRequest.current = draft.operationId;
    setHandoffBusy(true);
    try {
      const id = await client.tasks.reconcileHandoff({
        operationId: draft.operationId,
        storeId: draft.storeId,
        source: { ...draft.source, binding },
      });
      if (
        generation !== bridgeGenerationRef.current ||
        snapshotStore.get()?.inbox.accountScope !== draft.source.account ||
        composerDraftScopeRef.current !== scope ||
        attachmentAudience.current.route !== "workbench"
      )
        return;
      if (id) await finishDraftCreation(draft, id, true);
      else {
        rememberHandoff({ ...draft, pendingWorkspace: null });
        setHandoffNotice("handoff.not_created");
      }
    } catch {
      setHandoffNotice("handoff.pending");
    } finally {
      handoffRequest.current = null;
      setHandoffBusy(false);
    }
  }
  /**
   * Creates the handoff's Task with its source: its MetaTeam task is read
   * again, its record is marked pending on disk first, and its draft moves
   * to the Task. Resolves with the Task its message then goes to, or null
   * when nothing more is sent.
   */
  async function create(request: HandoffCreation): Promise<string | null> {
    const {
      input: runInput,
      generation,
      scope,
      workspace: composerWorkspace,
      intent,
      approvalMode: newTaskApprovalMode,
    } = request;
    if (!handoff) return null;
    if (
      !composerWorkspace ||
      !intent ||
      handoff.pendingWorkspace ||
      handoffRequest.current
    )
      return null;
    handoffRequest.current = handoff.operationId;
    setHandoffBusy(true);
    let issued = false;
    const binding = snapshot.inbox.binding;
    const current = () =>
      bridgeGenerationRef.current === generation &&
      composerDraftScopeRef.current === scope &&
      snapshotStore.get()?.inbox.binding === binding &&
      snapshotStore.get()?.inbox.accountScope === handoff.source.account &&
      attachmentAudience.current.route === "workbench";
    try {
      const detail = await client.readInboxTask(
        binding,
        handoff.source.referenced,
      );
      if (!current()) return null;
      if (
        detail.state !== "ready" ||
        !detail.task?.canLink ||
        detail.task.id !== handoff.source.canonical
      ) {
        setHandoffNotice("handoff.stale");
        return null;
      }
      const source = {
        ...handoff.source,
        binding,
        canonical: detail.task.id,
      };
      const pending = {
        ...handoff,
        source,
        aliases: [...new Set([...handoff.aliases, source.canonical])],
        model: intent.targetModelRef,
        pendingWorkspace: composerWorkspace.id,
      };
      // The pending mark is on disk before the creation goes out, so a
      // restart reconciles it instead of creating the Task twice.
      if (
        !(await draftStore.persist(
          { kind: "handoff", operationId: pending.operationId },
          handoffRecord(pending),
        ))
      ) {
        if (current()) setHandoffNotice("handoff.store_failed");
        return null;
      }
      issued = true;
      const created = await client.tasks.create(
        {
          kind: "manual",
          workspaceId: composerWorkspace.id,
          expectedWorkspaceEpoch: composerWorkspace.epoch,
        },
        intent,
        runInputSkill(runInput)?.catalogRevision ?? null,
        runInputSkill(runInput)?.selectionRevision ?? null,
        newTaskApprovalMode,
        composerWorkspace.projectEntry ? composerWorkspace.id : null,
        {
          source,
          storeId: pending.storeId,
          operationId: pending.operationId,
        },
      );
      if (!created.accepted) {
        rememberHandoff({ ...pending, pendingWorkspace: null });
        if (current())
          setHandoffNotice(mutationReasonMessageId(created.reason));
        return null;
      }
      if (!current()) return null;
      const taskId = created.taskId;
      await finishDraftCreation(pending, taskId, Boolean(created.existing));
      if (created.existing) return null;
      return taskId;
    } catch {
      if (current())
        setHandoffNotice(issued ? "handoff.pending" : "handoff.unavailable");
      return null;
    } finally {
      handoffRequest.current = null;
      setHandoffBusy(false);
    }
  }
  /** Writes a model into the handoff's record; false if it failed. */
  function rememberModel(model: ModelRef) {
    if (!handoff) return true;
    try {
      rememberHandoff({ ...handoff, model });
      return true;
    } catch {
      setHandoffNotice("handoff.store_failed");
      return false;
    }
  }
  /** Leaves the handoff's draft for another (navigation). */
  function leave() {
    setHandoffId(null);
    setHandoffNotice(null);
  }
  const originalMessage = handoff
    ? newTaskDrafts.originalMessage(handoffDraftKey(handoff.operationId))
    : undefined;
  /** Quotes the original message in what is sent, or stops quoting it. */
  function includeQuote(included: boolean) {
    if (!handoff || !originalMessage) return;
    newTaskDrafts.setOriginalMessage(handoffDraftKey(handoff.operationId), {
      ...originalMessage,
      included,
    });
    setHandoffNotice(null);
  }
  return {
    /** The handoff drafts the Host keeps, for the inbox's controls. */
    drafts: handoffDrafts,
    /** The handoff the new task's draft shows. */
    current: handoff,
    handoffId,
    notice: handoffNotice,
    busy: handoffBusy,
    locked: handoffLocked,
    originalMessage,
    verifyAliases: verifyDraftAliases,
    show,
    start,
    create,
    reconcile: reconcileDraft,
    rememberModel,
    leave,
    includeQuote,
  };
}

export type ComposerHandoff = ReturnType<typeof useComposerHandoff>;
