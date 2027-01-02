import { startingInput } from "../../stores/selectors.ts";
import { sameSnapshotValue } from "../../stores/snapshot-value.ts";
import type {
  AdditionalInputView,
  LeftMediaCounts,
  OutputView,
  RunOutput,
  RunFileChanges,
  RunProcess,
  UiRecord,
  WaitingInputView,
  TaskView,
  RunView,
} from "../../contracts/contracts.ts";
import { deriveRunPresentation } from "./run-presentation.ts";
import { transferredRunIds } from "../../stores/run-input.ts";
import { mediaKinds, mediaToolKinds, type MediaKind } from "./media-calls.ts";

export type AssistantOutputDisposition =
  "commentary" | "provisional" | "final" | "partial";

export type AssistantOutputPart = {
  identity: string;
  ordinal: number;
  content: string;
  disposition: AssistantOutputDisposition;
};

type ReadingInputRun = Pick<
  RunView,
  "id" | "input" | "submission" | "submittedAtUnixMs" | "editAdmitted"
> & { hasAdditionalInputs: boolean };
export function readingInputRun(run: RunView): ReadingInputRun {
  const { id, input, submission, submittedAtUnixMs, editAdmitted } = run;
  return {
    id,
    input,
    submission,
    submittedAtUnixMs,
    editAdmitted,
    hasAdditionalInputs: run.additionalInputs.length > 0,
  };
}
export type ReadingSubmission = WaitingInputView & {
  executed?: ReadingInputRun;
};

export type ProcessSegment = RunProcess["segments"][number];
/**
 * A step that did not run, as its record says: denied by the user, the
 * reviewer or MetaWork's rules, left unanswered, or dropped for a message
 * the user inserted. Each reads on its own line, where the Host split the
 * Run's process for it.
 */
export type DeniedOperation = Pick<
  UiRecord,
  | "runId"
  | "requestId"
  | "order"
  | "afterOutputCount"
  | "answeredBy"
  | "review"
  | "reviewReason"
  | "policyBasis"
> & {
  toolName: string | null;
  /** Why it ended with nobody deciding about it; null when it was denied. */
  undecided: "unanswered" | "skipped_for_input" | null;
};
/**
 * A step that ran after someone other than a person alone allowed it: the
 * reviewer, MetaWork's rules, or a person once the review handed it over.
 * It is told in that step's own details.
 */
export type HandledOperation = Pick<
  UiRecord,
  | "requestId"
  | "order"
  | "state"
  | "answeredBy"
  | "review"
  | "reviewReason"
  | "policyBasis"
  | "detail"
  | "detailTruncated"
  | "redacted"
> & { toolName: string | null };

/** An output of the turn it reads in, or of the earlier one it names. */
export type TurnOutput = OutputView & { runId?: string };

export type RunReadingEntry =
  | {
      kind: "group";
      identity: string;
      segment: ProcessSegment;
      /** Its answered requests, which its steps' records name. */
      handled: readonly HandledOperation[];
    }
  | {
      kind: "permission-denied";
      identity: string;
      denial: DeniedOperation;
    }
  /** Handled steps of a Run that shows no process group to hold them. */
  | {
      kind: "permission-handled";
      identity: string;
      handled: readonly HandledOperation[];
    }
  | { kind: "pending"; identity: string }
  | {
      kind: "assistant";
      identity: string;
      parts: AssistantOutputPart[];
      redacted: boolean;
    }
  | { kind: "input"; identity: string; input: AdditionalInputView }
  | { kind: "submission"; identity: string; input: ReadingSubmission }
  /**
   * The files a turn shows, in one block after everything it wrote and did
   * and after its media, from the first file on: what the turn does next
   * reads above it, and its end moves nothing.
   */
  | { kind: "outputs"; identity: string; outputs: TurnOutput[] }
  /**
   * A turn's one component of images, or of videos: its outputs of that
   * kind and the generations it started, after the turn's last content
   * from its first generation on, running or done.
   */
  | {
      kind: "media";
      identity: string;
      media: MediaKind;
      outputs: OutputView[];
      left?: LeftMediaCounts;
      /** The earlier turn they are of, where several read as one. */
      run?: RunView;
    }
  | { kind: "local"; identity: string; operationId: string }
  /** What a turn that ended without completing changed, after its work. */
  | { kind: "changes"; identity: string }
  | { kind: "supplement"; identity: string };

