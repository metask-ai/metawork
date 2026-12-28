import {
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type ReactNode,
} from "react";
import {
  useFileMenuHandler,
  type MenuFile,
} from "../../components/FileMenu.tsx";
import { Button } from "../../components/ui/button.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { Input } from "../../components/ui/input.tsx";
import { closeOpenMenus } from "../../components/ui/open-menus.ts";
import { Tooltip } from "../../components/ui/tooltip.tsx";
import type { MessageId } from "../../i18n/context.ts";
import { useI18n } from "../../i18n/context.ts";
import { desktopPlatform } from "../../platform/keyboard.ts";
import { useStore } from "../../stores/react/use-store.ts";
import { typedWebAddress } from "./web-page-address.ts";
import { watchWebPageArea } from "./web-page-area.ts";
import { isPdfFile, type WebPage, type WebPages } from "./web-pages.ts";

type ProblemMessages = Record<NonNullable<WebPage["problem"]>, MessageId>;
const problemMessages = {
  network: "web_page.problem.network",
  host_not_found: "web_page.problem.host_not_found",
  timeout: "web_page.problem.timeout",
  certificate: "web_page.problem.certificate",
  other: "web_page.problem.other",
  ended: "web_page.problem.ended",
  unavailable: "web_page.problem.other",
  missing: "outputs.state.missing",
  restricted: "outputs.state.restricted",
  busy: "outputs.state.busy",
  changed: "outputs.state.file_changed",
} as const satisfies ProblemMessages;

/** A PDF is a file of the Workspace, so no web site is to blame. */
const pdfProblemMessages: ProblemMessages = {
  ...problemMessages,
  network: "web_page.pdf.failed",
  host_not_found: "web_page.pdf.failed",
  timeout: "web_page.pdf.failed",
  certificate: "web_page.pdf.failed",
  other: "web_page.pdf.failed",
  ended: "web_page.pdf.ended",
  unavailable: "web_page.pdf.failed",
};

/** Where else what the page shows opens. */
const elsewhere = {
  browser: {
    action: "open",
    icon: "external-link",
    label: "web_page.open_in_browser",
  },
  default_app: { action: "open", icon: "external-link", label: "outputs.open" },
  folder: { action: "reveal", icon: "folder-open", label: "outputs.reveal" },
} as const;

function ToolbarButton({
  label,
  disabled,
  onClick,
  children,
}: {
  label: string;
  disabled?: boolean;
  onClick: () => void;
  children: ReactNode;
}) {
  return (
    <Tooltip.Root>
      <Tooltip.Trigger
        render={
          <button
            type="button"
            className="task-panel-header-action focus-ring"
            aria-label={label}
            disabled={disabled}
            onClick={onClick}
          />
        }
      >
        {children}
      </Tooltip.Trigger>
      <Tooltip.Portal>
        {/* Below the toolbar the page would lie over it. */}
        <Tooltip.Positioner side="top">
          <Tooltip.Popup>{label}</Tooltip.Popup>
        </Tooltip.Positioner>
      </Tooltip.Portal>
    </Tooltip.Root>
  );
}

/**
 * A web page: its controls, and the room the Host shows the page in. The
 * page is native and stands above the interface, so what this says about it
 * stays outside that room or takes the page's place.
 *
 * While the page shows a file the toolbar displays its name. Web and empty
 * tabs use an address field in the same spot. An HTML file goes to the
 * browser and a PDF to its default application, or on macOS, where the Host
 * hands no file to one, to its folder.
 */
