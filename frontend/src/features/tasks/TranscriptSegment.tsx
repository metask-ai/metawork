import { useEffect, useRef, useState, type ReactNode } from "react";

import type {
  TranscriptBlock,
  TranscriptMessage,
  TranscriptPage,
  TranscriptSegment,
} from "../../bridge/saved-sessions.ts";
import { Markdown, Message } from "../../components/ai/index.ts";
import { Button } from "../../components/ui/button.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n } from "../../i18n/context.ts";
import { UserInputMessage } from "./UserInputMessage.tsx";

/** How many messages one read asks for. */
export const transcriptPageMessages = 24;

export type TranscriptRead = (
  taskId: string,
  range: { fromIndex: string; toIndex: string | null; before: string | null },
  limit: number,
) => Promise<TranscriptPage>;

type Loaded = {
  /** Oldest first. */
  messages: TranscriptMessage[];
  /** Where an earlier page ends; null once the segment's start is reached. */
  previousBefore: string | null;
};

/**
 * Takes in a fresh read of the newest page. Earlier messages that were loaded
 * stay when the page begins right after them; otherwise messages in between
 * were never read, and the page stands alone with its own cursor.
 */
function mergeNewest(
  loaded: Loaded | null,
  page: Extract<TranscriptPage, { state: "ready" }>,
): Loaded {
  const first = page.messages[0];
  if (!loaded || !first)
    return (
      loaded ?? { messages: page.messages, previousBefore: page.previousBefore }
    );
  const kept = loaded.messages.filter(
    (message) => BigInt(message.index) < BigInt(first.index),
  );
  const last = kept.at(-1);
  if (
    !last ||
    page.previousBefore === null ||
    BigInt(page.previousBefore) > BigInt(last.index) + 1n
  )
    return { messages: page.messages, previousBefore: page.previousBefore };
  return {
    messages: [...kept, ...page.messages],
    previousBefore: loaded.previousBefore,
  };
}

/**
 * The messages of a Task's saved session that no Run of the Task produced,
 * shown where they stand in the Conversation: a session the Task was opened
 * on, or turns the MetaCodes CLI added. They are read from the session
 * itself, newest page first, and carry none of a Run's controls.
 */
export function TranscriptSegmentView({
  taskId,
  segment,
  read,
  whenEmpty = null,
}: {
  taskId: string;
  segment: TranscriptSegment;
  read: TranscriptRead;
  /** Shown instead once the segment turns out to hold nothing. */
  whenEmpty?: ReactNode;
}) {
  const { t } = useI18n();
  const [loaded, setLoaded] = useState<Loaded | null>(null);
  const [failed, setFailed] = useState(false);
  const [loadingEarlier, setLoadingEarlier] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const { fromIndex, toIndex } = segment;
  // One identity per stretch: a different stretch starts from nothing.
  const identity = `${taskId}:${fromIndex}:${toIndex ?? ""}`;
  const current = useRef(identity);
  current.current = identity;

  useEffect(() => {
    let live = true;
    setLoaded(null);
    setFailed(false);
    setLoadingEarlier(false);
    const load = () => {
      void read(
        taskId,
        { fromIndex, toIndex, before: null },
        transcriptPageMessages,
      )
        .then((page) => {
          if (!live) return;
          if (page.state !== "ready") return setFailed(true);
          setFailed(false);
          setLoaded((previous) => mergeNewest(previous, page));
        })
        .catch(() => {
          if (live) setFailed(true);
        });
    };
    load();
    // Only AgentCore knows what a session gained while this window was not
    // looked at: the MetaCodes CLI may have continued it. So a stretch that
    // runs to the session's end is read again when the window comes back.
    if (toIndex !== null)
      return () => {
        live = false;
      };
    const refresh = () => {
      if (document.visibilityState === "visible") load();
    };
    window.addEventListener("focus", refresh);
    document.addEventListener("visibilitychange", refresh);
    return () => {
      live = false;
      window.removeEventListener("focus", refresh);
      document.removeEventListener("visibilitychange", refresh);
    };
  }, [read, taskId, fromIndex, toIndex, attempt]);

  function loadEarlier() {
    const before = loaded?.previousBefore;
    if (!before || loadingEarlier) return;
    setLoadingEarlier(true);
    void read(taskId, { fromIndex, toIndex, before }, transcriptPageMessages)
      .then((page) => {
        if (current.current !== identity) return;
        if (page.state !== "ready") return setFailed(true);
        setFailed(false);
        setLoaded((previous) =>
          previous && previous.previousBefore === before
            ? {
                messages: [...page.messages, ...previous.messages],
                previousBefore: page.previousBefore,
              }
            : previous,
        );
      })
      .catch(() => {
        if (current.current === identity) setFailed(true);
      })
      .finally(() => {
        if (current.current === identity) setLoadingEarlier(false);
      });
  }

  // A page whose messages are all hidden shows nothing, while earlier ones
  // may: keep reading back until something shows or the stretch is spent.
  const hollow =
    loaded !== null &&
    loaded.messages.length === 0 &&
    loaded.previousBefore !== null &&
    !failed;
  useEffect(() => {
    if (hollow && !loadingEarlier) loadEarlier();
  });

  if (!loaded || hollow) {
    if (!failed) return null;
    return (
      <p
        className="projection-notice transcript-segment-notice"
        role="alert"
        data-transcript-segment={identity}
      >
        {t("transcript.unavailable")}{" "}
        <button
          type="button"
          className="transcript-inline-action focus-ring"
          onClick={() => setAttempt((value) => value + 1)}
        >
          {t("transcript.retry")}
        </button>
      </p>
    );
  }
  if (loaded.messages.length === 0) return whenEmpty;
  return (
    <section
      className="transcript-segment"
      aria-label={t("transcript.caption")}
      data-transcript-segment={identity}
    >
      <p className="transcript-segment-caption" role="note">
        <Icon name="history" />
        {t("transcript.caption")}
      </p>
      {loaded.previousBefore !== null && (
        <Button
          className="transcript-load-earlier"
          variant="ghost"
          size="sm"
          disabled={loadingEarlier}
          onClick={loadEarlier}
        >
          {t(loadingEarlier ? "common.loading" : "transcript.load_earlier")}
        </Button>
      )}
      {failed && (
        <p className="projection-notice transcript-segment-notice" role="alert">
          {t("transcript.unavailable")}
        </p>
      )}
      {loaded.messages.map((message) => (
        <TranscriptMessageView key={message.index} message={message} />
      ))}
    </section>
  );
}

