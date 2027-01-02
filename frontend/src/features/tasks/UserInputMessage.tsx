import type { ReactNode } from "react";
import { Message } from "../../components/ai/index.ts";
import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n } from "../../i18n/context.ts";

/** The user's own words, as typed; a selection of them can be quoted. */
export function MessageText({ children }: { children: string }) {
  return (
    <p
      className="task-input-copy"
      data-quote-source="user"
      data-quote-verbatim=""
    >
      {children}
    </p>
  );
}

/** A message's words; the one that sets `goal` has that, beside its tag. */
export function SentText({
  goal,
  children,
}: {
  goal: string | null;
  children: string;
}) {
  const { t } = useI18n();
  if (goal === null) return <MessageText>{children}</MessageText>;
  return (
    <div className="task-skill-input">
      <span className="skill-message-tag">
        <Icon name="goal" />
        {t("goal.label")}
      </span>
      <MessageText>{goal}</MessageText>
    </div>
  );
}

export function SkillMessageBody({
  skill,
}: {
  skill: {
    displayName: string;
    invocationName: string;
    argumentValues: readonly string[];
  };
}) {
  return (
    <div className="task-skill-input">
      <span className="skill-message-tag">
        <Icon name="skills" />
        {skill.displayName || skill.invocationName}
      </span>
      {skill.argumentValues.length > 0 && (
        <MessageText>{skill.argumentValues.join("\n")}</MessageText>
      )}
    </div>
  );
}

/** The same user-message surface serves local, waiting and executing input. */
export function UserInputMessage({
  operationId,
  inputId,
  readingId,
  className = "",
  children,
  footer,
  notice,
}: {
  operationId?: string;
  inputId?: string;
  readingId?: string;
  className?: string;
  /** Absent for a retry, which has no message: only its notice reads. */
  children?: ReactNode;
  footer?: ReactNode;
  notice?: ReactNode;
}) {
  return (
    <div
      className={`additional-input ${className}`.trim()}
      data-operation-id={operationId}
      data-input-id={inputId}
      data-reading-id={
        readingId ?? (operationId ? `submission:${operationId}` : undefined)
      }
    >
      {children && (
        <Message role="user" tabIndex={-1} className="focus-ring">
          {children}
        </Message>
      )}
      {footer}
      {notice}
    </div>
  );
}
