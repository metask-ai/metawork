import type { InputSizeLimit, TaskSummary } from "../../contracts/contracts.ts";
import { goalWords } from "../../contracts/goal-command.ts";
import type { MessageQuote } from "../../contracts/message-quotes.ts";
import { MessageQuotes } from "../../components/QuoteCard.tsx";
import { Button } from "../../components/ui/button.tsx";
import { useI18n, type MessageId } from "../../i18n/context.ts";
import { MessageInfoBar } from "./MessageInfoBar.tsx";
import { StartingLine } from "./RunProcess.tsx";
import {
  SentText,
  SkillMessageBody,
  UserInputMessage,
} from "./UserInputMessage.tsx";

/**
 * What a message sent from the Composer holds while the Host has not shown
 * it yet. The Composer keeps the record; this is the part the message shows,
 * which its record has as it is.
 */
export type LocalSubmissionEntry = {
  operationId: string;
  state: "submitting" | "accepted" | "unknown" | "failed" | "cancelled";
  reason?: string;
  blockingTaskId?: string;
  inputSize?: InputSizeLimit;
  draft: { quotes: readonly MessageQuote[] } & (
    | { kind: "text"; text: string }
    | {
        kind: "skill";
        displayName: string;
        invocationName: string;
        argumentValues: readonly string[];
      }
    | {
        kind: "multimodal";
        text: string;
        skill: { displayName: string; invocationName: string } | null;
        attachments: readonly { token: string; displayName: string }[];
      }
  );
};

/**
 * A message sent from the Composer that the Host has not shown yet: its
 * state, why it did not run, and for one that did not run, sending it again
 * from its own record or deleting it. Neither touches the Composer (#701).
 */
export function LocalSubmissionMessage({
  entry,
  tasks,
  onResend,
  resendDisabled,
  onDelete,
}: {
  entry: LocalSubmissionEntry;
  /** The listed Tasks, for the title of a Task that held this one back. */
  tasks: readonly TaskSummary[];
  /** Sends it again; absent while the Host's answer is not definite. */
  onResend?: () => void;
  /** The conversation takes no message now. */
  resendDisabled: boolean;
  onDelete(): void;
}) {
  const { t } = useI18n();
  return (
    <UserInputMessage
      className="local-input-submissions"
      operationId={entry.operationId}
      // It has the height the Host's record of the message will have.
      footer={<MessageInfoBar role="user" />}
      notice={
        <>
          {entry.state === "submitting" || entry.state === "accepted" ? (
            <StartingLine />
          ) : (
            <p className="projection-note">
              {t(
                entry.state === "unknown"
                  ? "input.unknown"
                  : entry.state === "cancelled"
                    ? "input.cancelled"
                    : "input.unexecuted",
              )}
            </p>
          )}
          {entry.reason && (
            <p className="projection-note">
              {t(`mutation.reason.${entry.reason}` as MessageId, {
                task:
                  tasks.find((task) => task.id === entry.blockingTaskId)
                    ?.title ||
                  entry.blockingTaskId ||
                  "",
              })}
            </p>
          )}
          {entry.inputSize && (
            <p className="projection-note">
              {t("input.size_limit", entry.inputSize)}
            </p>
          )}
          {(entry.state === "failed" || entry.state === "cancelled") && (
            <div className="flex flex-wrap gap-2">
              {onResend && (
                <Button
                  type="button"
                  variant="secondary"
                  size="sm"
                  disabled={resendDisabled}
                  onClick={onResend}
                >
                  {t("input.resend")}
                </Button>
              )}
              <Button
                type="button"
                variant="ghost"
                size="sm"
                onClick={onDelete}
              >
                {t("input.delete")}
              </Button>
            </div>
          )}
        </>
      }
    >
      <MessageQuotes quotes={entry.draft.quotes} />
      {entry.draft.kind === "skill" ? (
        <SkillMessageBody skill={entry.draft} />
      ) : entry.draft.kind === "multimodal" && entry.draft.skill ? (
        <SkillMessageBody
          skill={{
            ...entry.draft.skill,
            argumentValues: entry.draft.text ? [entry.draft.text] : [],
          }}
        />
      ) : (
        <SentText goal={goalWords(entry.draft.text)}>
          {entry.draft.text}
        </SentText>
      )}
      {entry.draft.kind === "multimodal" &&
        entry.draft.attachments.map((attachment) => (
          <p key={attachment.token}>{attachment.displayName}</p>
        ))}
    </UserInputMessage>
  );
}