export type LocalReadingInput = {
  operationId: string;
  anchor: {
    anchorRunId: string | null;
    afterOutputCount: number;
    afterPresentationOrder: string;
    sequence: number;
  };
};

export function localReadingAnchor(
  task: TaskView | null,
  sequence: number,
): LocalReadingInput["anchor"] {
  const run = task?.runs.at(-1);
  let frontier = BigInt(run?.process?.segments.at(-1)?.lastOrder ?? "0");
  for (const item of task?.inputSubmissions ?? [])
    frontier = maxOrder(frontier, item.submission.presentationOrder);
  for (const record of task?.runs ?? []) {
    frontier = maxOrder(frontier, record.submission?.presentationOrder);
    for (const input of record.additionalInputs)
      frontier = maxOrder(frontier, input.submission?.presentationOrder);
    for (const output of record.outputs)
      frontier = maxOrder(frontier, output.anchor?.presentationOrder);
  }
  return {
    anchorRunId: run?.id ?? null,
    afterOutputCount: run
      ? deriveAssistantOutputParts(run.id, run.output).length
      : 0,
    afterPresentationOrder: String(frontier),
    sequence,
  };
}
function maxOrder(current: bigint, value: string | null | undefined) {
  return value && BigInt(value) > current ? BigInt(value) : current;
}

export function hasVisibleFileChanges(
  changes: RunFileChanges | null | undefined,
): changes is RunFileChanges {
  return (changes?.changes.length ?? 0) > 0;
}

function runPlan(
  run: RunView,
  submissions: readonly ReadingSubmission[],
  local: readonly LocalReadingInput[],
  showRoot: boolean,
  denials: readonly DeniedOperation[],
  handled: readonly HandledOperation[],
  pendingOrder: string | null,
) {
  const presentation = deriveRunPresentation(run);
  const media = runMedia(run, presentation.active);
  const files = outputsByKind(
    run.outputs.filter((output) => !inMediaComponent(output)),
  );
  const entries = deriveRunReadingFlow(
    run.id,
    run.output,
    run.additionalInputs,
    submissions,
    local,
    run.process.segments,
    denials,
    pendingOrder,
    handled,
  );
  // The end of the turn's own content, what it wrote and did, and of what it
  // answers next: a message it took in after that content.
  let contentEnd = 0;
  let workEnd = 0;
  for (const [index, entry] of entries.entries()) {
    if (
      entry.kind === "assistant" ||
      entry.kind === "group" ||
      entry.kind === "permission-denied" ||
      entry.kind === "permission-handled"
    )
      contentEnd = workEnd = index + 1;
    else if (entry.kind === "input" && !laterUserInput(entry))
      workEnd = index + 1;
  }
  if (!presentation.active) workEnd = contentEnd;
  const last = entries[workEnd - 1];
  // Media and files read after everything the turn wrote so far, so what it
  // writes next (after an interjection too) reads above them; messages it
  // has not answered read below.
  const delivered = [
    ...media,
    ...(files.length > 0 ? [outputsEntry(run.id, files)] : []),
  ];
  const supplement: RunReadingEntry = {
    kind: "supplement",
    identity: `${run.id}:supplement`,
  };
  if (presentation.active) {
    // What the turn does now follows its work: never above what is there,
    // and never below the files it already handed over.
    entries.splice(workEnd, 0, supplement);
    entries.splice(
      workEnd === contentEnd ? workEnd + 1 : contentEnd,
      0,
      ...delivered,
    );
  } else {
    entries.splice(
      contentEnd,
      0,
      ...(run.phase !== "completed" && hasVisibleFileChanges(run.fileChanges)
        ? [{ kind: "changes" as const, identity: `run-changes:${run.id}` }]
        : []),
      ...delivered,
      supplement,
    );
  }
  return {
    run,
    presentation,
    /**
     * What the turn's work ends on, if anything: while it works its current
     * step reads there or after it, and then it is where the turn ended.
     */
    lastWork: last ?? null,
    flow:
      run.phase === "completed"
        ? completedReadingFlow(entries, contentEnd, run.id)
        : entries,
    showRoot,
    submissions,
    local,
    denials,
    handled,
    pendingOrder,
  };
}

