import { SkillOptionContent } from "./SkillOptionContent.tsx";
import type { RefObject } from "react";

import type { SkillCatalogView } from "../../contracts/contracts.ts";
import { Button } from "../../components/ui/button.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { Menu } from "../../components/ui/menu.tsx";
import { useI18n } from "../../i18n/context.ts";
import { resolveSlashCandidates, type SlashCandidate } from "./slash.ts";

export function ComposerAddMenu({
  triggerRef,
  disabled,
  attachmentsEnabled,
  skillText,
  skillCatalog,
  onChooseAttachments,
  onReferenceFiles,
  onRefreshSkills,
  onChooseSkill,
  onChooseGoal,
  onOpenConnectors,
}: {
  triggerRef: RefObject<HTMLButtonElement | null>;
  disabled: boolean;
  attachmentsEnabled: boolean;
  skillText: string | null;
  skillCatalog: SkillCatalogView;
  onChooseAttachments: () => void;
  onReferenceFiles?: () => void;
  onRefreshSkills: () => void;
  onOpenConnectors?: () => void;
  onChooseSkill: (
    candidate: Extract<SlashCandidate, { kind: "skill" }>,
  ) => void;
  /** Absent beside a Skill, which a goal does not go with. */
  onChooseGoal?: () => void;
}) {
  const { t } = useI18n();
  const skills =
    skillText === null
      ? []
      : resolveSlashCandidates({
          input: { query: "", tail: skillText, explicitSkill: true },
          commands: [],
          catalog: skillCatalog,
        }).filter((candidate) => candidate.kind === "skill");
  const catalogUsable =
    skillCatalog.availability === "ready" ||
    skillCatalog.availability === "degraded";

  return (
    <Menu.Root modal={false}>
      <Menu.Trigger
        ref={triggerRef}
        render={
          <Button
            variant="ghost"
            size="icon"
            className="composer-attachment-add"
          />
        }
        aria-label={t("composer.add")}
        title={t("composer.add")}
        disabled={
          disabled ||
          (!attachmentsEnabled && skillText === null && !onOpenConnectors)
        }
      >
        <Icon name="plus" />
      </Menu.Trigger>
      <Menu.Portal>
        <Menu.Positioner side="top" align="start">
          <Menu.Popup aria-label={t("composer.add")}>
            {attachmentsEnabled && (
              <Menu.Item onClick={onChooseAttachments}>
                <Icon name="paperclip" />
                {t("attachment.add")}
              </Menu.Item>
            )}
            {onReferenceFiles && (
              <Menu.Item onClick={onReferenceFiles}>
                <Icon name="history" />
                {t("composer.reference_files")}
              </Menu.Item>
            )}
            <Menu.Item disabled={!onChooseGoal} onClick={onChooseGoal}>
              <Icon name="goal" />
              {t("goal.label")}
            </Menu.Item>
            <Menu.SubmenuRoot
              onOpenChange={(open) => {
                if (open) onRefreshSkills();
              }}
            >
              <Menu.SubmenuTrigger
                openOnHover={false}
                disabled={skillText === null}
                title={
                  skillText === null
                    ? t("composer.add_skill_selected")
                    : undefined
                }
              >
                <Icon name="skills" />
                <span className="flex-1">{t("composer.add_skill")}</span>
                <Icon name="chevron-right" />
              </Menu.SubmenuTrigger>
              <Menu.Portal>
                <Menu.Positioner side="right" align="start">
                  <Menu.Popup
                    aria-label={t("composer.add_skill")}
                    className="composer-skill-menu"
                  >
                    {skills.length > 0 ? (
                      skills.map((skill) => (
                        <Menu.Item
                          key={skill.key}
                          className="composer-skill-menu-option"
                          onClick={() => onChooseSkill(skill)}
                        >
                          <SkillOptionContent
                            displayName={skill.displayName}
                            invocationName={skill.invocationName}
                            description={skill.description}
                          />
                        </Menu.Item>
                      ))
                    ) : (
                      <Menu.Item disabled>
                        {t(
                          catalogUsable
                            ? "slash.no_skills"
                            : skillCatalog.availability === "loading"
                              ? "slash.skills_loading"
                              : "slash.skills_unavailable",
                        )}
                      </Menu.Item>
                    )}
                  </Menu.Popup>
                </Menu.Positioner>
              </Menu.Portal>
            </Menu.SubmenuRoot>
            {onOpenConnectors && (
              <Menu.Item onClick={onOpenConnectors}>
                <Icon name="mcp" />
                {t("composer.add_connector")}
              </Menu.Item>
            )}
          </Menu.Popup>
        </Menu.Positioner>
      </Menu.Portal>
    </Menu.Root>
  );
}