export function WebPageView({
  pages,
  pageId,
  onOpenInBrowser,
  fileAt,
}: {
  pages: WebPages;
  pageId: string;
  /** Opens the address in the system browser; false when it could not. */
  onOpenInBrowser: (address: string) => Promise<boolean>;
  /** The Workspace file at a path the page shows; null out of reach. */
  fileAt?: (path: string) => MenuFile | null;
}) {
  const { t } = useI18n();
  const page = useStore(pages, (all) => all[pageId]);
  const area = useRef<HTMLDivElement>(null);
  const field = useRef<HTMLInputElement>(null);
  /** What the user is typing; the page's own address when null. */
  const [typed, setTyped] = useState<string | null>(null);
  const [notAddress, setNotAddress] = useState(false);
  /** Why what was to open it elsewhere did not. */
  const [browserFailure, setBrowserFailure] = useState<MessageId | null>(null);
  const fileActions = useFileMenuHandler();

  useLayoutEffect(() => {
    const element = area.current;
    if (!element) return;
    const stop = watchWebPageArea(element, (stage) =>
      pages.show(pageId, stage),
    );
    return () => {
      stop();
      pages.hide(pageId);
    };
  }, [pages, pageId]);

  // A press on the page never reaches the interface: all it notices is that
  // the keyboard has left. A menu beside the page closes then, as on any
  // other press outside it.
  useEffect(() => {
    window.addEventListener("blur", closeOpenMenus);
    return () => window.removeEventListener("blur", closeOpenMenus);
  }, []);

  // A new tab starts in its address field.
  const startsEmpty = useRef(
    page?.address === null && page.file === null && !page.loading,
  );
  useEffect(() => {
    if (!startsEmpty.current) return;
    const focus = window.requestAnimationFrame(() =>
      field.current?.focus({ preventScroll: true }),
    );
    return () => window.cancelAnimationFrame(focus);
  }, []);

  const file = page?.file ?? null;
  useEffect(() => {
    if (file === null) return;
    setTyped(null);
    setNotAddress(false);
  }, [file]);

  if (!page) return null;
  const { address } = page;
  const shown = address !== null || file !== null;
  const pdf = file !== null && isPdfFile(file);
  const other =
    elsewhere[
      !pdf
        ? "browser"
        : desktopPlatform() === "macos"
          ? "folder"
          : "default_app"
    ];
  const openElsewhere = () => {
    setBrowserFailure(null);
    if (file !== null) {
      const target = fileAt?.(file);
      if (!target || !fileActions?.connected) {
        setBrowserFailure("outputs.state.unavailable");
        return;
      }
      void fileActions
        .perform(target, other.action, new AbortController().signal)
        .then(
          (outcome) => setBrowserFailure(outcome?.message ?? null),
          () => setBrowserFailure("outputs.state.failed"),
        );
    } else if (address)
      void onOpenInBrowser(address).then(
        (opened) => setBrowserFailure(opened ? null : "link.open_failed"),
        () => setBrowserFailure("link.open_failed"),
      );
  };
  const notice: MessageId | null = notAddress
    ? "web_page.not_address"
    : (browserFailure ??
      (page.downloadRefused
        ? pdf
          ? "web_page.pdf.not_saved"
          : "web_page.download_refused"
        : file !== null && !pdf && page.incomplete
          ? "web_page.incomplete"
          : null));

  return (
    <div className="web-page">
      <div className="web-page-toolbar">
        <ToolbarButton
          label={t("web_page.back")}
          disabled={!page.canGoBack}
          onClick={() => pages.act(pageId, "back")}
        >
          <Icon name="arrow-left" />
        </ToolbarButton>
        <ToolbarButton
          label={t("web_page.forward")}
          disabled={!page.canGoForward}
          onClick={() => pages.act(pageId, "forward")}
        >
          <Icon name="arrow-right" />
        </ToolbarButton>
        {page.loading ? (
          <ToolbarButton
            label={t("web_page.stop")}
            onClick={() => pages.act(pageId, "stop")}
          >
            <Icon name="close" />
          </ToolbarButton>
        ) : (
          <ToolbarButton
            label={t("web_page.reload")}
            disabled={!shown}
            onClick={() => pages.act(pageId, "reload")}
          >
            <Icon name="refresh" />
          </ToolbarButton>
        )}
        {file !== null ? (
          <span className="web-page-file" title={file}>
            {file.split("/").at(-1) ?? file}
          </span>
        ) : (
          <form
            className="web-page-address"
            onSubmit={(event) => {
              event.preventDefault();
              const next = typedWebAddress(typed ?? address ?? "");
              setNotAddress(next === null);
              if (next === null) return;
              setTyped(null);
              setBrowserFailure(null);
              pages.navigate(pageId, next);
            }}
          >
            <Input
              ref={field}
              type="text"
              inputMode="url"
              autoComplete="off"
              autoCapitalize="off"
              spellCheck={false}
              className="h-8 text-xs"
              aria-label={t("web_page.address")}
              aria-invalid={notAddress || undefined}
              placeholder={t("web_page.address_placeholder")}
              value={typed ?? address ?? ""}
              onFocus={(event) => event.currentTarget.select()}
              onChange={(event) => {
                setTyped(event.target.value);
                setNotAddress(false);
              }}
              onBlur={() => {
                if (address === null) return;
                setTyped(null);
                setNotAddress(false);
              }}
              onKeyDown={(event) => {
                // Escape first gives up what was typed, then closes the panel.
                if (event.key !== "Escape" || typed === null) return;
                event.preventDefault();
                setTyped(null);
                setNotAddress(false);
              }}
            />
          </form>
        )}
        <ToolbarButton
          label={t(other.label)}
          disabled={!shown}
          onClick={openElsewhere}
        >
          <Icon name={other.icon} />
        </ToolbarButton>
      </div>
      {notice && (
        <p className="web-page-notice" role="alert">
          {t(notice)}
        </p>
      )}
      <div ref={area} className="web-page-area" aria-busy={page.loading}>
        {page.problem && (
          <div className="web-page-problem" role="alert">
            <p>
              {t((pdf ? pdfProblemMessages : problemMessages)[page.problem])}
            </p>
            <div className="web-page-problem-actions">
              <Button
                variant="secondary"
                size="sm"
                onClick={() => pages.act(pageId, "reload")}
              >
                {t(
                  page.problem === "ended"
                    ? "web_page.load_again"
                    : "web_page.retry",
                )}
              </Button>
              <Button
                variant="ghost"
                size="sm"
                disabled={!shown}
                onClick={openElsewhere}
              >
                {t(other.label)}
              </Button>
            </div>
          </div>
        )}
      </div>
    </div>
  );
}