/** Media whose path shows: it reads in its kind's component. */
function inMediaComponent(output: OutputView) {
  return !output.redacted && mediaKinds.some((kind) => kind === output.kind);
}

/**
 * A turn shows a component of a kind once it has an output of that kind,
 * or, while it works, once it started a generation of that kind. It has one
 * too for a file its call ended without, and none with nothing to show once
 * it ended.
 */
function runMedia(run: RunView, active: boolean) {
  return mediaKinds.flatMap((media): RunReadingEntry[] => {
    const outputs = run.outputs.filter(
      (output) => inMediaComponent(output) && output.kind === media,
    );
    const tool = mediaToolKinds[media];
    const generating =
      active &&
      run.process.segments.some(
        (segment) =>
          (segment.tools[tool] ?? 0) > 0 || segment.running?.kind === tool,
      );
    const left = media === "image" ? undefined : run.mediaJobs?.[media];
    return outputs.length > 0 ||
      generating ||
      (left && Object.values(left).some((count) => count > 0))
      ? [
          {
            kind: "media",
            identity: `${run.id}:media:${media}`,
            media,
            outputs,
            left,
          },
        ]
      : [];
  });
}

export type ProcessFold = {
  kind: "fold";
  identity: string;
  entries: RunReadingEntry[];
};

/**
 * A message this Run never took in starts the next exchange, so it reads
 * after this answer: a queued or local message, or an interjection that was
 * not adopted (carried into a continuation, moved to a new Run, or left for
 * an explicit retry). Adopted ones, and old ones whose fate is unknown, stay
 * where they happened.
 */
function laterUserInput(entry: RunReadingEntry) {
  return (
    entry.kind === "submission" ||
    entry.kind === "local" ||
    (entry.kind === "input" &&
      entry.input.state !== "adopted" &&
      entry.input.state !== "unknown")
  );
}