function TranscriptMessageView({ message }: { message: TranscriptMessage }) {
  const { t } = useI18n();
  const readingId = `transcript:${message.index}`;
  const text = message.blocks.filter((block) => block.kind === "text");
  const other = message.blocks.filter((block) => block.kind !== "text");
  const cut =
    message.truncated || text.some((block) => block.truncated) ? (
      <p className="projection-note">{t("transcript.truncated")}</p>
    ) : null;
  if (message.role === "user") {
    // A user message that only returns tool results is the Conversation's
    // plumbing: it reads as activity, not as something the user said.
    if (text.length === 0 && other.every((block) => block.kind !== "image"))
      return (
        <div className="transcript-activity" data-reading-id={readingId}>
          {other.map((block, index) => (
            <TranscriptActivity key={index} block={block} />
          ))}
        </div>
      );
    return (
      <>
        <UserInputMessage readingId={readingId} className="transcript-user">
          {text.map((block, index) => (
            <p className="task-input-copy" key={index}>
              {block.text}
            </p>
          ))}
          {other
            .filter((block) => block.kind === "image")
            .map((_, index) => (
              <p className="transcript-image" key={`image:${index}`}>
                <Icon name="paperclip" />
                {t("transcript.image")}
              </p>
            ))}
          {cut}
        </UserInputMessage>
        {other.some((block) => block.kind !== "image") && (
          <div className="transcript-activity">
            {other
              .filter((block) => block.kind !== "image")
              .map((block, index) => (
                <TranscriptActivity key={index} block={block} />
              ))}
          </div>
        )}
      </>
    );
  }
  return (
    <>
      {text.length > 0 && (
        <Message
          role="assistant"
          className="run-assistant-output transcript-assistant"
          data-reading-id={readingId}
        >
          {text.map((block, index) => (
            <Markdown
              className="assistant-output-part agent-response"
              key={index}
            >
              {block.text}
            </Markdown>
          ))}
          {cut}
        </Message>
      )}
      {other.length > 0 && (
        <div
          className="transcript-activity"
          data-reading-id={text.length ? undefined : readingId}
        >
          {other.map((block, index) => (
            <TranscriptActivity key={index} block={block} />
          ))}
        </div>
      )}
    </>
  );
}

/** A tool call, its result or an image: one closed line, opened on demand. */
function TranscriptActivity({ block }: { block: TranscriptBlock }) {
  const { t } = useI18n();
  if (block.kind === "image")
    return (
      <p className="transcript-image">
        <Icon name="paperclip" />
        {t("transcript.image")}
      </p>
    );
  const label =
    block.kind === "tool_use"
      ? t("transcript.tool_call", { name: block.name || t("transcript.tool") })
      : t(
          block.isError
            ? "transcript.tool_result_failed"
            : "transcript.tool_result",
        );
  if (!block.text)
    return (
      <p className="transcript-tool" data-error={block.isError || undefined}>
        <Icon name="terminal" />
        {label}
      </p>
    );
  return (
    <details
      className="transcript-tool"
      data-error={block.isError || undefined}
    >
      <summary className="focus-ring">
        <Icon name="terminal" />
        {label}
      </summary>
      <pre>{block.text}</pre>
      {block.truncated && (
        <p className="projection-note">{t("transcript.truncated")}</p>
      )}
    </details>
  );
}
