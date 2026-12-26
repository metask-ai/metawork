import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type RefObject,
  type SetStateAction,
} from "react";
import type {
  AppSnapshot,
  FilePreviewLoadOptions,
  MediaTarget,
  TaskView,
} from "../../../contracts/contracts.ts";
import {
  AttachmentCleanupError,
  type AddSource,
  type AddView,
  type AttachmentAddOperation,
} from "../../../services/attachment-receive.ts";
import type { BridgeClient } from "../../../services/client.ts";
import {
  useHostClient,
  useHostSession,
} from "../../../services/react/host.tsx";
import { navigationStore } from "../../../stores/navigation.ts";
import { useStore } from "../../../stores/react/use-store.ts";
import { AttachmentRemovalCoordinator } from "../attachment-removal.ts";
import type { ConversationFile } from "../conversation-files.ts";
import { remainingAttachmentFiles } from "../drafts.ts";
import { draftWithAttachments, type ComposerDraft } from "../slash.ts";
import type { ComposerDrafts } from "./drafts.ts";

/**
 * The Host requests the Composer's attachments send: adds and
 * releases in `metawork.attachments`, thumbnails and the viewer tier in
 * `metawork.media`, and the files dropped on the window.
 */
type AttachmentHost = Pick<
  BridgeClient,
  "attachments" | "media" | "onFileDrop" | "available"
>;

function errorText(error: unknown) {
  return error instanceof Error ? error.message : String(error);
}

/** A sent message's record, as far as its draft's attachments go. */
export type LocalDraftRecord = {
  operationId: string;
  generation: string;
  reusableDraft?: boolean;
  draft: ComposerDraft;
};

/** Who is looking at the draft: an action's result lands only if it still is. */
export type DraftAudience = {
  scope: string;
  generation: string;
  route: string;
  settingsOpen: boolean;
  searchOpen: boolean;
};

export type ComposerAttachmentsInput = {
  snapshot: AppSnapshot;
  activeTask: TaskView | null;
  newTaskDraftActive: boolean;
  drafts: ComposerDrafts;
  audience: RefObject<DraftAudience>;
  /** The connection's generation now, for the continuations after an await. */
  generationNow: { readonly current: string };
  taskCanCompose: boolean;
  taskMutationDisabled: boolean;
  /**
   * The sent messages' records: a rejected one keeps its draft's attachments
   * until new files are added. The submission holds them
   * (hooks/submission.ts).
   */
  submissions: {
    current(): readonly LocalDraftRecord[];
    /** Drops the attachments from these records' drafts. */
    stripAttachments(operationIds: ReadonlySet<string>): void;
  };
};

/**
 * The files a Composer draft holds: adding them from the
 * picker, a paste, a drop or a conversation file; removing one; what is in
 * flight and what went wrong; the thumbnails and the viewer tier.
 */