function completedReadingFlow(
  entries: RunReadingEntry[],
  endOfActivity: number,
  runId: string,
): (RunReadingEntry | ProcessFold)[] {
  const answerIndex = entries.findIndex(
    (entry) =>
      entry.kind === "assistant" &&
      entry.parts.some(
        (part) =>
          part.disposition === "final" || part.disposition === "partial",
      ),
  );
  let answer = entries[answerIndex];
  const processEnd = answerIndex === -1 ? endOfActivity : answerIndex;
  const fold: ProcessFold = {
    kind: "fold",
    identity: `fold:${runId}`,
    entries: [],
  };
  const before: (RunReadingEntry | ProcessFold)[] = [];
  const deliveries: TurnOutput[] = [];
  const media: RunReadingEntry[] = [];
  const after: RunReadingEntry[] = [];
  const later: RunReadingEntry[] = [];
  // User messages never change order among themselves: only the ones after
  // the last message this Run took in can move below its answer.
  const lastKeptMessage = entries.reduce(
    (last, entry, index) =>
      index < processEnd &&
      (entry.kind === "input" ||
        entry.kind === "submission" ||
        entry.kind === "local") &&
      !laterUserInput(entry)
        ? index
        : last,
    -1,
  );
  const collapseCommentary =
    (answer?.kind === "assistant" && Boolean(answer.parts.at(-1)?.content)) ||
    entries.some(
      (entry, index) =>
        entry.kind === "outputs" ||
        entry.kind === "media" ||
        (entry.kind === "group" && index < processEnd),
    );

  // The finished turn groups the work together without hiding user input or
  // permission notices. Its media and files gather below the answer.
  for (const [index, entry] of entries.entries()) {
    if (entry.kind === "outputs") {
      deliveries.push(...entry.outputs);
    } else if (entry.kind === "media") {
      media.push(entry);
    } else if (
      index < processEnd &&
      index > lastKeptMessage &&
      laterUserInput(entry)
    ) {
      later.push(entry);
    } else if (index < processEnd) {
      if (
        entry.kind === "group" ||
        (entry.kind === "assistant" &&
          collapseCommentary &&
          entry.parts.some((part) => part.content.length > 0))
      ) {
        fold.entries.push(entry);
      } else {
        before.push(entry);
      }
    } else if (index !== answerIndex) {
      after.push(entry);
    }
  }
  if (answer?.kind === "assistant") {
    const commentary = answer.parts.slice(0, -1);
    if (
      collapseCommentary &&
      commentary.some((part) => part.content.length > 0)
    ) {
      fold.entries.push({
        ...answer,
        // Its own identity: the answer's footer belongs under the answer only.
        identity: `${answer.identity}:commentary`,
        parts: commentary,
        redacted: false,
      });
      answer = { ...answer, parts: answer.parts.slice(-1) };
    }
  }
  if (fold.entries.length > 0) before.push(fold);
  if (answer) before.push(answer);
  // The supplement and the reply's status bar under it close this Run's
  // reply, above every message that starts the next exchange.
  const supplementIndex = after.findIndex(
    (entry) => entry.kind === "supplement",
  );
  const supplement =
    supplementIndex === -1 ? [] : after.splice(supplementIndex, 1);
  // Earlier unread messages go before messages anchored after the answer,
  // and after this Run's own closing entries.
  const firstMessage = after.findIndex(
    (entry) =>
      entry.kind === "input" ||
      entry.kind === "submission" ||
      entry.kind === "local",
  );
  after.splice(
    firstMessage === -1 ? after.length : firstMessage,
    0,
    ...supplement,
    ...later,
  );
  const block = outputsByKind(deliveries);
  return [
    ...before,
    ...media,
    ...(block.length > 0 ? [outputsEntry(runId, block)] : []),
    ...after,
  ];
}

const kindRank = { image: 0, video: 1, audio: 2, file: 3 } as const;

/**
 * A finished turn's outputs read images first, then videos, then audio, then
 * files, each kind in the order of its places. One with no kind yet (older history) is
 * told apart only once the Host described it, after the others.
 */
export function outputsByKind<Output extends OutputView>(
  outputs: readonly Output[],
): Output[] {
  const rank = (output: Output) =>
    output.kind == null ? 4 : kindRank[output.kind];
  return outputs
    .map((output, index) => ({ output, index }))
    .sort((a, b) => rank(a.output) - rank(b.output) || a.index - b.index)
    .map(({ output }) => output);
}

/**
 * Outputs shown together keep the identity of the first one, so a group
 * that grows, or the outputs gathering below the answer, keep what they
 * already show.
 */
export function outputsEntry(runId: string, outputs: TurnOutput[]) {
  return {
    kind: "outputs" as const,
    identity: `${outputs[0]!.runId ?? runId}:outputs:${outputs[0]!.id}`,
    outputs,
  };
}

export type RunReadingPlan = ReturnType<typeof runPlan>;
export type ReadingPlanCache = WeakMap<RunView, RunReadingPlan>;

