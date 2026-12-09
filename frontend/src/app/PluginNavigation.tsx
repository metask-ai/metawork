import { Icon } from "../components/ui/Icon.tsx";
import { useI18n } from "../i18n/context.ts";

export type PluginNavigationState = {
  active: "skills" | "mcp";
  onChange: (tab: "skills" | "mcp") => void;
};

export function PluginNavigation({ active, onChange }: PluginNavigationState) {
  const { t } = useI18n();
  return (
    <aside className="plugin-sidebar">
      <p className="plugin-sidebar-title">{t("plugins.title")}</p>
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
            <Icon name={tab === "skills" ? "package" : "mcp"} />
            {t(label)}
          </button>
        ))}
      </nav>
    </aside>
  );
}

export function PluginLoadingPage(props: PluginNavigationState) {
  const { t } = useI18n();
  return (
    <section
      className="skills-page"
      data-plugins="true"
      aria-labelledby="plugins-loading-title"
    >
      <div className="skills-page-inner">
        <header className="skills-header">
          <div>
            <h1 id="plugins-loading-title">{t("plugins.title")}</h1>
            <p>{t("plugins.subtitle")}</p>
          </div>
        </header>
        <PluginNavigation {...props} />
        <p role="status" aria-busy="true">
          {t("common.loading")}
        </p>
      </div>
    </section>
  );
}
