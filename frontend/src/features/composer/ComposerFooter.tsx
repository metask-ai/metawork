import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type ClipboardEvent,
  type RefObject,
  type ReactNode,
} from "react";

import type {
  InputDelivery,
  MediaTarget,
  ReasoningEffort,
  SkillCatalogView,
  TaskView,
  TaskGoalView,
} from "../../contracts/contracts.ts";
import { maxDerivedSourceBytes } from "../../contracts/contracts.ts";
import { maxMessageQuotes } from "../../contracts/message-quotes.ts";
import { Composer } from "../../components/ai/index.ts";
import { Popover } from "../../components/ui/popover.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { Button } from "../../components/ui/button.tsx";
import {
  Textarea,
  useAutosizeTextarea,
} from "../../components/ui/textarea.tsx";
import { useI18n, type MessageId } from "../../i18n/context.ts";
import { ConversationFilePicker } from "./ConversationFilePicker.tsx";
import type { ConversationFile } from "./conversation-files.ts";
import { ComposerAddMenu } from "./ComposerAddMenu.tsx";
import type { QuoteNotice } from "./hooks/quotes.ts";
import { DraftQuoteCard } from "../../components/QuoteCard.tsx";
import {
  AttachmentThumbnail,
  type AttachmentThumbnailLoader,
} from "../../components/AttachmentThumbnail.tsx";
import {
  ModelSelector,
  type ModelMenuActions,
  type MembershipPage,
  type ModelSelectorOption,
} from "./ModelSelector.tsx";
import { SlashMenu, slashOptionId } from "./SlashMenu.tsx";
import {
  composerDraftHasContent,
  composerDraftText,
  composerInsertsQueued,
  composerDraftWithinLimits,
  draftSkillProblem,
  draftSkillSelection,
  draftWithSkillCandidate,
  draftWithoutSkill,
  emptyComposerDraft,
  reviewSkillDraft,
  parseSlashInput,
  resolveSlashCandidates,
  type ComposerDraft,
  type ComposerAttachment,
  type SlashCandidate,
  type SlashCommandName,
  type SlashCommandState,
} from "./slash.ts";
import {
  goalTagText,
  goalWords,
  parseGoalCommand,
  sentTextDraft,
  withGoalWords,
  type GoalCommand,
  type GoalNote,
} from "../../contracts/goal-command.ts";
import type { GoalAction } from "./GoalLine.tsx";
import { WorkspaceContextSelector } from "./WorkspaceContextSelector.tsx";
import { useComposerKeyboard } from "./useComposerKeyboard.ts";
import { desktopPlatform } from "../../platform/keyboard.ts";

export type ComposerInputHistory = {
  load: () => Promise<readonly string[]>;
  currentDraft: () => ComposerDraft | null;
  commitDraft: (draft: ComposerDraft) => boolean;
};

function canEnterInputHistory(draft: ComposerDraft) {
  return (
    draft.kind === "text" &&
    draft.text === "" &&
    draft.quotes.length === 0 &&
    !draft.attachmentsReloadRequired
  );
}

function formatAttachmentSize(value: string) {
  const bytes = Number(value);
  if (!Number.isSafeInteger(bytes) || bytes <= 0) return value;
  if (bytes < 1_000) return `${bytes} B`;
  if (bytes < 1_000_000) return `${Math.ceil(bytes / 1_000)} KB`;
  return `${(bytes / 1_000_000).toFixed(1)} MB`;
}

/// The viewer tier shows an original past the WebView limits as a fit of it,
/// but derives nothing past its own ceiling: a larger image keeps its
/// thumbnail and offers no entry rather than an entry that is certain to fail.
function attachmentViewable(attachment: ComposerAttachment) {
  return BigInt(attachment.sizeBytes) <= BigInt(maxDerivedSourceBytes);
}

function attachmentTypeLabel(
  attachment: ComposerAttachment,
  t: ReturnType<typeof useI18n>["t"],
) {
  return t(
    attachment.kind === "image"
      ? "attachment.type.image"
      : "attachment.type.file",
  );
}

function attachmentErrorMessage(reason: string): MessageId {
  const messages: Record<string, MessageId> = {
    unsupported_type: "attachment.error.unsupported_type",
    file_too_large: "attachment.error.file_too_large",
    too_many_files: "attachment.error.too_many_files",
    staging_capacity: "attachment.error.staging_capacity",
    read_failed: "attachment.error.read_failed",
    file_changed: "attachment.error.file_changed",
    reference_unavailable: "attachment.error.reference_unavailable",
    shutting_down: "attachment.error.shutting_down",
    invalid_transfer: "attachment.error.invalid_transfer",
    stale_transfer: "attachment.error.stale_transfer",
    input_busy: "attachment.error.input_busy",
    input_unavailable: "attachment.error.input_unavailable",
    cleanup_failed: "attachment.error.cleanup_failed",
    release_unconfirmed: "attachment.error.release_unconfirmed",
  };
  return messages[reason] ?? "attachment.error.generic";
}

