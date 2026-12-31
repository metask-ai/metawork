import {
  useEffect,
  useId,
  useMemo,
  useRef,
  useState,
  type PointerEvent,
} from "react";

import type { SkillCatalogView } from "../../contracts/contracts.ts";
import { SkillOptionContent } from "./SkillOptionContent.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n, type MessageId } from "../../i18n/context.ts";
import {
  resolveSlashCandidates,
  type SlashCandidate,
  type SlashCommandDisabledReason,
  type SlashCommandState,
  type SlashInput,
} from "./slash.ts";

const commandMessageIds: Record<
  SlashCommandState["name"],
  { label: MessageId; description: MessageId }
> = {
  new: { label: "slash.command.new", description: "slash.command.new_help" },
  compact: {
    label: "slash.command.compact",
    description: "slash.command.compact_help",
  },
  goal: { label: "slash.command.goal", description: "slash.command.goal_help" },
};

const disabledReasonMessageIds: Record<SlashCommandDisabledReason, MessageId> =
  {
    already_new_task: "slash.disabled_already_new_task",
    task_busy: "slash.disabled_task_busy",
    no_history: "slash.disabled_no_history",
    unavailable: "slash.disabled_unavailable",
  };

export function slashOptionId(key: string) {
  return `slash-option-${key.replaceAll(":", "-")}`;
}

export function SlashMenu({
  input,
  commands,
  catalog,
  skillsOnly,
  activeKey,
  onActiveKey,
  onChoose,
  onRefresh,
}: {
  input: SlashInput;
  commands: readonly SlashCommandState[];
  catalog: SkillCatalogView;
  skillsOnly: boolean;
  activeKey: string | null;
  onActiveKey: (key: string | null) => void;
  onChoose: (candidate: SlashCandidate) => void;
  onRefresh: () => void;
}) {
  const { t } = useI18n();
  const headingId = useId();
  const candidates = useMemo(
    () =>
      resolveSlashCandidates({
        input,
        commands,
        catalog,
        skillsOnly,
      }),
    [catalog, commands, input, skillsOnly],
  );
  const [pointerInside, setPointerInside] = useState(false);
  const pointerPosition = useRef<{ x: number; y: number } | null>(null);

  function handleHover(event: PointerEvent<HTMLDivElement>) {
    const option = (event.target as Element).closest<HTMLElement>(
      "[data-candidate-key]",
    );
    setPointerInside(Boolean(option));
    // Scrolling can retarget both pointerover and pointermove at a stationary pointer.
    const { clientX: x, clientY: y } = event;
    if (pointerPosition.current?.x === x && pointerPosition.current.y === y)
      return;
    pointerPosition.current = { x, y };
    const key = option?.dataset.candidateKey;
    if (key && key !== activeKey && !option.dataset.disabled) onActiveKey(key);
  }

  useEffect(() => {
    if (activeKey && candidates.some((item) => item.key === activeKey)) return;
    onActiveKey(candidates.find((item) => item.enabled)?.key ?? null);
  }, [activeKey, candidates, onActiveKey]);

  const commandCandidates = candidates.filter(
    (candidate) => candidate.kind === "command",
  );
  const skillCandidates = candidates.filter(
    (candidate) => candidate.kind === "skill",
  );
  const catalogUsable =
    catalog.availability === "ready" || catalog.availability === "degraded";
  const shortcuts = (
    <span className="slash-shortcuts" aria-hidden="true">
      <kbd>↑↓</kbd>
      <kbd>Enter</kbd>
      <kbd>Esc</kbd>
    </span>
  );

  function renderCandidate(candidate: SlashCandidate) {
    const label =
      candidate.kind === "command"
        ? t(commandMessageIds[candidate.name].label)
        : candidate.displayName &&
            candidate.displayName.toLowerCase() !==
              candidate.invocationName.toLowerCase()
          ? candidate.displayName
          : null;
    const description =
      candidate.kind === "command"
        ? t(commandMessageIds[candidate.name].description)
        : candidate.description;
    return (
      <button
        id={slashOptionId(candidate.key)}
        key={candidate.key}
        className="slash-option focus-ring"
        data-candidate-key={candidate.key}
        data-kind={candidate.kind}
        type="button"
        role="option"
        tabIndex={-1}
        aria-selected={activeKey === candidate.key}
        aria-disabled={!candidate.enabled}
        data-active={activeKey === candidate.key}
        data-disabled={!candidate.enabled || undefined}
        onMouseDown={(event) => event.preventDefault()}
        onClick={() => {
          if (candidate.enabled) onChoose(candidate);
        }}
      >
        {candidate.kind === "skill" ? (
          <SkillOptionContent
            displayName={candidate.displayName}
            invocationName={candidate.invocationName}
            description={candidate.description}
          />
        ) : (
          <>
            <span className="slash-option-identity">
              <Icon
                name={candidate.kind === "command" ? "terminal" : "skills"}
              />
              <span className="slash-option-invocation">
                {candidate.invocation.slice(1)}
              </span>
              {label && <span className="slash-option-label">{label}</span>}
            </span>
            <span className="slash-option-description">
              {candidate.kind === "command" && candidate.disabledReason
                ? t(disabledReasonMessageIds[candidate.disabledReason])
                : description || t("slash.no_description")}
            </span>
          </>
        )}
      </button>
    );
  }

  return (
    <div
      className="slash-menu"
      role="listbox"
      id="composer-slash-menu"
      aria-labelledby={headingId}
      data-pointer-inside={pointerInside || undefined}
      onPointerOver={handleHover}
      onPointerMove={handleHover}
      onPointerLeave={() => {
        pointerPosition.current = null;
        setPointerInside(false);
      }}
    >
      <span id={headingId} className="sr-only">
        {t("slash.title")}
      </span>
      {!skillsOnly && commandCandidates.length > 0 && (
        <section
          className="slash-group"
          role="group"
          aria-label={t("slash.group.commands")}
        >
          <div className="slash-group-heading">
            {t("slash.group.commands")}
            {shortcuts}
          </div>
          {commandCandidates.map(renderCandidate)}
        </section>
      )}
      <section
        className="slash-group"
        role="group"
        aria-label={t("slash.group.skills")}
      >
        <div className="slash-group-heading">
          {t("slash.group.skills")}
          {(skillsOnly || commandCandidates.length === 0) && shortcuts}
        </div>
        {!catalogUsable ? (
          <div className="slash-catalog-state">
            <span>
              {t(
                catalog.availability === "loading"
                  ? "slash.skills_loading"
                  : "slash.skills_unavailable",
              )}
            </span>
            <button
              type="button"
              className="slash-refresh focus-ring"
              onMouseDown={(event) => event.preventDefault()}
              onClick={onRefresh}
            >
              {t("slash.refresh")}
            </button>
          </div>
        ) : skillCandidates.length > 0 ? (
          skillCandidates.map(renderCandidate)
        ) : (
          <p className="slash-empty">
            {t(skillsOnly ? "slash.no_skills" : "slash.no_matches")}
          </p>
        )}
      </section>
    </div>
  );
}