export function sameMembers<T>(
  left: readonly T[],
  right: readonly T[],
  equal: (a: T, b: T) => boolean = Object.is,
) {
  return (
    left.length === right.length &&
    left.every((item, index) => equal(item, right[index]!))
  );
}
function groupAtRun<T>(
  items: readonly T[],
  anchor: (item: T) => string | null,
) {
  const groups = new Map<string, T[]>();
  for (const item of items) {
    const key = anchor(item);
    if (key === null) continue;
    const group = groups.get(key);
    if (group) group.push(item);
    else groups.set(key, [item]);
  }
  return groups;
}
const noDenials: readonly DeniedOperation[] = [];
const noHandled: readonly HandledOperation[] = [];

/**
 * The step a record allowed, when someone other than a person alone allowed
 * it: the reviewer, MetaWork's rules, or a person after the review handed
 * the request over (a request never reviewed was a person's alone).
 */
function handledOperation(record: UiRecord): HandledOperation | null {
  // Older test objects may lack these; the Host always sends them.
  const review = record.review ?? null;
  const reviewReason = record.reviewReason ?? null;
  const policyBasis = record.policyBasis ?? null;
  if (record.state !== "allowed_once" && record.state !== "allowed_always")
    return null;
  if (
    record.answeredBy !== "reviewer" &&
    record.answeredBy !== "policy" &&
    !(
      record.answeredBy === "user" &&
      review !== null &&
      review.outcome !== "not_started"
    )
  )
    return null;
  const {
    requestId,
    order,
    state,
    answeredBy,
    detail,
    detailTruncated,
    redacted,
  } = record;
  return {
    requestId,
    order,
    state,
    answeredBy,
    review,
    reviewReason,
    policyBasis,
    detail,
    detailTruncated,
    redacted,
    toolName: record.permission?.toolName || null,
  };
}
/**
 * Where a queued message reads once nothing is ahead of it, which is where
 * the Host will place it as its Run begins: after all of the last turn, not
 * where that turn, or one before it, was when the message was sent.
 */
function afterLastTurn(
  input: WaitingInputView,
  last: RunView | undefined,
): WaitingInputView {
  return {
    ...input,
    submission: {
      ...input.submission,
      anchorRunId: last?.id ?? null,
      afterOutputCount: Number.MAX_SAFE_INTEGER,
    },
  };
}
const noSubmissions: readonly ReadingSubmission[] = [];
const noLocal: readonly LocalReadingInput[] = [];

