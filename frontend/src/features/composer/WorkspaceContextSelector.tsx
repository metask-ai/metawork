import { useState } from "react";
import { Icon } from "../../components/ui/Icon.tsx";
import { Combobox } from "../../components/ui/combobox.tsx";
import { Popover } from "../../components/ui/popover.tsx";
import { useI18n } from "../../i18n/context.ts";

export const automaticWorkspaceOptionId = "automatic";
const openLocalFolder = "open-local-folder";

type WorkspaceOption = {
  id: string;
  label: string;
  triggerLabel?: string;
  path?: string;
  authorization: "available" | "removing" | "reauthorization_required";
  disabled?: boolean;
};

export function WorkspaceContextSelector({
  accessRequired,
  label,
  title,
  diagnostic,
  options,
  selectedId,
  disabled,
  onConfirmAccess,
  onSelect,
}: {
  accessRequired: boolean;
  label: string;
  title: string;
  diagnostic?: string;
  options: WorkspaceOption[];
  selectedId: string;
  disabled: boolean;
  onConfirmAccess: () => void;
  onSelect: (workspaceId: string) => void;
}) {
  const { t } = useI18n();
  const [query, setQuery] = useState("");
  const [expanded, setExpanded] = useState(false);
  const recentCount = 8;
  const directories = options.filter(
    (item) => item.id !== automaticWorkspaceOptionId,
  );
  const filter = query.trim().toLocaleLowerCase();
  const matches = filter
    ? directories.filter((item) =>
        [item.label, item.path].some((value) =>
          value?.toLocaleLowerCase().includes(filter),
        ),
      )
    : directories;
  const visible = filter || expanded ? matches : matches.slice(0, recentCount);
  const automatic = options.find(
    (item) => item.id === automaticWorkspaceOptionId,
  );
  const openFolder: WorkspaceOption = {
    id: openLocalFolder,
    label: t(accessRequired ? "workspace.confirm_access" : "workspace.add"),
    authorization: "available",
  };
  const menuOptions = [...visible, openFolder];
  if (automatic) menuOptions.push(automatic);
  const selected = options.find((item) => item.id === selectedId);

  return (
    <div
      className="composer-workspace-context"
      data-state={accessRequired ? "reauthorization-required" : "ready"}
      role="group"
      aria-label={t("workspace.label")}
    >
      <Combobox.Root
        value={selectedId}
        disabled={disabled}
        items={menuOptions.map((item) => item.id)}
        filter={null}
        inputValue={query}
        onInputValueChange={setQuery}
        onOpenChange={(open) => {
          if (!open) {
            setExpanded(false);
            setQuery("");
          }
        }}
        onValueChange={(id) => {
          if (id === openLocalFolder) onConfirmAccess();
          else if (id) onSelect(id);
        }}
      >
        <Combobox.Trigger
          aria-label={t("workspace.select")}
          title={title}
          className="selection-trigger composer-workspace-trigger w-auto"
        >
          <Icon name={accessRequired ? "warning" : "workspace"} />
          <span>{selected?.triggerLabel || selected?.label || label}</span>
          <Icon name="chevron" />
        </Combobox.Trigger>
        <Combobox.Portal>
          <Combobox.Positioner align="start">
            <Combobox.Popup
              className="selection-menu-content composer-workspace-menu"
              data-compact
            >
              <Combobox.Input
                aria-label={t("workspace.search")}
                placeholder={t("workspace.search")}
              />
              {!filter && !expanded && directories.length > recentCount && (
                <button type="button" onClick={() => setExpanded(true)}>
                  {t("workspace.show_all")}
                </button>
              )}
              {filter && !matches.length && (
                <p role="status">{t("workspace.no_matches")}</p>
              )}
              <Combobox.List>
                {menuOptions.map((item) => (
                  <Combobox.Item
                    className="selection-menu-item"
                    key={item.id}
                    value={item.id}
                    title={item.path}
                    disabled={
                      item.disabled || item.authorization !== "available"
                    }
                  >
                    <Combobox.ItemIndicator className="selection-menu-indicator">
                      <Icon name="check" />
                    </Combobox.ItemIndicator>
                    <span className="selection-menu-item-copy">
                      <span className="selection-menu-item-label">
                        <span className="selection-menu-item-leading">
                          {item.id === openLocalFolder ? (
                            <span className="composer-workspace-picker-icon">
                              <Icon name="folder-open" />
                            </span>
                          ) : (
                            <Icon
                              name={
                                item.id === automaticWorkspaceOptionId
                                  ? "folder-x"
                                  : "workspace"
                              }
                            />
                          )}
                        </span>
                        <span>{item.label}</span>
                      </span>
                    </span>
                    {item.authorization !== "available" && (
                      <span className="selection-menu-item-trailing">
                        {t(
                          item.authorization === "removing"
                            ? "workspace.removing_short"
                            : "workspace.access_required_short",
                        )}
                      </span>
                    )}
                  </Combobox.Item>
                ))}
              </Combobox.List>
            </Combobox.Popup>
          </Combobox.Positioner>
        </Combobox.Portal>
      </Combobox.Root>
      {diagnostic && (
        <Popover.Root>
          <Popover.Trigger
            className="icon-button"
            aria-label={t("workspace.diagnostics")}
            title={t("workspace.diagnostics")}
          >
            <Icon name="more" />
          </Popover.Trigger>
          <Popover.Portal>
            <Popover.Positioner>
              <Popover.Popup className="p-4 max-w-[min(32rem,calc(100vw-2rem))]">
                <Popover.Title>{t("workspace.diagnostics")}</Popover.Title>
                <pre className="feedback-notice-details">{diagnostic}</pre>
              </Popover.Popup>
            </Popover.Positioner>
          </Popover.Portal>
        </Popover.Root>
      )}
    </div>
  );
}
