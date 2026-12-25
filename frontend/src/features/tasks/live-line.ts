import { useLayoutEffect, useReducer, useRef, useState } from "react";

import type { ProcessStep } from "../../contracts/contracts.ts";
import type { MessageId } from "../../i18n/context.ts";
import type { ProcessSegment } from "./assistant-output.ts";
import type { RunPresentation } from "./run-presentation.ts";

/** Which attempt at reaching the model comes next, and how soon. */
export type ProviderRetry = { attempt: string; max: string; delayMs: string };

/** What a working Run's one line is about, from the Host's facts alone. */
export type LiveTarget =
  /** The Run itself: starting, stopping, waiting for the user, out of sync. */
  | { kind: "state"; message: MessageId; retry?: ProviderRetry }
  /** A call in flight, and how many others are. */
  | {
      kind: "step";
      step: ProcessStep;
      others: number;
      startedAtMs: string | null;
    }
  /** The last call failed and none has started since. */
  | { kind: "failed"; step: ProcessStep }
  /** The model has the turn: it thinks, or writes the next call. */
  | { kind: "working" };

export function liveTarget({
  presentation,
  synchronized,
  requestingStop,
  reviewingPermission,
  segments,
  current,
}: {
  presentation: RunPresentation;
  synchronized: boolean;
  requestingStop: boolean;
  reviewingPermission: boolean;
  segments: readonly ProcessSegment[];
  /** The group the line stands in, if it does in one. */
  current: ProcessSegment | null;
}): LiveTarget | null {
  const { activity } = presentation;
  if (!activity) return null;
  if (!synchronized)
    return { kind: "state", message: "run.activity.unsynchronized" };
  if (activity.kind === "stopping")
    return { kind: "state", message: "task.phase.stopping" };
  if (requestingStop)
    return { kind: "state", message: "run.activity.requesting_stop" };
  switch (activity.kind) {
    case "queued":
      return { kind: "state", message: "run.activity.queued" };
    case "starting":
      return { kind: "state", message: "run.activity.starting" };
    case "retrying_provider": {
      const { attempt, max, delayMs } = activity;
      return {
        kind: "state",
        message: "run.activity.retrying_provider",
        ...(attempt && max && delayMs && { retry: { attempt, max, delayMs } }),
      };
    }
    case "compacting_context":
      return { kind: "state", message: "run.activity.compacting_context" };
    case "finalizing":
      return { kind: "state", message: "run.activity.finishing" };
    case "waiting_user":
      // A request the reviewer has is not the user's to answer.
      return reviewingPermission
        ? { kind: "working" }
        : { kind: "state", message: "run.activity.waiting_user" };
    case "executing_tools": {
      let at: ProcessSegment | undefined;
      for (const segment of segments) if (segment.running) at = segment;
      // Handing a file over is its card, which names it.
      if (!at?.running || at.running.kind === "deliver_file") break;
      const { startedAtMs, ...step } = at.running;
      return { kind: "step", step, others: at.runningCount - 1, startedAtMs };
    }
  }
  if (current?.lastTool?.state === "failed" && !current.runningCount) {
    const { state: _failed, ...step } = current.lastTool;
    return { kind: "failed", step };
  }
  return { kind: "working" };
}

/** A step's words stay long enough to be read, however short the step. */
export const stepReadMs = 1200;
/** A failure stays a little longer, then the line says the Run goes on. */
export const failureReadMs = 1600;
export const failureShownMs = 3000;
/** Between two steps the last one's words stay this long. */
export const workingDelayMs = 1000;

function identity(target: LiveTarget): string {
  switch (target.kind) {
    case "state":
      return `state:${target.message}`;
    case "working":
      return "working";
    default:
      return `${target.kind}:${target.step.order}`;
  }
}

export type LinePace = {
  target: LiveTarget;
  /** When it began to show. */
  since: number;
  /** The failure that had its time, so it does not come back. */
  told: string | null;
};

/**
 * What the line shows next, and when to look again. Waiting only ever delays
 * one step's words behind another's: what the Run itself is in, and a
 * failure, show at once, and what comes after them never waits longer than
 * the words before it had to stand.
 */
export function paceLine(
  shown: LinePace,
  want: LiveTarget,
  /** Since when it is wanted. */
  wantedSince: number,
  now: number,
  /** What shows is told elsewhere by now, so it need not stay to be read. */
  toldElsewhere = false,
): { shown: LinePace; again: number | null } {
  const showing = shown.target;
  const show = (target: LiveTarget, told = shown.told) => ({
    shown: { target, since: now, told },
    again: null,
  });
  const after = (due: number, target: LiveTarget) =>
    now >= due ? show(target) : { shown, again: due };
  if (want.kind === "failed" && shown.told === want.step.order) {
    // It was told: once read, the line says the Run goes on.
    if (showing.kind === "failed")
      return after(shown.since + failureShownMs, { kind: "working" });
    return showing.kind === "working"
      ? { shown, again: null }
      : show({ kind: "working" });
  }
  if (identity(want) === identity(showing)) return { shown, again: null };
  if (want.kind === "failed") return show(want, want.step.order);
  if (
    toldElsewhere ||
    want.kind === "state" ||
    showing.kind === "state" ||
    showing.kind === "working"
  )
    return show(want);
  const read =
    shown.since + (showing.kind === "failed" ? failureReadMs : stepReadMs);
  if (want.kind === "step") return after(read, want);
  return after(
    showing.kind === "failed"
      ? shown.since + failureShownMs
      : Math.max(read, wantedSince + workingDelayMs),
    want,
  );
}

/**
 * The line's target at a pace it can be read at. `hasCard` tells whether a
 * file reads on a card: a step that ended then leaves its name to that.
 */
export function useLiveLine(
  want: LiveTarget,
  hasCard: (path: string) => boolean,
): LiveTarget {
  const wanted = identity(want);
  const [shown, setShown] = useState<LinePace>(() => ({
    target: want,
    since: performance.now(),
    told: want.kind === "failed" ? want.step.order : null,
  }));
  const [round, look] = useReducer((n: number) => n + 1, 0);
  const since = useRef({ wanted, at: shown.since });
  const showing = shown.target;
  const toldElsewhere =
    showing.kind === "step" &&
    showing.step.target !== null &&
    hasCard(showing.step.target);
  // Before paint: what must show at once never shows a frame late.
  useLayoutEffect(() => {
    const now = performance.now();
    if (since.current.wanted !== wanted) since.current = { wanted, at: now };
    const next = paceLine(shown, want, since.current.at, now, toldElsewhere);
    if (next.shown !== shown) setShown(next.shown);
    if (next.again === null) return;
    const timer = window.setTimeout(look, Math.max(0, next.again - now));
    return () => window.clearTimeout(timer);
    // `want` is new on every snapshot; what it is about is its identity.
  }, [wanted, shown, round, toldElsewhere]);
  // The same step may have news: others beside it, or its start.
  if (identity(showing) === wanted) return want;
  return showing.kind === "step"
    ? { ...showing, others: 0, startedAtMs: null }
    : showing;
}
