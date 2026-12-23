import { useId, type ReactNode, type RefObject } from "react";
import {
  SaveFileButton,
  useFileMenuTrigger,
  useOpenFileMenu,
  type MenuFile,
} from "../../components/FileMenu.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n } from "../../i18n/context.ts";

function OutputName({
  name,
  detail,
  stacked,
}: {
  name: string;
  detail?: string;
  stacked: boolean;
}) {
  const dot = name.lastIndexOf(".");
  return (
    <span className="run-output-copy" data-stacked={stacked || undefined}>
      <span className="run-output-name" dir="auto">
        <span>{dot > 0 ? name.slice(0, dot) : name}</span>
        {dot > 0 && <span>{name.slice(dot)}</span>}
      </span>
      {(detail || stacked) && (
        <span className="run-output-meta" aria-hidden="true">
          {/* Its line is there before what it says. */}
          {detail || "\u00a0"}
        </span>
      )}
    </span>
  );
}

/** One file, or one version of it, in the outputs list. */
export function OutputFileRow({
  opener,
  name,
  icon,
  path,
  detail,
  shortDetail,
  stacked = false,
  file,
  copyLabel,
  onPreview,
  unavailable,
  children,
}: {
  opener?: RefObject<HTMLButtonElement | null>;
  name: string;
  icon?: ReactNode;
  /** Empty when the path is hidden. */
  path: string;
  detail?: string;
  shortDetail?: string;
  /** What it says goes below the name, not beside it. */
  stacked?: boolean;
  file: MenuFile | null;
  /** Which one a kept copy is, among others of the same name. */
  copyLabel?: string;
  onPreview?: (opener: HTMLButtonElement) => void;
  unavailable: boolean;
  /** What else the row offers, before the file's menu. */
  children?: ReactNode;
}) {
  const { t } = useI18n();
  const descriptionId = useId();
  const description = [path, detail].filter(Boolean).join(" · ");
  const openMenu = useOpenFileMenu();
  const trigger = useFileMenuTrigger(file);
  const contents: ReactNode = (
    <>
      {icon}
      <OutputName name={name} detail={shortDetail} stacked={stacked} />
    </>
  );
  return (
    <div className="run-output-row">
      {onPreview ? (
        <button
          ref={opener}
          type="button"
          className="run-output-file focus-ring"
          aria-label={name}
          aria-describedby={descriptionId}
          title={description}
          onClick={(event) => onPreview(event.currentTarget)}
          {...trigger}
        >
          {contents}
        </button>
      ) : (
        <span
          role="group"
          tabIndex={unavailable ? undefined : 0}
          className="run-output-file focus-ring"
          aria-label={name}
          aria-describedby={descriptionId}
          title={description}
          {...trigger}
        >
          {contents}
        </span>
      )}
      <span className="sr-only" id={descriptionId}>
        {description}
      </span>
      {children}
      {openMenu &&
        file &&
        (file.keptCopy === undefined ? (
          <button
            type="button"
            className="run-output-more focus-ring"
            aria-label={t("outputs.more")}
            title={t("outputs.more")}
            aria-haspopup="menu"
            onClick={(event) => openMenu(file, event, true)}
            {...trigger}
          >
            <Icon name="more" />
          </button>
        ) : (
          <SaveFileButton
            file={file}
            className="run-output-more focus-ring"
            label={copyLabel}
            icon
          />
        ))}
    </div>
  );
}