export function ComposerFooter({
  contextHeader,
  sourceQuote = null,
  textareaRef,
  approvalModeControl,
  contextUsage,
  archived,
  closing,
  unavailable,
  unavailableReason,
  draft,
  draftScope = "",
  inputHistory,
  attachmentsEnabled,
  attachmentMaxFileBytes,
  attachmentBusy,
  pendingFiles = [],
  attachmentActionsDisabled = false,
  attachmentCancelling = false,
  attachmentRemoving = false,
  attachmentError,
  quoteNotice = null,
  attachmentModelWarning,
  loadAttachmentThumbnail,
  securityEpoch,
  onOpenAttachment,
  skillCatalog,
  slashCommands,
  composeDisabled,
  canSubmit,
  placeholder,
  runInFlight,
  accessRequired,
  workspaceLabel,
  workspaceTitle,
  workspaceDiagnostic,
  workspaceNotice,
  workspaceOptions,
  selectedWorkspaceOptionId,
  workspaceEditable,
  workspaceSelectionPending = false,
  modelLabel,
  modelTriggerRef,
  modelMenuActions,
  membership,
  modelOptions,
  selectedModelId,
  modelEditable,
  modelSelectionDisabled,
  modelSelectionPending,
  modelContextTitle,
  modelNotice,
  connectionNotice,
  actionDisabled,
  stopAction,
  stopDisabled,
  onDraftChange,
  onChooseAttachments,
  referenceFiles,
  onChooseReference,
  onLoadEarlierFiles,
  loadingEarlierFiles,
  onDropFiles,
  onPasteImages,
  onCancelAttachments,
  onRemoveAttachment,
  onSubmit,
  onInsertQueued,
  queue,
  queueing = false,
  sendDisabledReason,
  onStop,
  onSlashCommand,
  goal,
  goalContinues,
  onGoalControl,
  onRefreshSkillCatalog,
  onOpenConnectors,
  onConfirmAccess,
  onSelectWorkspace,
  onSelectModel,
  onModelMenuShownChange,
  reasoningEffortPending = false,
  onSelectReasoningEffort,
}: {
  contextHeader?: ReactNode;
  /** The inbox message a handoff quotes, shown as the draft's first quote. */
  sourceQuote?: { text: string; onRemove: () => void } | null;
  textareaRef: RefObject<HTMLTextAreaElement | null>;
  approvalModeControl?: ReactNode;
  /** The Task's context usage, shown beside the model it is measured by. */
  contextUsage?: ReactNode;
  archived: boolean;
  closing: boolean;
  unavailable: boolean;
  unavailableReason: TaskView["continuationUnavailableReason"];
  draft: ComposerDraft;
  draftScope?: string;
  inputHistory?: ComposerInputHistory;
  attachmentsEnabled: boolean;
  attachmentMaxFileBytes: string;
  attachmentBusy: boolean;
  pendingFiles?: readonly { name: string; size?: number }[];
  attachmentActionsDisabled?: boolean;
  attachmentCancelling?: boolean;
  attachmentRemoving?: boolean;
  attachmentError: string | null;
  /** What came of adding quotes from the conversation. */
  quoteNotice?: QuoteNotice | null;
  attachmentModelWarning: "image" | null;
  skillCatalog: SkillCatalogView;
  slashCommands: readonly SlashCommandState[];
  composeDisabled: boolean;
  canSubmit: boolean;
  /** Said by the empty input instead of its own. */
  placeholder?: string;
  runInFlight: boolean;
  accessRequired: boolean;
  workspaceLabel: string;
  workspaceTitle: string;
  workspaceDiagnostic?: string;
  workspaceNotice?: ReactNode;
  workspaceOptions: {
    id: string;
    label: string;
    triggerLabel?: string;
    authorization:
      "available" | "removing" | "reauthorization_required" | "checking";
    disabled?: boolean;
  }[];
  selectedWorkspaceOptionId: string;
  workspaceEditable: boolean;
  workspaceSelectionPending?: boolean;
  modelLabel: string | null;
  modelTriggerRef?: RefObject<HTMLButtonElement | null>;
  modelOptions: ModelSelectorOption[];
  modelMenuActions?: ModelMenuActions;
  membership?: MembershipPage;
  selectedModelId: string;
  modelEditable: boolean;
  modelSelectionDisabled: boolean;
  modelSelectionPending: boolean;
  modelContextTitle?: string;
  modelNotice?: ReactNode;
  /**
   * The connection's notice. While it shows, nothing else here can be acted
   * on, so it takes the model notice's place.
   */
  connectionNotice?: ReactNode;
  actionDisabled: boolean;
  stopAction: "run" | "compact" | null;
  stopDisabled: boolean;
  onDraftChange: (value: ComposerDraft) => void;
  onChooseAttachments: () => void;
  referenceFiles?: () => ConversationFile[];
  onChooseReference?: (file: ConversationFile, detail: string) => void;
  onLoadEarlierFiles?: () => void;
  loadingEarlierFiles?: boolean;
  onDropFiles?: (files: File[]) => void;
  onPasteImages?: (files: File[]) => void;
  onCancelAttachments?: () => void;
  onRemoveAttachment: (token: string) => void;
  loadAttachmentThumbnail?: AttachmentThumbnailLoader<MediaTarget>;
  /// The security epoch the staged thumbnails were checked under. A newer one
  /// revokes them, so each chip asks for its thumbnail again.
  securityEpoch?: string;
  /// Absent for an attachment whose original the viewer tier cannot read, so
  /// no chip offers an entry that is certain to fail.
  onOpenAttachment?: (
    attachment: ComposerAttachment,
    opener: HTMLButtonElement,
  ) => void;
  onSubmit: (delivery: InputDelivery) => void;
  /** Inserts the first insertable queued message when the draft is empty. */
  onInsertQueued?: () => void;
  /** The Task's queue, shown right above the composer. */
  queue?: ReactNode;
  /** A Run is running: Enter queues the message for the next one. */
  queueing?: boolean;
  sendDisabledReason?: MessageId;
  onStop: () => void;
  onSlashCommand: (command: Exclude<SlashCommandName, "goal">) => void;
  goal: TaskGoalView | null;
  /** Whether "continue" has the goal go on now. */
  goalContinues: boolean;
  onGoalControl: (action: GoalAction) => Promise<boolean>;
  onRefreshSkillCatalog: () => void;
  onOpenConnectors?: () => void;
  onConfirmAccess: () => void;
  onSelectWorkspace: (workspaceId: string) => void;
  onSelectModel: (id: string) => void;
  onModelMenuShownChange?: (shown: boolean) => void;
  reasoningEffortPending?: boolean;
  onSelectReasoningEffort?: (effort: ReasoningEffort) => void;
}) {
  const { t } = useI18n();
  const [referenceScope, setReferenceScope] = useState<string | null>(null);
  /// The `@` that opened the picker: typed like any other character, removed
  /// once a file is chosen in its place, kept when the picker is dismissed.
  /// `typed` is false between the key and the text change that inserts it.
  const referenceTrigger = useRef<{
    scope: string;
    offset: number;
    typed: boolean;
  } | null>(null);
  useEffect(() => {
    setReferenceScope(null);
    referenceTrigger.current = null;
  }, [draftScope, composeDisabled, attachmentActionsDisabled]);
  function openReferencePicker() {
    referenceTrigger.current = null;
    setReferenceScope(draftScope);
  }
  function chooseReference(file: ConversationFile, detail: string) {
    const trigger = referenceTrigger.current;
    referenceTrigger.current = null;
    if (
      trigger?.typed &&
      trigger.scope === draftScope &&
      inputText[trigger.offset] === "@"
    ) {
      updateInput(
        inputText.slice(0, trigger.offset) +
          inputText.slice(trigger.offset + 1),
      );
      window.requestAnimationFrame(() =>
        textareaRef.current?.setSelectionRange(trigger.offset, trigger.offset),
      );
    }
    onChooseReference?.(file, detail);
  }
  const [menuDismissed, setMenuDismissed] = useState(false);
  const [activeCandidateKey, setActiveCandidateKey] = useState<string | null>(
    null,
  );
  const [fileDragActive, setFileDragActive] = useState(false);
  const historyBrowse = useRef<{
    scope: string;
    draft: ComposerDraft;
    initialDraft: ComposerDraft;
    entries: readonly string[] | null;
    index: number;
  } | null>(null);
  const [historyRead, setHistoryRead] = useState<"loading" | "failed" | null>(
    null,
  );
  const historyAvailable = Boolean(inputHistory) && !composeDisabled;
  useEffect(() => {
    const browse = historyBrowse.current;
    if (
      !browse ||
      !historyAvailable ||
      browse.scope !== draftScope ||
      // Another key can advance the owned draft before this effect runs.
      browse.draft !== inputHistory?.currentDraft()
    ) {
      historyBrowse.current = null;
      setHistoryRead(null);
    }
  }, [draft, draftScope, historyAvailable]);
  useEffect(
    () => () => {
      historyBrowse.current = null;
    },
    [],
  );
  const composerShellRef = useRef<HTMLDivElement>(null);
  /** Where the caret goes once a tag took the words before it. */
  const placeCaret = useRef<number | null>(null);
  const attachmentButtonRef = useRef<HTMLButtonElement>(null);
  const onDropFilesRef = useRef(onDropFiles);
  onDropFilesRef.current = onDropFiles;
  const attachmentRemoveRefs = useRef(new Map<string, HTMLElement>());
  const pendingAttachmentFocusRef = useRef<{
    scope: string;
    removedToken: string;
    adjacentToken: string | null;
  } | null>(null);
  const text = composerDraftText(draft);
  const selectedSkill = draftSkillSelection(draft);
  // The draft keeps the command; the input shows it as a tag.
  const goalText = selectedSkill ? null : goalWords(text);
  const inputText = goalText ?? text;
  const selectedSkillDescription = selectedSkill
    ? skillCatalog.skills.find(
        (skill) => skill.skillId === selectedSkill.skillId,
      )?.description
    : undefined;
  // A draft with attachments or quotes discovers only Skills: a Command acts
  // on the Task and would leave them behind.
  const skillsOnlySlash =
    draft.kind === "multimodal" || draft.quotes.length > 0;
  const slashInput = useMemo(
    () =>
      draft.kind === "text" || (draft.kind === "multimodal" && !draft.skill)
        ? parseSlashInput(draft.text)
        : null,
    [draft],
  );
  const fileDropEnabled =
    attachmentsEnabled &&
    !composeDisabled &&
    !attachmentActionsDisabled &&
    !attachmentBusy;
  const draftProblem = draftSkillProblem(draft, skillCatalog);

  const draftWithinLimits = composerDraftWithinLimits(draft);
  const goalCommand = selectedSkill ? null : parseGoalCommand(text);
  const shownDraft = useRef({ draft, scope: draftScope });
  shownDraft.current = { draft, scope: draftScope };
  const [goalNote, setGoalNote] = useState<{
    text: string;
    note: GoalNote;
  } | null>(null);
  const sendEnabled =
    goalCommand && goalCommand.kind !== "set"
      ? !composeDisabled &&
        !attachmentActionsDisabled &&
        // The tag and the words under it say what is missing.
        !(goalText !== null && goalCommand.kind === "empty")
      : canSubmit &&
        !attachmentBusy &&
        slashInput === null &&
        draftWithinLimits;
  const hasDraft = composerDraftHasContent(draft);
  const submitPrimary = (delivery: InputDelivery = "next_run") => {
    const input = textareaRef.current;
    if (input && !input.disabled) input.focus({ preventScroll: true });
    if (goalCommand && goalCommand.kind !== "set")
      void runGoalCommand(goalCommand.kind);
    else onSubmit(delivery);
  };
  /** Does what a `/goal` that sends nothing asks for, or says why not. */
  const runGoalCommand = async (kind: Exclude<GoalCommand["kind"], "set">) => {
    const note = async (): Promise<GoalNote | null> => {
      if (kind !== "end" && kind !== "resume") return kind;
      if (!goal || (kind === "resume" && goal.state === "done")) return "none";
      if (kind === "resume" && !goalContinues)
        return goal.state === "active" || goal.state === "files"
          ? "active"
          : runInFlight || queueing
            ? "busy"
            : goal.state === "ask" || goal.state === "declined"
              ? "waiting"
              : "unfinished";
      return (await onGoalControl(kind)) ? null : "failed";
    };
    const problem = await note();
    if (problem) setGoalNote({ text, note: problem });
    // What else the draft holds is still to be sent, and so is anything
    // written since, here or for another Task.
    const now = shownDraft.current;
    if (
      !problem &&
      now.scope === draftScope &&
      now.draft.kind !== "skill" &&
      now.draft.text === text
    )
      onDraftChange({ ...now.draft, text: "" });
  };
  const removeTag = () => {
    if (selectedSkill) onDraftChange(draftWithoutSkill(draft));
    else {
      placeCaret.current = 0;
      updateText(inputText);
    }
    textareaRef.current?.focus({ preventScroll: true });
  };
  const chooseGoal = () => {
    placeCaret.current = textareaRef.current?.selectionStart ?? 0;
    if (goalText === null) updateText(goalTagText + inputText);
    setGoalChosen((value) => value + 1);
  };
  const candidates = useMemo(
    () =>
      slashInput
        ? resolveSlashCandidates({
            input: slashInput,
            commands: slashCommands,
            catalog: skillCatalog,
            skillsOnly: skillsOnlySlash,
          })
        : [],
    [skillCatalog, slashCommands, slashInput, skillsOnlySlash],
  );
  const activeCandidate =
    candidates.find((candidate) => candidate.key === activeCandidateKey) ??
    candidates.find((candidate) => candidate.enabled) ??
    null;

  const keyboard = useComposerKeyboard({
    draftScope,
    sendEnabled,
    stopAction,
    stopDisabled,
    onStop,
    slash: {
      open: Boolean(slashInput && !menuDismissed),
      canChoose: Boolean(activeCandidate?.enabled),
      move: moveActive,
      choose: () => {
        if (activeCandidate) chooseCandidate(activeCandidate);
      },
      dismiss: () => setMenuDismissed(true),
    },
    onSubmit: submitPrimary,
    onInsertQueued:
      composerInsertsQueued(draft) && !composeDisabled && !actionDisabled
        ? onInsertQueued
        : undefined,
    onNavigateHistory: navigateInputHistory,
    onRemoveTag:
      (selectedSkill || goalText !== null) && !composeDisabled
        ? removeTag
        : undefined,
  });
  const composing = keyboard.composing;
  const menuOpen = Boolean(slashInput && !menuDismissed && !composing);
  const showStop = Boolean(stopAction) && !hasDraft && !composing;
  const refreshCatalogRef = useRef(onRefreshSkillCatalog);
  refreshCatalogRef.current = onRefreshSkillCatalog;
  useEffect(() => {
    if (menuOpen) refreshCatalogRef.current();
  }, [menuOpen, draftScope]);

  useEffect(() => {
    const shell = composerShellRef.current;
    if (!menuOpen || !shell) return;
    const onPointerDown = (event: PointerEvent) => {
      if (!event.composedPath().includes(shell)) setMenuDismissed(true);
    };
    shell.ownerDocument.addEventListener("pointerdown", onPointerDown, true);
    return () =>
      shell.ownerDocument.removeEventListener(
        "pointerdown",
        onPointerDown,
        true,
      );
  }, [menuOpen]);

  useEffect(() => {
    if (!fileDropEnabled) setFileDragActive(false);
    let depth = 0;
    const hasFiles = (event: DragEvent) =>
      event.dataTransfer?.types.includes("Files") ?? false;
    const onDragEnter = (event: DragEvent) => {
      if (!hasFiles(event)) return;
      event.preventDefault();
      depth += 1;
      if (fileDropEnabled) setFileDragActive(true);
    };
    const onDragOver = (event: DragEvent) => {
      if (!hasFiles(event)) return;
      event.preventDefault();
      if (event.dataTransfer) event.dataTransfer.dropEffect = "copy";
    };
    const clear = (event: DragEvent) => {
      if (!hasFiles(event) && event.type !== "dragend") return;
      event.preventDefault();
      depth = 0;
      setFileDragActive(false);
    };
    const onDragLeave = (event: DragEvent) => {
      if (!hasFiles(event)) return;
      event.preventDefault();
      depth = Math.max(0, depth - 1);
      if (depth === 0) setFileDragActive(false);
    };
    const onDrop = (event: DragEvent) => {
      clear(event);
      if (fileDropEnabled && event.dataTransfer?.files.length)
        onDropFilesRef.current?.(Array.from(event.dataTransfer.files));
    };
    document.addEventListener("dragenter", onDragEnter);
    document.addEventListener("dragover", onDragOver);
    document.addEventListener("dragleave", onDragLeave);
    document.addEventListener("drop", onDrop);
    document.addEventListener("dragend", clear);
    return () => {
      document.removeEventListener("dragenter", onDragEnter);
      document.removeEventListener("dragover", onDragOver);
      document.removeEventListener("dragleave", onDragLeave);
      document.removeEventListener("drop", onDrop);
      document.removeEventListener("dragend", clear);
    };
  }, [fileDropEnabled]);

  const chooseCandidate = useCallback(
    (candidate: SlashCandidate) => {
      if (!candidate.enabled) return;
      if (candidate.kind === "skill") {
        placeCaret.current = 0;
        onDraftChange(draftWithSkillCandidate(draft, candidate));
      } else if (candidate.name === "goal") {
        placeCaret.current = 0;
        if (draft.kind !== "skill")
          onDraftChange({ ...draft, text: goalTagText });
      } else {
        onDraftChange(emptyComposerDraft());
        onSlashCommand(candidate.name);
      }
      setMenuDismissed(false);
      setActiveCandidateKey(null);
    },
    [draft, onDraftChange, onSlashCommand],
  );

  const tag = selectedSkill ? "skill" : goalText !== null ? "goal" : null;
  const [goalChosen, setGoalChosen] = useState(0);
  useLayoutEffect(() => {
    const caret = placeCaret.current;
    placeCaret.current = null;
    if (caret === null) return;
    const input = textareaRef.current;
    input?.focus({ preventScroll: true });
    input?.setSelectionRange(caret, caret);
  }, [tag, goalChosen, textareaRef]);

  useEffect(() => {
    const pending = pendingAttachmentFocusRef.current;
    if (!pending) return;
    if (pending.scope !== draftScope) {
      pendingAttachmentFocusRef.current = null;
      return;
    }
    if (attachmentBusy) return;
    if (
      draft.kind === "multimodal" &&
      draft.attachments.some(
        (attachment) => attachment.token === pending.removedToken,
      )
    )
      return;
    const frame = window.requestAnimationFrame(() => {
      if (pendingAttachmentFocusRef.current !== pending) return;
      const target = pending.adjacentToken
        ? attachmentRemoveRefs.current.get(pending.adjacentToken)
        : attachmentButtonRef.current;
      if (target && !target.hasAttribute("disabled")) target.focus();
      pendingAttachmentFocusRef.current = null;
    });
    return () => window.cancelAnimationFrame(frame);
  }, [draft, draftScope, attachmentBusy]);

  useAutosizeTextarea(textareaRef, inputText);

  function moveActive(direction: 1 | -1) {
    const enabled = candidates.filter((candidate) => candidate.enabled);
    if (enabled.length === 0) return;
    const current = enabled.findIndex(
      (candidate) => candidate.key === activeCandidate?.key,
    );
    const next =
      current < 0 ? 0 : (current + direction + enabled.length) % enabled.length;
    const key = enabled[next].key;
    setActiveCandidateKey(key);

    const option = textareaRef.current?.ownerDocument.getElementById(
      slashOptionId(key),
    );
    const menu = option?.closest<HTMLElement>(".slash-menu");
    if (!option || !menu) return;
    const bounds = option.getBoundingClientRect();
    const top = menu.getBoundingClientRect().top + menu.clientTop;
    const bottom = top + menu.clientHeight;
    if (bounds.top < top) menu.scrollTop += bounds.top - top;
    else if (bounds.bottom > bottom) menu.scrollTop += bounds.bottom - bottom;
  }

  function navigateInputHistory(direction: -1 | 1): boolean {
    if (!inputHistory || composeDisabled) return false;
    // Read the owner's ref: an external commit may precede its React render.
    const current = inputHistory.currentDraft();
    let browse = historyBrowse.current;
    if (browse && (browse.scope !== draftScope || browse.draft !== current)) {
      historyBrowse.current = null;
      setHistoryRead(null);
      return false;
    }
    if (!browse) {
      if (!current || direction !== -1 || !canEnterInputHistory(current))
        return false;
      // An uncached draft is decoded afresh on each owner read. Pin this empty
      // object through the normal write path before awaiting history.
      if (!inputHistory.commitDraft(current)) return false;
      const request = {
        scope: draftScope,
        draft: current,
        initialDraft: current,
        entries: null as readonly string[] | null,
        index: 0,
      };
      historyBrowse.current = request;
      setHistoryRead("loading");
      void inputHistory.load().then(
        (entries) => {
          if (
            historyBrowse.current !== request ||
            inputHistory.currentDraft() !== request.draft
          )
            return;
          setHistoryRead(null);
          if (!entries.length) {
            historyBrowse.current = null;
            return;
          }
          request.entries = [...entries];
          request.index = entries.length - 1;
          const next: ComposerDraft = {
            kind: "text",
            text: sentTextDraft(entries[request.index]!),
            quotes: [],
          };
          request.draft = next;
          if (!inputHistory.commitDraft(next)) historyBrowse.current = null;
        },
        () => {
          if (historyBrowse.current !== request) return;
          historyBrowse.current = null;
          setHistoryRead(
            inputHistory.currentDraft() === request.draft ? "failed" : null,
          );
        },
      );
      return true;
    }
    if (!browse.entries) return true;
    const index = Math.max(0, browse.index + direction);
    if (index === browse.index) return true;
    const finished = index === browse.entries.length;
    const next: ComposerDraft = finished
      ? browse.initialDraft
      : {
          kind: "text",
          text: sentTextDraft(browse.entries[index]!),
          quotes: [],
        };
    browse.index = index;
    browse.draft = next;
    if (!inputHistory.commitDraft(next) || finished)
      historyBrowse.current = null;
    return true;
  }

  function updateText(value: string) {
    pendingAttachmentFocusRef.current = null;
    if (draft.kind === "skill") {
      if (value !== text)
        onDraftChange({ ...draft, argumentValues: value ? [value] : [] });
      return;
    }
    if (draft.kind === "multimodal") {
      onDraftChange({ ...draft, text: value });
      return;
    }
    onDraftChange({
      kind: "text",
      text: value,
      quotes: draft.quotes,
      ...(draft.kind === "text" && draft.attachmentsReloadRequired
        ? { attachmentsReloadRequired: true as const }
        : {}),
    });
  }

  /** What is in the input now, which has the command as its tag. */
  function updateInput(value: string) {
    const words = selectedSkill ? null : goalWords(value);
    // The command just written, or pasted before other words, goes.
    if (words !== null && goalText === null && textareaRef.current)
      placeCaret.current = Math.max(
        0,
        textareaRef.current.selectionStart - (value.length - words.length),
      );
    // Beside the tag it says nothing more.
    updateText(words !== null ? value : withGoalWords(text, value));
  }

  const readyAttachments = draft.kind === "multimodal" ? draft.attachments : [];

  function pasteImages(event: ClipboardEvent<HTMLTextAreaElement>) {
    if (composeDisabled || !onPasteImages) return;
    const files: File[] = [];
    for (const item of Array.from(event.clipboardData.items)) {
      if (item.kind !== "file" || !item.type.startsWith("image/")) continue;
      const file = item.getAsFile();
      if (!file) continue;
      files.push(
        file.name
          ? file
          : new File([file], "pasted-image", {
              type: file.type,
              lastModified: file.lastModified,
            }),
      );
    }
    if (!files.length) return;
    event.preventDefault();
    onPasteImages(files);
  }

  function removeAttachment(attachment: ComposerAttachment, index: number) {
    const adjacent =
      draft.kind === "multimodal"
        ? (draft.attachments[index + 1] ?? draft.attachments[index - 1])
        : undefined;
    pendingAttachmentFocusRef.current = {
      scope: draftScope,
      removedToken: attachment.token,
      adjacentToken: adjacent?.token ?? null,
    };
    onRemoveAttachment(attachment.token);
  }

  const workspaceContext = (
    <WorkspaceContextSelector
      accessRequired={accessRequired}
      label={workspaceLabel}
      title={workspaceTitle}
      diagnostic={workspaceDiagnostic}
      options={workspaceOptions}
      selectedId={selectedWorkspaceOptionId}
      disabled={actionDisabled || workspaceSelectionPending}
      onConfirmAccess={onConfirmAccess}
      onSelect={onSelectWorkspace}
    />
  );

  return (
    <footer
      className="composer-bar"
      onCompositionStartCapture={keyboard.onCompositionStartCapture}
      onCompositionEndCapture={keyboard.onCompositionEndCapture}
      onFocusCapture={keyboard.onFocusCapture}
      onBlurCapture={keyboard.onBlurCapture}
      onKeyDownCapture={keyboard.onKeyDownCapture}
      onKeyDown={keyboard.onKeyDown}
      onPointerDownCapture={keyboard.onPointerDownCapture}
      onChangeCapture={keyboard.onChangeCapture}
    >
      {queue}
      <div
        ref={composerShellRef}
        className="composer-shell"
        data-file-drag-active={fileDragActive}
      >
        {fileDragActive && (
          <div className="composer-file-drop" aria-hidden="true">
            <Icon name="paperclip" />
            <span>{t("attachment.drop")}</span>
          </div>
        )}
        {menuOpen && slashInput && (
          <SlashMenu
            input={slashInput}
            commands={slashCommands}
            catalog={skillCatalog}
            skillsOnly={slashInput.explicitSkill || skillsOnlySlash}
            activeKey={activeCandidate?.key ?? null}
            onActiveKey={setActiveCandidateKey}
            onChoose={chooseCandidate}
            onRefresh={onRefreshSkillCatalog}
          />
        )}
        <Composer
          state={
            unavailable || archived || closing
              ? "unavailable"
              : runInFlight
                ? "running"
                : "normal"
          }
        >
          {contextHeader}
          {referenceFiles &&
            onChooseReference &&
            referenceScope === draftScope &&
            !composeDisabled &&
            !attachmentActionsDisabled && (
              <ConversationFilePicker
                loadThumbnail={loadAttachmentThumbnail}
                files={referenceFiles}
                anchor={attachmentButtonRef}
                onClose={() => setReferenceScope(null)}
                onChoose={chooseReference}
                onLoadEarlier={onLoadEarlierFiles}
                loading={loadingEarlierFiles}
                textareaRef={textareaRef}
              />
            )}
          {(sourceQuote !== null ||
            draft.quotes.length > 0 ||
            readyAttachments.length > 0 ||
            pendingFiles.length > 0) && (
            <div
              className="composer-attachments"
              role="list"
              aria-label={t(
                readyAttachments.length > 0 || pendingFiles.length > 0
                  ? "attachment.selected"
                  : "quote.list",
              )}
            >
              {sourceQuote && (
                <DraftQuoteCard
                  quote={{ source: "inbox", text: sourceQuote.text }}
                  disabled={composeDisabled}
                  onRemove={() => {
                    sourceQuote.onRemove();
                    textareaRef.current?.focus({ preventScroll: true });
                  }}
                />
              )}
              {draft.quotes.map((quote, index) => (
                <DraftQuoteCard
                  key={index}
                  quote={quote}
                  disabled={composeDisabled}
                  onRemove={() => {
                    onDraftChange({
                      ...draft,
                      quotes: draft.quotes.filter((_, at) => at !== index),
                    });
                    textareaRef.current?.focus({ preventScroll: true });
                  }}
                />
              ))}
              {readyAttachments.map((attachment, index) => (
                <div
                  className="composer-attachment"
                  role="listitem"
                  key={attachment.token}
                >
                  {attachment.kind === "image" ? (
                    <AttachmentThumbnail
                      securityEpoch={securityEpoch}
                      target={{
                        kind: "draftAttachment",
                        token: attachment.token,
                      }}
                      label={attachment.displayName}
                      formatLabel={attachment.format.toUpperCase()}
                      load={loadAttachmentThumbnail}
                      onOpen={
                        onOpenAttachment && attachmentViewable(attachment)
                          ? (opener) => onOpenAttachment(attachment, opener)
                          : undefined
                      }
                    />
                  ) : (
                    <span
                      className="composer-attachment-kind"
                      aria-hidden="true"
                    >
                      <Icon name="skill-file" />
                    </span>
                  )}
                  <div className="composer-attachment-copy">
                    {attachment.reference ? (
                      <details className="composer-reference-detail">
                        <summary title={attachment.displayName}>
                          <strong dir="auto">{attachment.displayName}</strong>
                          <Icon name="chevron-right" aria-hidden="true" />
                        </summary>
                        <small dir="auto">{attachment.reference.detail}</small>
                      </details>
                    ) : (
                      <strong dir="auto" title={attachment.displayName}>
                        {attachment.displayName}
                      </strong>
                    )}
                    <small>
                      {attachmentTypeLabel(attachment, t)} ·{" "}
                      {formatAttachmentSize(attachment.sizeBytes)}
                    </small>
                  </div>
                  <Button
                    type="button"
                    variant="ghost"
                    size="icon"
                    ref={(node) => {
                      if (node)
                        attachmentRemoveRefs.current.set(
                          attachment.token,
                          node,
                        );
                      else
                        attachmentRemoveRefs.current.delete(attachment.token);
                    }}
                    className="composer-attachment-remove"
                    aria-label={t("attachment.remove", {
                      name: attachment.displayName,
                    })}
                    disabled={
                      composeDisabled ||
                      attachmentActionsDisabled ||
                      attachmentBusy
                    }
                    onClick={() => removeAttachment(attachment, index)}
                  >
                    <Icon name="close" />
                  </Button>
                </div>
              ))}
              {pendingFiles.map((file, index) => (
                <div
                  className="composer-attachment"
                  role="listitem"
                  aria-busy="true"
                  key={`pending-${index}`}
                >
                  <span className="attachment-thumbnail" aria-hidden="true" />
                  <div className="composer-attachment-copy">
                    <strong dir="auto" title={file.name}>
                      {file.name}
                    </strong>
                    <small>
                      {t("attachment.processing")}
                      {file.size !== undefined &&
                        ` · ${formatAttachmentSize(String(file.size))}`}
                    </small>
                  </div>
                </div>
              ))}
            </div>
          )}
          {draft.kind !== "multimodal" && draft.attachmentsReloadRequired && (
            <p className="composer-attachment-notice" role="status">
              {t("attachment.reload_required")}
            </p>
          )}
          {attachmentModelWarning && (
            <p className="composer-attachment-capability" role="status">
              {t(`attachment.model_warning.${attachmentModelWarning}`)}
            </p>
          )}
          <div className="composer-message">
            {selectedSkill && (
              <span className="skill-message-tag composer-skill-tag">
                <Popover.Root>
                  <Popover.Trigger
                    className="composer-skill-details"
                    aria-label={t("slash.skill_details")}
                    title={
                      selectedSkill.displayName || selectedSkill.invocationName
                    }
                  >
                    <Icon name="skills" />
                    <span>
                      {selectedSkill.displayName ||
                        selectedSkill.invocationName}
                    </span>
                  </Popover.Trigger>
                  <Popover.Portal>
                    <Popover.Positioner side="top" align="start">
                      <Popover.Popup className="composer-skill-detail-popup">
                        <Popover.Title>
                          {selectedSkill.displayName ||
                            selectedSkill.invocationName}
                        </Popover.Title>
                        <Popover.Description>
                          {selectedSkillDescription ||
                            t("slash.no_description")}
                        </Popover.Description>
                        <code>/{selectedSkill.invocationName}</code>
                        <Popover.Close
                          aria-label={t("slash.close_skill_details")}
                          className="composer-skill-detail-close"
                        >
                          <Icon name="close" />
                        </Popover.Close>
                      </Popover.Popup>
                    </Popover.Positioner>
                  </Popover.Portal>
                </Popover.Root>
                <Button
                  type="button"
                  variant="ghost"
                  size="icon"
                  className="composer-skill-remove"
                  aria-label={t("slash.remove_skill")}
                  disabled={composeDisabled}
                  onClick={removeTag}
                >
                  <Icon name="close" />
                </Button>
              </span>
            )}
            {goalText !== null && (
              <span className="skill-message-tag composer-skill-tag composer-goal-tag">
                <Icon name="goal" />
                <span id="composer-goal-tag">{t("goal.label")}</span>
                <Button
                  type="button"
                  variant="ghost"
                  size="icon"
                  className="composer-skill-remove"
                  aria-label={t("goal.remove_tag")}
                  disabled={composeDisabled}
                  onClick={removeTag}
                >
                  <Icon name="close" />
                </Button>
              </span>
            )}
            <Textarea
              ref={textareaRef}
              value={inputText}
              disabled={composeDisabled}
              role="combobox"
              aria-autocomplete="list"
              aria-expanded={menuOpen}
              aria-controls={menuOpen ? "composer-slash-menu" : undefined}
              aria-describedby={
                goalText === null ? undefined : "composer-goal-tag"
              }
              aria-activedescendant={
                menuOpen && activeCandidate
                  ? slashOptionId(activeCandidate.key)
                  : undefined
              }
              placeholder={
                placeholder ??
                (closing
                  ? t("run.placeholder_closing")
                  : unavailable
                    ? t(
                        unavailableReason === "session_recovery_required" ||
                          unavailableReason ===
                            "session_recovery_in_progress" ||
                          unavailableReason === "session_recovery_failed"
                          ? "run.placeholder"
                          : unavailableReason === "execution_rebind_required"
                            ? "run.placeholder_execution_rebind_required"
                            : unavailableReason === "history_read_only"
                              ? "run.placeholder_history_read_only"
                              : unavailableReason === "conversation_lost"
                                ? "run.placeholder_conversation_lost"
                                : "run.placeholder_unavailable",
                      )
                    : archived
                      ? t("run.placeholder_archived")
                      : t(
                          goalText !== null
                            ? "goal.placeholder"
                            : "run.placeholder",
                        ))
              }
              onCompositionEnd={(event) => {
                updateInput(event.currentTarget.value);
              }}
              onChange={(event) => {
                setMenuDismissed(false);
                updateInput(event.target.value);
                // Open the picker only once the `@` is in the text, so the
                // character is never lost to the popup taking focus first.
                const trigger = referenceTrigger.current;
                if (trigger && !trigger.typed) {
                  if (event.target.value[trigger.offset] === "@") {
                    trigger.typed = true;
                    setReferenceScope(trigger.scope);
                  } else referenceTrigger.current = null;
                }
              }}
              onKeyDown={(event) => {
                const input = event.currentTarget;
                if (referenceTrigger.current?.typed === false)
                  referenceTrigger.current = null;
                if (
                  event.key === "@" &&
                  referenceFiles &&
                  fileDropEnabled &&
                  !event.nativeEvent.isComposing &&
                  input.selectionStart === input.selectionEnd &&
                  (input.selectionStart === 0 ||
                    /\s/.test(input.value[input.selectionStart - 1]!))
                ) {
                  referenceTrigger.current = {
                    scope: draftScope,
                    offset: input.selectionStart,
                    typed: false,
                  };
                }
                keyboard.onTextKeyDown(event);
              }}
              onPaste={pasteImages}
            />
          </div>
          {historyRead && (
            <p className="composer-attachment-notice" role="status">
              {t(`run.input_history_${historyRead}`)}
            </p>
          )}
          {draftProblem && (
            <div className="skill-draft-warning" role="status">
              <span>
                {t(
                  draftProblem === "arguments"
                    ? "slash.skill_changed"
                    : draftProblem === "disabled"
                      ? "slash.skill_disabled"
                      : draftProblem === "catalog"
                        ? "slash.skills_unavailable"
                        : "slash.skill_stale",
                )}
              </span>
              <Button
                type="button"
                variant="secondary"
                size="sm"
                className="slash-refresh"
                onClick={() =>
                  draftProblem === "arguments" && draft.kind === "skill"
                    ? onDraftChange(reviewSkillDraft(draft, skillCatalog))
                    : onRefreshSkillCatalog()
                }
              >
                {t(
                  draftProblem === "arguments"
                    ? "slash.review_skill"
                    : "slash.refresh",
                )}
              </Button>
            </div>
          )}
          {goalNote?.text === text && (
            <p className="composer-attachment-notice" role="status">
              {t(`goal.note.${goalNote.note}`)}
            </p>
          )}
          {!draftWithinLimits && (
            <p className="composer-attachment-error" role="status">
              {t(
                draft.kind === "skill" &&
                  draft.argumentValues.length > draft.maxValues
                  ? "slash.skill_message_unsupported"
                  : draft.kind === "skill"
                    ? "slash.skill_message_too_large"
                    : "run.text_input_too_large",
              )}
            </p>
          )}
          <div
            className="ai-composer-toolbar"
            role="group"
            aria-label={t("run.context")}
          >
            <div className="composer-context-actions">
              {(draft.kind !== "skill" ||
                attachmentsEnabled ||
                onOpenConnectors) &&
                (attachmentBusy ? (
                  <Button
                    type="button"
                    variant="ghost"
                    size="icon"
                    ref={attachmentButtonRef}
                    className="composer-attachment-add"
                    data-busy
                    aria-busy
                    aria-label={t(
                      attachmentRemoving
                        ? "attachment.removing"
                        : attachmentCancelling
                          ? "attachment.cancelling"
                          : onCancelAttachments
                            ? "attachment.cancel"
                            : "composer.add",
                    )}
                    title={t(
                      attachmentRemoving
                        ? "attachment.removing"
                        : attachmentCancelling
                          ? "attachment.cancelling"
                          : onCancelAttachments
                            ? "attachment.cancel"
                            : "composer.add",
                    )}
                    disabled={
                      composeDisabled ||
                      attachmentActionsDisabled ||
                      attachmentCancelling ||
                      !onCancelAttachments
                    }
                    onClick={onCancelAttachments}
                  >
                    <Icon name={onCancelAttachments ? "close" : "loading"} />
                  </Button>
                ) : (
                  <ComposerAddMenu
                    key={draftScope}
                    triggerRef={attachmentButtonRef}
                    disabled={composeDisabled || attachmentActionsDisabled}
                    attachmentsEnabled={attachmentsEnabled}
                    skillText={selectedSkill ? null : inputText}
                    skillCatalog={skillCatalog}
                    onChooseAttachments={onChooseAttachments}
                    onReferenceFiles={referenceFiles && openReferencePicker}
                    onRefreshSkills={onRefreshSkillCatalog}
                    onChooseSkill={chooseCandidate}
                    onChooseGoal={selectedSkill ? undefined : chooseGoal}
                    onOpenConnectors={onOpenConnectors}
                  />
                ))}
              {approvalModeControl}
              {workspaceEditable && workspaceContext}
            </div>
            <div className="composer-model-actions">
              {contextUsage}
              {modelLabel && (
                <span className="composer-model-context">
                  <span className="sr-only">{t("account.model")}</span>
                  <ModelSelector
                    triggerRef={modelTriggerRef}
                    modelMenuActions={modelMenuActions}
                    membership={membership}
                    label={modelLabel}
                    options={modelOptions}
                    selectedId={selectedModelId}
                    editable={modelEditable}
                    disabled={modelSelectionDisabled}
                    pending={modelSelectionPending}
                    contextTitle={modelContextTitle}
                    onSelect={onSelectModel}
                    onMenuShownChange={onModelMenuShownChange}
                    reasoningEffortPending={reasoningEffortPending}
                    onSelectReasoningEffort={onSelectReasoningEffort}
                  />
                </span>
              )}
              {showStop ? (
                <Button
                  type="button"
                  variant="ghost"
                  size="icon"
                  className="composer-stop"
                  aria-label={t(
                    keyboard.stopConfirming
                      ? "task.stop_confirm"
                      : stopAction === "compact"
                        ? "compact.stop"
                        : "task.stop",
                  )}
                  title={t(
                    keyboard.stopConfirming
                      ? "task.stop_confirm"
                      : stopAction === "compact"
                        ? "compact.stop"
                        : "task.stop",
                  )}
                  disabled={stopDisabled}
                  onClick={onStop}
                >
                  {keyboard.stopConfirming ? (
                    <span className="composer-stop-confirm" aria-hidden="true">
                      Esc
                    </span>
                  ) : (
                    <Icon name="stop" />
                  )}
                </Button>
              ) : (
                <Button
                  type="button"
                  variant="primary"
                  size="icon"
                  className="composer-send"
                  aria-label={t("run.submit")}
                  title={
                    sendDisabledReason
                      ? t(sendDisabledReason)
                      : queueing
                        ? t("run.submit_queued", {
                            shortcut:
                              desktopPlatform() === "macos"
                                ? "⌘+Enter"
                                : "Ctrl+Enter",
                          })
                        : t("run.submit")
                  }
                  disabled={!sendEnabled}
                  onClick={() => submitPrimary()}
                >
                  <Icon name="send" />
                </Button>
              )}
            </div>
          </div>
        </Composer>
        {quoteNotice && quoteNotice.kind !== "added" && (
          <p
            key={quoteNotice.serial}
            className="composer-attachment-error"
            role="alert"
          >
            {t(`quote.${quoteNotice.kind}`, { count: maxMessageQuotes })}
          </p>
        )}
        {/* The region stays, so that what it comes to hold is read out. */}
        <span className="sr-only" aria-live="polite">
          {quoteNotice?.kind === "added" && (
            <span key={quoteNotice.serial}>{t("quote.added")}</span>
          )}
        </span>
        {attachmentError && (
          <p className="composer-attachment-error" role="alert">
            {t(attachmentErrorMessage(attachmentError), {
              limit: (
                Number(attachmentMaxFileBytes) / 1_000_000
              ).toLocaleString(),
            })}
          </p>
        )}
      </div>
      {connectionNotice}
      {workspaceNotice}
      {!connectionNotice && modelNotice}
      {sendDisabledReason && (
        <p className="composer-draft-note" role="status">
          {t(sendDisabledReason)}
        </p>
      )}
    </footer>
  );
}
