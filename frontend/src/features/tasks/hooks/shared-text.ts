import { useEffect, useState } from "react";
import type {
  SharedMessage,
  SharedMessagesPage,
  TaskView,
} from "../../../contracts/contracts.ts";
import {
  useHostClient,
  useHostSession,
} from "../../../services/react/host.tsx";

/** Everything the Host holds of one version, from the first message it holds. */
export type SharedText = {
  version: number;
  first: number;
  messages: SharedMessage[];
};
type Content = NonNullable<NonNullable<TaskView["sharing"]>["content"]>;
type Held = {
  owner: string;
  adopted: SharedText | null;
  latest: { text: SharedText; content: Content } | null;
};

/** Null once the Host holds another version. */
async function readAll(
  version: number,
  read: (
    from: number,
  ) => Promise<
    Pick<SharedMessagesPage, "state" | "first" | "messages" | "next">
  >,
): Promise<SharedText | null> {
  const messages: SharedMessage[] = [];
  let first = 0;
  for (let from: number | null = 0; from !== null;) {
    const page = await read(from);
    if (page.state === "stale") return null;
    if (from === 0) first = page.first;
    messages.push(...page.messages);
    from = page.next;
  }
  return { version, first, messages };
}

/**
 * What others wrote into the conversation a Task shares: `adopted`, which the
 * Task's history places among its Runs, and `latest`, which it has not taken
 * in yet. A new version replaces the old one once all of it is here, and what
 * was the latest stays until it is here as adopted. `epoch` is the Host's
 * security epoch: text sanitized under another one is not shown.
 */
export function useSharedText(task: TaskView | undefined, epoch: string) {
  const client = useHostClient();
  const { generation, unavailable } = useHostSession();
  const taskId = task?.id;
  const owner = `${generation}:${epoch}:${taskId}`;
  const [state, setState] = useState<Held>({
    owner,
    adopted: null,
    latest: null,
  });
  const held =
    state.owner === owner ? state : { owner, adopted: null, latest: null };
  const adoptedVersion = task?.sharedSegments?.version ?? null;
  const content = task?.sharing?.content ?? null;
  const latestVersion = content?.version ?? null;
  const change = (part: Partial<Held>) =>
    setState((old) => ({
      ...(old.owner === owner ? old : { adopted: null, latest: null }),
      ...part,
      owner,
    }));
  useEffect(() => {
    if (unavailable || taskId === undefined || adoptedVersion === null) return;
    let current = true;
    readAll(adoptedVersion, (from) =>
      client.tasks.sharedMessages(taskId, adoptedVersion, from),
    )
      .then((text) => {
        if (current && text)
          change({
            adopted: text,
            ...(latestVersion === null ? { latest: null } : {}),
          });
      })
      // What is on screen stays; the next version is read again.
      .catch(() => undefined);
    return () => {
      current = false;
    };
  }, [client, owner, adoptedVersion, latestVersion === null, unavailable]);
  useEffect(() => {
    if (unavailable || taskId === undefined || content === null) return;
    let current = true;
    readAll(content.version, (from) =>
      client.tasks.sharedMessages(taskId, content.version, from),
    )
      .then((text) => {
        if (current && text) change({ latest: { text, content } });
      })
      .catch(() => undefined);
    return () => {
      current = false;
    };
  }, [client, owner, latestVersion, unavailable]);
  const arrived = held.adopted?.version === adoptedVersion;
  return {
    adopted: held.adopted,
    /** `adopted` is all there is to show of what the history names now. */
    arrived: arrived && adoptedVersion !== null,
    latest:
      content !== null || (adoptedVersion !== null && !arrived)
        ? held.latest
        : null,
  };
}
