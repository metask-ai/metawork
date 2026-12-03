import { useI18n } from "../../i18n/context.ts";

export type PluginNavigationState = {
  active: "skills" | "mcp";
  onChange: (tab: "skills" | "mcp") => void;
};

export function PluginNavigation({ active, onChange }: PluginNavigationState) {
  const { t } = useI18n();
  return (
    <nav className="plugin-navigation" aria-label={t("plugins.sections")}>
      {(
        [
          ["skills", "skills.title"],
          ["mcp", "mcp.title"],
        ] as const
      ).map(([tab, label]) => (
        <button
          key={tab}
          type="button"
          className="focus-ring"
          aria-current={active === tab ? "page" : undefined}
          onClick={() => onChange(tab)}
        >
          {t(label)}
        </button>
      ))}
    </nav>
  );
}