export function useComposerAttachments(input: ComposerAttachmentsInput) {
  const {
    snapshot,
    activeTask,
    newTaskDraftActive,
    taskCanCompose,
    taskMutationDisabled,
    submissions,
  } = input;
  const {
    taskDrafts,
    newTaskDrafts,
    newTaskDraftId,
    composerDraftRef,
    composerDraftScope,
    composerDraftScopeRef,
  } = input.drafts;
  const attachmentAudience = input.audience;
  const bridgeGenerationRef = input.generationNow;
  const client: AttachmentHost = useHostClient();
  const {
    generation: bridgeGeneration,
    unavailable: bridgeUnavailable,
    retry: retryViewSynchronization,
  } = useHostSession();
  const {
    place: { route, settingsOpen, searchOpen },
  } = useStore(navigationStore);
  const [attachmentView, setAttachmentView] = useState<AddView | null>(null);
  const [attachmentRemoving, setAttachmentRemoving] = useState(false);
  const attachmentRemoval = useRef(
    new AttachmentRemovalCoordinator(setAttachmentRemoving),
  );
  const attachmentBusy = attachmentView !== null || attachmentRemoving;
  const referenceCheck = useRef<AbortController | null>(null);
  const [checkingReferences, setCheckingReferences] = useState(false);
  const [attachmentError, setAttachmentErrorState] = useState<string | null>(
    null,
  );
  /// Counts each reason the Composer was given to show, so an action that
  /// added through it can tell whether its failure was already explained.
  const attachmentErrorReports = useRef(0);
  const setAttachmentError = useCallback(
    (value: SetStateAction<string | null>) => {
      if (typeof value === "string") attachmentErrorReports.current += 1;
      setAttachmentErrorState(value);
    },
    [],
  );
  const attachmentBusyRef = useRef(false);
  const attachmentOperation = useRef<{
    cancelled: boolean;
    add: AttachmentAddOperation;
    scope: string;
    pendingFiles: { name: string; size?: number }[];
  } | null>(null);
  const droppedAttachmentHandlerRef = useRef<(paths: string[]) => void>(
    () => undefined,
  );
  const loadAttachmentThumbnail = useCallback(
    (target: MediaTarget, options?: FilePreviewLoadOptions) =>
      client.media.thumbnail(target, options),
    [client],
  );
  const loadAttachmentPreview = useCallback(
    (target: MediaTarget, options?: FilePreviewLoadOptions) =>
      client.media.preview(target, options),
    [client],
  );
  useLayoutEffect(() => {
    attachmentRemoval.current.resetGeneration(bridgeGeneration);
  }, [bridgeGeneration]);
  useLayoutEffect(() => {
    const removal = attachmentRemoval.current;
    return () => removal.dispose();
  }, []);
  useEffect(() => setAttachmentError(null), [composerDraftScope]);
  useLayoutEffect(
    () => () => {
      referenceCheck.current?.abort();
      const operation = attachmentOperation.current;
      if (!operation) return;
      operation.cancelled = true;
      void operation.add.cancel().catch(() => undefined);
    },
    [composerDraftScope, bridgeGeneration, route, settingsOpen, searchOpen],
  );
  const previousBridgeGeneration = useRef(bridgeGeneration);
  useEffect(() => {
    const previous = previousBridgeGeneration.current;
    previousBridgeGeneration.current = bridgeGeneration;
    if (previous === "0" || previous === bridgeGeneration) return;
    taskDrafts.invalidateAttachments();
    newTaskDrafts.invalidateAttachments();
    setAttachmentError(null);
  }, [
    bridgeGeneration,
    newTaskDrafts.invalidateAttachments,
    taskDrafts.invalidateAttachments,
  ]);
  async function releaseRejectedDraftAttachments(
    entries: readonly LocalDraftRecord[],
    generation: string,
  ) {
    const attachments = entries.flatMap((entry) =>
      entry.generation === generation && entry.draft.kind === "multimodal"
        ? entry.draft.attachments
        : [],
    );
    await Promise.all(
      attachments.map((attachment) =>
        client.attachments.release(attachment.token).catch(() => undefined),
      ),
    );
  }

  async function addAttachments(
    source: AddSource = { kind: "picker" },
    reference?: { file: ConversationFile; detail: string },
    signal?: AbortSignal,
  ) {
    if (signal?.aborted) return;
    const requestedAudience = attachmentAudience.current;
    if (attachmentBusyRef.current || attachmentRemoval.current.busy) {
      setAttachmentError("input_busy");
      return;
    }
    if (
      bridgeUnavailable ||
      !snapshot.capabilities.attachments.enabled ||
      !taskCanCompose
    ) {
      setAttachmentError("input_unavailable");
      return;
    }
    const requestedScope = composerDraftScopeRef.current;
    const requestedGeneration = bridgeGenerationRef.current;
    const target = newTaskDraftActive ? newTaskDrafts : taskDrafts;
    const targetId = newTaskDraftActive
      ? newTaskDraftId
      : (activeTask?.id ?? null);
    const requestedDraft = target.currentDraft(targetId);
    if (!requestedDraft) return;
    if (
      reference &&
      requestedDraft.kind === "multimodal" &&
      requestedDraft.attachments.some(
        (item) => item.reference?.key === reference.file.key,
      )
    )
      return true;
    const maxFiles = snapshot.capabilities.attachments.maxFiles;
    const remainingFiles = remainingAttachmentFiles(requestedDraft, maxFiles);
    const selectedCount =
      source.kind === "file_bytes"
        ? source.files.length
        : source.kind === "native_paths"
          ? source.paths.length
          : null;
    if (
      remainingFiles === 0 ||
      (selectedCount !== null && selectedCount > remainingFiles)
    ) {
      setAttachmentError("too_many_files");
      return;
    }
    let add: AttachmentAddOperation;
    try {
      add = client.attachments.add(async () => {
        if (requestedGeneration !== bridgeGenerationRef.current) return;
        taskDrafts.invalidateAttachments();
        newTaskDrafts.invalidateAttachments();
        await retryViewSynchronization({
          replaceConnection: true,
          expectedGeneration: requestedGeneration,
        });
      }, remainingFiles);
    } catch (error) {
      setAttachmentError(errorText(error));
      return;
    }
    const pendingFiles =
      source.kind === "file_bytes"
        ? source.files.map(({ name, size }) => ({ name, size }))
        : source.kind === "native_paths"
          ? source.paths.map((path) => ({
              name: path.split(/[\\/]/).pop() ?? "",
            }))
          : [];
    const operation = {
      cancelled: false,
      add,
      scope: requestedScope,
      pendingFiles,
    };
    const abort = () => {
      operation.cancelled = true;
      void add.cancel().catch(() => {});
    };
    signal?.addEventListener("abort", abort, { once: true });
    attachmentOperation.current = operation;
    attachmentBusyRef.current = true;
    setAttachmentView("adding");
    setAttachmentError(null);
    const currentOperation = () =>
      attachmentOperation.current === operation &&
      composerDraftScopeRef.current === requestedScope &&
      bridgeGenerationRef.current === requestedGeneration &&
      !operation.cancelled &&
      requestedAudience === attachmentAudience.current;
    try {
      // Ready grants from rejected sends yield when the user adds new files.
      const rejectedDrafts = submissions
        .current()
        .filter(
          (entry) =>
            entry.reusableDraft &&
            entry.generation === requestedGeneration &&
            entry.draft.kind === "multimodal",
        );
      if (rejectedDrafts.length > 0) {
        const ids = new Set(rejectedDrafts.map((entry) => entry.operationId));
        submissions.stripAttachments(ids);
        await releaseRejectedDraftAttachments(
          rejectedDrafts,
          requestedGeneration,
        );
        if (!currentOperation()) return;
      }
      const result = await add.run(source, (view) => {
        if (attachmentOperation.current === operation) setAttachmentView(view);
      });
      if (result.status === "cancelled") return;
      if (result.status === "rejected") {
        if (
          attachmentOperation.current === operation &&
          composerDraftScopeRef.current === requestedScope &&
          (result.reason === "cleanup_failed" || !operation.cancelled)
        )
          setAttachmentError(result.reason);
        return;
      }
      const current = target.currentDraft(targetId);
      if (!currentOperation() || !current) {
        const cleanup = await add.cancel();
        if (
          cleanup.status === "cleanup_failed" &&
          composerDraftScopeRef.current === requestedScope
        )
          setAttachmentError("cleanup_failed");
        return;
      }
      if (
        result.attachments.length > remainingAttachmentFiles(current, maxFiles)
      ) {
        const cleanup = await add.cancel();
        if (currentOperation())
          setAttachmentError(
            cleanup.status === "cleanup_failed"
              ? "cleanup_failed"
              : "too_many_files",
          );
        return;
      }
      const next: ComposerDraft = draftWithAttachments(
        current,
        reference
          ? result.attachments.map((item) => ({
              ...item,
              reference: {
                key: reference.file.key,
                detail: reference.detail,
                target:
                  source.kind === "workspace_file" ? source.target : undefined,
              },
            }))
          : result.attachments,
      );
      const handedOff = add.handoff(() => {
        if (!currentOperation() || !target.commitDraft(targetId, next))
          return false;
        composerDraftRef.current = next;
        return true;
      });
      if (!handedOff) {
        const cleanup = await add.cancel();
        if (
          cleanup.status === "cleanup_failed" &&
          composerDraftScopeRef.current === requestedScope
        )
          setAttachmentError("cleanup_failed");
      }
      return handedOff;
    } catch (error) {
      if (!(error instanceof AttachmentCleanupError) && currentOperation())
        setAttachmentError(errorText(error));
    } finally {
      signal?.removeEventListener("abort", abort);
      if (attachmentOperation.current === operation) {
        attachmentOperation.current = null;
        attachmentBusyRef.current = false;
        setAttachmentView(null);
        setAttachmentError((reason) =>
          reason === "input_busy" ? null : reason,
        );
      }
    }
  }
  droppedAttachmentHandlerRef.current = (paths) => {
    if (
      paths.length === 0 ||
      route !== "workbench" ||
      settingsOpen ||
      searchOpen
    )
      return;
    void addAttachments({ kind: "native_paths", paths });
  };
  useEffect(() => {
    if (!client.available()) return;
    return client.onFileDrop((paths) => {
      droppedAttachmentHandlerRef.current(paths);
    });
  }, [bridgeGeneration]);
  /**
   * `choosingModel`: what holds the Task is only a model or effort choice, which
   * may wait for the Host for seconds. The draft's files are none of its.
   */
  async function removeAttachment(token: string, choosingModel = false) {
    if (
      attachmentBusyRef.current ||
      bridgeUnavailable ||
      !taskCanCompose ||
      (taskMutationDisabled && !choosingModel)
    )
      return;
    const target = newTaskDraftActive ? newTaskDrafts : taskDrafts;
    const targetId = newTaskDraftActive
      ? newTaskDraftId
      : (activeTask?.id ?? null);
    const requestedAudience = attachmentAudience.current;
    await attachmentRemoval.current.remove({
      generation: bridgeGenerationRef.current,
      targetId,
      token,
      target: {
        currentDraft: target.currentDraft,
        commitDraft: (id, next) => {
          if (!target.commitDraft(id, next)) return false;
          composerDraftRef.current = next;
          setAttachmentError(null);
          return true;
        },
      },
      release: (value) => client.attachments.release(value),
      unconfirmed: () => {
        if (attachmentAudience.current === requestedAudience)
          setAttachmentError("release_unconfirmed");
      },
      recover: async (generation) => {
        if (generation !== bridgeGenerationRef.current) return;
        taskDrafts.invalidateAttachments();
        newTaskDrafts.invalidateAttachments();
        await retryViewSynchronization({
          replaceConnection: true,
          expectedGeneration: generation,
        });
      },
    });
  }
  /**
   * The acceptance hub's step: the drafts of Tasks no longer listed, and
   * not kept for a Task about to be, go; the attachments they held are
   * released. It stays the same function while the draft store does.
   */
  const pruneDrafts = useCallback(
    (keep: readonly string[]) => {
      const discardedAttachments = taskDrafts.pruneDrafts(keep);
      for (const attachment of discardedAttachments)
        void client.attachments
          .release(attachment.token)
          .catch(() => undefined);
    },
    [client, taskDrafts.pruneDrafts],
  );
  /** How this connection takes files, read as a drop arrives. */
  const attachmentInputMode = () => client.attachments.inputMode;
  return {
    attachmentInputMode,
    pruneDrafts,
    attachmentView,
    attachmentRemoving,
    attachmentRemoval,
    attachmentBusy,
    referenceCheck,
    checkingReferences,
    setCheckingReferences,
    attachmentError,
    setAttachmentError,
    attachmentErrorReports,
    attachmentBusyRef,
    attachmentOperation,
    loadAttachmentThumbnail,
    loadAttachmentPreview,
    releaseRejectedDraftAttachments,
    addAttachments,
    removeAttachment,
  };
}