/** Range association never hides a root unless another visible entry owns it. */
export function deriveTaskReadingPlan(
  task: TaskView,
  local: readonly LocalReadingInput[] = [],
  cache?: ReadingPlanCache,
) {
  const ids = new Set(task.runs.map((run) => run.id));
  const transferred = transferredRunIds(task.runs);
  const additional = new Set(
    task.runs.flatMap((run) =>
      run.additionalInputs.map((input) => input.operationId),
    ),
  );
  const rootOperations = new Set(
    task.runs.flatMap((run) =>
      run.submission ? [run.submission.operationId] : [],
    ),
  );
  // A retry holds no message, so it reads nowhere of its own: its reply
  // follows the turn it retried. Only the last one that failed before its
  // Run began says so there, until that turn is retried again.
  const failedRetry = task.inputSubmissions
    .filter((input) => input.input.kind === "retry")
    .at(-1);
  // A message that waits behind something is not in the conversation: the
  // queue above the composer shows it meanwhile. The one about to begin is.
  const starting = startingInput(task);
  const submissions: ReadingSubmission[] = [
    ...task.inputSubmissions
      .filter(
        (input) =>
          (input === starting ||
            (!input.queue &&
              (input.input.kind !== "retry" ||
                (input === failedRetry &&
                  input.state === "failed" &&
                  input.submission.anchorRunId === task.runs.at(-1)?.id)))) &&
          !rootOperations.has(input.submission.operationId) &&
          !additional.has(input.submission.operationId),
      )
      .map((input) =>
        input === starting && input.queue
          ? afterLastTurn(input, task.runs.at(-1))
          : input,
      ),
    ...task.runs.flatMap((run) =>
      run.input.kind !== "retry" &&
      run.input.kind !== "goal" &&
      run.submission?.anchorRunId &&
      ids.has(run.submission.anchorRunId) &&
      !additional.has(run.submission.operationId)
        ? [
            {
              executed: readingInputRun(run),
              submission: run.submission,
              input: run.input,
              state: "interrupted" as const,
              reason: null,
              queue: null,
            },
          ]
        : [],
    ),
  ];
  const known = new Set([
    ...additional,
    ...rootOperations,
    ...submissions.map((s) => s.submission.operationId),
  ]);
  const pending = local.filter((input) => !known.has(input.operationId));
  const before: RunReadingEntry[] = [];
  const after: RunReadingEntry[] = [];
  for (const input of submissions)
    if (
      !input.submission.anchorRunId ||
      !ids.has(input.submission.anchorRunId)
    ) {
      const entry: RunReadingEntry = {
        kind: "submission",
        identity: `submission:${input.submission.operationId}`,
        input,
      };
      if (
        !input.submission.anchorRunId ||
        (task.runs[0] &&
          BigInt(input.submission.anchorRunId) < BigInt(task.runs[0].id))
      )
        before.push(entry);
      else after.push(entry);
    }
  for (const input of pending)
    if (
      !task.runs.length ||
      (input.anchor.anchorRunId && !ids.has(input.anchor.anchorRunId))
    ) {
      const entry: RunReadingEntry = {
        kind: "local",
        identity: `submission:${input.operationId}`,
        operationId: input.operationId,
      };
      if (
        task.runs[0] &&
        input.anchor.anchorRunId &&
        BigInt(input.anchor.anchorRunId) < BigInt(task.runs[0].id)
      )
        before.push(entry);
      else after.push(entry);
    }
  const byRun = groupAtRun(
    submissions,
    (input) => input.submission.anchorRunId,
  );
  const localByRun = groupAtRun(
    pending,
    (input) => input.anchor.anchorRunId ?? task.runs[0]?.id ?? null,
  );
  const denialsByRun = groupAtRun(
    (task.uiHistory ?? []).flatMap((record): DeniedOperation[] => {
      const undecided =
        record.state === "unanswered" || record.state === "skipped_for_input"
          ? record.state
          : null;
      if (
        !undecided &&
        (record.answeredBy === null ||
          (record.state !== "denied" && record.state !== "denied_session"))
      )
        return [];
      const { runId, requestId, order, afterOutputCount, answeredBy } = record;
      // Older test objects may lack these; the Host always sends them.
      const review = record.review ?? null;
      const reviewReason = record.reviewReason ?? null;
      const policyBasis = record.policyBasis ?? null;
      return [
        {
          runId,
          requestId,
          order,
          afterOutputCount,
          answeredBy,
          review,
          reviewReason,
          policyBasis,
          toolName: record.permission?.toolName || null,
          undecided,
        },
      ];
    }),
    (record) => record.runId,
  );
  const handledByRun = groupAtRun(
    (task.uiHistory ?? []).flatMap((record) =>
      handledOperation(record)
        ? [{ runId: record.runId, operation: handledOperation(record)! }]
        : [],
    ),
    (item) => item.runId,
  );
  const runs = task.runs.map((run) => {
    const denials = denialsByRun.get(run.id) ?? noDenials;
    const handled =
      handledByRun.get(run.id)?.map((item) => item.operation) ?? noHandled;
    const pendingOrder =
      task.permissionReviewState !== "reviewing" &&
      task.pendingUi?.runId === run.id
        ? task.pendingUi.order
        : null;
    const anchored = byRun.get(run.id) ?? noSubmissions;
    const localInputs = localByRun.get(run.id) ?? noLocal;
    const showRoot =
      run.input.kind !== "retry" &&
      !transferred.has(run.id) &&
      !(run.submission && additional.has(run.submission.operationId)) &&
      !(run.submission?.anchorRunId && ids.has(run.submission.anchorRunId));
    const previous = cache?.get(run);
    if (
      previous &&
      previous.showRoot === showRoot &&
      previous.pendingOrder === pendingOrder &&
      sameMembers(previous.denials, denials, sameSnapshotValue) &&
      sameMembers(previous.handled, handled, sameSnapshotValue) &&
      sameMembers(previous.submissions, anchored, sameSnapshotValue) &&
      sameMembers(previous.local, localInputs)
    )
      return previous;
    const next = runPlan(
      run,
      anchored,
      localInputs,
      showRoot,
      denials,
      handled,
      pendingOrder,
    );
    cache?.set(run, next);
    return next;
  });
  return { before, runs, after, transferred };
}

