import type {
  ConversationOutputView,
  RunManifest,
  RunView,
} from "../../contracts/contracts.ts";
import {
  outputsByKind,
  outputsEntry,
  sameMembers,
  type RunReadingPlan,
} from "./assistant-output.ts";

/**
 * Turns the Task went through by itself toward its goal, read as one: one line
 * folds what they did, the last reply follows it, and then the files of them
 * all. Only how they are shown: each keeps its record, its place in the
 * conversation and its identity there.
 */
export type GoalStretch = {
  /** Two or more, the earliest first. */
  plans: readonly RunReadingPlan[];
  /** The last turn's flow, with what the earlier ones handed over. */
  flow: RunReadingPlan["flow"];
  /** Media that stays under the turn it was last shown in, for now. */
  kept: { runId: string; media: RunReadingPlan["flow"] } | null;
  /** Nothing goes on any more: the last turn's work folds with the others'. */
  completed: boolean;
  /** What the folded turns took; null where that is not known of them all. */
  elapsedMs: bigint | null;
};

export type GoalStretchCache = WeakMap<RunReadingPlan, GoalStretch>;

/**
 * Whether a turn reads on from the one before it. What the user said, a turn
 * that did not end well and what another application wrote are never folded
 * away: something else begins there.
 */
function goesOn(before: RunReadingPlan, next: RunReadingPlan) {
  return (
    next.run.input.kind === "goal" &&
    next.run.additionalInputs.length === 0 &&
    before.run.phase === "completed" &&
    before.run.additionalInputs.length === 0 &&
    before.submissions.length === 0 &&
    before.local.length === 0
  );
}

/** Each turn that reads with others, by its Run, and the stretch it is in. */
export function goalStretches(
  plans: readonly RunReadingPlan[],
  {
    parted,
    partial,
    inUse,
    cache,
  }: {
    /** Something else reads after this Run. */
    parted: (runId: string) => boolean;
    /** The first stretch began before what is loaded. */
    partial: boolean;
    /** The Run under which a picture is open, or a video or audio plays. */
    inUse: string | null;
    cache: GoalStretchCache;
  },
): ReadonlyMap<string, GoalStretch> {
  const stretches = new Map<string, GoalStretch>();
  for (let start = 0; start < plans.length;) {
    let end = start + 1;
    while (
      end < plans.length &&
      goesOn(plans[end - 1]!, plans[end]!) &&
      !parted(plans[end - 1]!.run.id)
    )
      end++;
    if (end - start > 1) {
      const last = plans[end - 1]!;
      const members = plans.slice(start, end);
      const completed = last.run.phase === "completed";
      const elapsedMs =
        partial && start === 0
          ? null
          : elapsed(completed ? members : members.slice(0, -1));
      const keeps = members.findIndex(({ run }) => run.id === inUse);
      const keptAt = keeps < members.length - 1 ? keeps : -1;
      const previous = cache.get(last);
      const stretch =
        previous?.elapsedMs === elapsedMs &&
        previous.kept?.runId === members[keptAt]?.run.id &&
        sameMembers(previous.plans, members)
          ? previous
          : {
              plans: members,
              ...handOver(members, keptAt),
              completed,
              elapsedMs,
            };
      cache.set(last, stretch);
      for (const { run } of members) stretches.set(run.id, stretch);
    }
    start = end;
  }
  return stretches;
}

function elapsed(plans: readonly RunReadingPlan[]): bigint | null {
  let total = 0n;
  for (const { run } of plans) {
    if (run.elapsedMs == null) return null;
    total += BigInt(run.elapsedMs);
  }
  return total;
}

/**
 * The last turn's flow with the files and media of the turns before it, where
 * its own read. A file that several of them worked on reads once, as the last
 * of them left it. Media down to `keptAt` stays where it is: a picture that is
 * open and a video that plays would close with the move.
 */
function handOver(
  plans: readonly RunReadingPlan[],
  keptAt: number,
): Pick<GoalStretch, "flow" | "kept"> {
  const last = plans.at(-1)!;
  const later = new Set<string>();
  const stays: RunReadingPlan["flow"] = [];
  const media: RunReadingPlan["flow"] = [];
  const files: ConversationOutputView[] = [];
  for (const [index, { run, flow }] of [...plans.entries()].reverse()) {
    if (run !== last.run)
      for (const entry of [...flow].reverse()) {
        if (entry.kind !== "media" && entry.kind !== "outputs") continue;
        const outputs = entry.outputs.filter(
          (output) => output.redacted || !later.has(output.displayPath),
        );
        if (entry.kind === "outputs")
          files.unshift(...outputs.map((one) => ({ ...one, runId: run.id })));
        else if (outputs.length > 0 || entry.left)
          (index <= keptAt ? stays : media).unshift({ ...entry, outputs, run });
      }
    for (const output of run.outputs)
      if (!output.redacted) later.add(output.displayPath);
  }
  const kept =
    keptAt < 0 ? null : { runId: plans[keptAt]!.run.id, media: stays };
  if (media.length === 0 && files.length === 0)
    return { flow: last.flow, kept };
  const flow = last.flow.filter((entry) => {
    if (entry.kind === "media") media.push(entry);
    else if (entry.kind === "outputs")
      files.push(
        ...entry.outputs.map((one) => ({ ...one, runId: last.run.id })),
      );
    else return true;
    return false;
  });
  const closing = flow.findIndex((entry) => entry.kind === "supplement");
  flow.splice(
    last.presentation.active ? closing + 1 : closing,
    0,
    ...media,
    ...(files.length > 0
      ? [outputsEntry(last.run.id, outputsByKind(files))]
      : []),
  );
  return { flow, kept };
}

/**
 * The Run to load down to where the first loaded turn goes on from ones that
 * are not loaded; null where it does not. A page cuts a stretch anywhere, and
 * part of one has neither its time nor its files.
 */
export function goalStretchStart(
  manifest: readonly RunManifest[],
  first: RunView | undefined,
): string | null {
  if (first?.input.kind !== "goal" || first.additionalInputs.length > 0)
    return null;
  let start: string | null = null;
  for (
    let at = manifest.findIndex((run) => run.id === first.id) - 1;
    at >= 0 && manifest[at]!.phase === "completed";
    at--
  ) {
    start = manifest[at]!.id;
    // Only a turn with a message of its own has words.
    if (manifest[at]!.excerpt !== "") break;
  }
  return start;
}
