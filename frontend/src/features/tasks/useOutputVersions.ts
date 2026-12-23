import { useEffect, useMemo, useState } from "react";
import type {
  ConversationOutputView,
  OutputVersionView,
  RunManifest,
} from "../../contracts/contracts.ts";
import { useI18n } from "../../i18n/context.ts";
import { railEntries } from "./conversation-rail.ts";
import type { OutputVersionsLoader } from "./reply-files.ts";
import { formatRunTimestamp } from "./run-presentation.ts";

/** The first version first; null until the Host answered. */
export type OutputVersions = readonly OutputVersionView[] | "failed" | null;

/**
 * An output's versions, asked for while there is a loader and again when a
 * turn left another one. What was answered stays until the next answer.
 */
export function useOutputVersions(
  taskId: string,
  output: ConversationOutputView,
  load: OutputVersionsLoader | undefined,
): OutputVersions {
  const [versions, setVersions] = useState<OutputVersions>(null);
  const asked = JSON.stringify([
    taskId,
    output.runId,
    output.id,
    output.versionCount,
    output.contentVersion,
  ]);
  useEffect(() => {
    if (!load) return;
    let current = true;
    const [task, runId, outputId] = JSON.parse(asked) as string[];
    load(task, runId, outputId).then(
      (answer) => {
        // An output that is gone by now has none.
        if (current) setVersions(answer.length ? answer : "failed");
      },
      () => {
        if (current) setVersions("failed");
      },
    );
    return () => {
      current = false;
    };
  }, [asked, load]);
  return versions;
}

/** Which turn a Run reads under, and when it was sent. */
export type RunLabels = (runId: string) => string;

export function useRunLabels(manifest: readonly RunManifest[]): RunLabels {
  const { t, locale } = useI18n();
  return useMemo(() => {
    const turns = railEntries(manifest);
    return (runId) => {
      const run = manifest.find((item) => item.id === runId);
      // A retry reads under the turn it retried.
      const turn = turns
        .filter((entry) => BigInt(entry.runId) <= BigInt(runId))
        .at(-1);
      return [
        turn && t("task.rail.turn", { turn: String(turn.turn) }),
        run &&
          formatRunTimestamp(locale, run.submittedAtUnixMs, Date.now())
            ?.absolute,
      ]
        .filter(Boolean)
        .join(" · ");
    };
  }, [manifest, t, locale]);
}