/**
 * Order belongs to received facts; output slots remain canonical, including
 * empty ones.
 */
export function deriveRunReadingFlow(
  runId: string,
  output: RunOutput,
  inputs: readonly AdditionalInputView[],
  submissions: readonly WaitingInputView[] = [],
  local: readonly LocalReadingInput[] = [],
  segments: readonly ProcessSegment[] = [],
  denials: readonly DeniedOperation[] = [],
  pendingOrder: string | null = null,
  handled: readonly HandledOperation[] = [],
): RunReadingEntry[] {
  const parts = deriveAssistantOutputParts(runId, output);
  const toolSegments = segments.filter((segment) => segment.lastTool);
  // A step's own record names the request that let it run, so a group is given
  // those it may hold, by its range or before it: once it is open, it lists
  // the ones no step of it names.
  const handledBySegment = toolSegments.map((): HandledOperation[] => []);
  const looseHandled: HandledOperation[] = [];
  for (const operation of handled) {
    const order = BigInt(operation.order);
    let index = toolSegments.findIndex(
      (segment) =>
        BigInt(segment.firstOrder) <= order &&
        order <= BigInt(segment.lastOrder),
    );
    if (index < 0)
      index = toolSegments.findIndex(
        (segment) => BigInt(segment.firstOrder) > order,
      );
    if (index < 0) index = toolSegments.length - 1;
    if (index < 0) looseHandled.push(operation);
    else handledBySegment[index]!.push(operation);
  }
  const entries: RunReadingEntry[] = [];
  let start = 0,
    prefixMax = 0;
  let lastAssistant:
    Extract<RunReadingEntry, { kind: "assistant" }> | undefined;
  function appendOutput(end: number) {
    if (end === start) return;
    lastAssistant = {
      kind: "assistant",
      identity: parts[start]!.identity,
      parts: parts.slice(start, end),
      redacted: false,
    };
    if (
      toolSegments.length &&
      lastAssistant.parts.length > 1 &&
      lastAssistant.parts.at(-1)?.disposition !== "commentary"
    ) {
      const answer = lastAssistant.parts.pop()!;
      entries.push(lastAssistant);
      lastAssistant = {
        kind: "assistant",
        identity: answer.identity,
        parts: [answer],
        redacted: false,
      };
    }
    entries.push(lastAssistant);
    start = end;
  }
  type Positioned = {
    anchor: number;
    order: bigint;
    localSequence: number;
    index: number;
    entry: RunReadingEntry;
  };
  const messages: Positioned[] = [
    ...toolSegments.map((segment, index) => ({
      anchor: segment.afterOutputCount,
      order: BigInt(segment.firstOrder),
      localSequence: 0,
      index,
      entry: {
        kind: "group" as const,
        identity: runId + ":group:" + segment.firstOrder,
        segment,
        handled: handledBySegment[index]!.length
          ? handledBySegment[index]!
          : noHandled,
      },
    })),
    ...denials.map((denial, index) => ({
      // Pre-anchor denials can still precede their following tool in the
      // same output slot. Without a later group, keep them before the answer.
      anchor:
        denial.afterOutputCount ??
        segments.find(
          (segment) => BigInt(segment.firstOrder) > BigInt(denial.order),
        )?.afterOutputCount ??
        output.commentary.length,
      order: BigInt(denial.order),
      localSequence: 0,
      index,
      entry: {
        kind: "permission-denied" as const,
        identity: runId + ":permission-denied:" + denial.requestId,
        denial,
      },
    })),
    ...(looseHandled.length === 0
      ? []
      : [
          {
            anchor:
              segments.find(
                (segment) =>
                  BigInt(segment.firstOrder) > BigInt(looseHandled[0]!.order),
              )?.afterOutputCount ?? output.commentary.length,
            order: BigInt(looseHandled[0]!.order),
            localSequence: 0,
            index: 0,
            entry: {
              kind: "permission-handled" as const,
              identity: runId + ":permission-handled",
              handled: looseHandled,
            },
          },
        ]),
    ...(pendingOrder === null
      ? []
      : [
          {
            anchor: parts.length,
            order: BigInt(pendingOrder),
            localSequence: 0,
            index: 0,
            entry: { kind: "pending" as const, identity: runId + ":pending" },
          },
        ]),
    ...inputs.map((input, index) => ({
      anchor: input.afterOutputCount,
      order: BigInt(
        input.submission?.presentationOrder ??
          (segments.length ? input.order : null) ??
          0,
      ),
      localSequence: 0,
      index,
      entry: {
        kind: "input" as const,
        identity: input.operationId
          ? `submission:${input.operationId}`
          : `${runId}:input:${input.id}`,
        input,
      },
    })),
    ...submissions.map((input, index) => ({
      anchor: input.submission.afterOutputCount,
      order: BigInt(input.submission.presentationOrder ?? 0),
      localSequence: 0,
      index: inputs.length + index,
      entry: {
        kind: "submission" as const,
        identity: `submission:${input.submission.operationId}`,
        input,
      },
    })),
    ...local.map((input, index) => ({
      anchor: input.anchor.afterOutputCount,
      order: BigInt(input.anchor.afterPresentationOrder),
      localSequence: input.anchor.sequence + 1,
      index,
      entry: {
        kind: "local" as const,
        identity: `submission:${input.operationId}`,
        operationId: input.operationId,
      },
    })),
  ];
  messages.sort((a, b) =>
    a.order < b.order
      ? -1
      : a.order > b.order
        ? 1
        : a.localSequence - b.localSequence || a.index - b.index,
  );
  for (const message of messages) {
    prefixMax = Math.max(prefixMax, message.anchor);
    appendOutput(Math.min(parts.length, prefixMax));
    entries.push(message.entry);
  }
  appendOutput(parts.length);
  if (output.redacted || output.provisionalRedacted) {
    if (lastAssistant) lastAssistant.redacted = true;
    else
      entries.push({
        kind: "assistant",
        identity: `${runId}:output:0`,
        parts: [],
        redacted: true,
      });
  }
  return entries;
}

/**
 * Derives Renderer-only identities without copying AgentCore segment identity
 * into the product surface. A provisional tail keeps its ordinal when Product
 * later classifies it as commentary or response.
 */
export function deriveAssistantOutputParts(
  runId: string,
  output: RunOutput,
): AssistantOutputPart[] {
  const parts = output.commentary.map(
    (content, ordinal): AssistantOutputPart => ({
      identity: `${runId}:output:${ordinal}`,
      ordinal,
      content,
      disposition: "commentary",
    }),
  );
  const ordinal = output.commentary.length;
  if (output.responseKind !== null) {
    parts.push({
      identity: `${runId}:output:${ordinal}`,
      ordinal,
      content: output.response,
      disposition: output.responseKind,
    });
  } else if (output.provisional || output.provisionalRedacted) {
    parts.push({
      identity: `${runId}:output:${ordinal}`,
      ordinal,
      content: output.provisional,
      disposition: "provisional",
    });
  }
  return parts;
}
