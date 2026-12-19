import {
  useEffect,
  useRef,
  useState,
  type ReactNode,
  type RefObject,
} from "react";
import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n } from "../../i18n/context.ts";
import type { SettingsFocusTarget } from "../../stores/navigation.ts";

export type SettingsSection =
  | "general"
  | "account"
  | "models"
  | "instructions"
  | "memory"
  | "archived"
  | "about";

/**
 * The Settings page of the app layer (plan D8): its layout, its navigation,
 * and where each section goes. The sections are their features': the page
 * holds no rule or state of theirs, only which section shows and the focus
 * and scroll that follow it.
 */
export function SettingsPage({
  focusTarget,
  initialSection = "general",
  onSectionChange,
  onBack,
  general,
  account,
  models,
  instructions,
  memory,
  archived,
  about,
}: {
  focusTarget: SettingsFocusTarget;
  initialSection?: SettingsSection;
  /** The section shown, as it changes: what the person sees of the page. */
  onSectionChange?: (section: SettingsSection) => void;
  onBack: () => void;
  /** What the General section shows under its heading. */
  general: ReactNode;
  /** What the Account section shows under its heading. */
  account: ReactNode;
  /** What the Models section shows under its heading. */
  models: ReactNode;
  /**
   * The Instructions section, when there is one. It shows its own heading,
   * with the ref the page focuses when the section opens.
   */
  instructions?: (
    headingRef: RefObject<HTMLHeadingElement | null>,
  ) => ReactNode;
  /**
   * The Memory section, when there is one. Like Instructions, it shows its
   * own heading, with the ref the page focuses when the section opens.
   */
  memory?: (headingRef: RefObject<HTMLHeadingElement | null>) => ReactNode;
  /** The archived tasks section, which shows and focuses its own heading. */
  archived?: ReactNode;
  /** What the About section shows under its heading. */
  about: ReactNode;
}) {
  const { t } = useI18n();
  const aboutTitle = t("settings.about_product", { product: t("app.name") });
  const [activeSection, setActiveSection] =
    useState<SettingsSection>(initialSection);
  const content = useRef<HTMLDivElement>(null);
  const title = useRef<HTMLHeadingElement>(null);
  const generalHeading = useRef<HTMLHeadingElement>(null);
  const accountHeading = useRef<HTMLHeadingElement>(null);
  const modelsHeading = useRef<HTMLHeadingElement>(null);
  const instructionsHeading = useRef<HTMLHeadingElement>(null);
  const memoryHeading = useRef<HTMLHeadingElement>(null);
  const hasMemory = memory !== undefined;
  const aboutHeading = useRef<HTMLHeadingElement>(null);
  useEffect(() => {
    if (focusTarget === "archived") {
      setActiveSection("archived");
    } else if (focusTarget === "models") {
      setActiveSection("models");
    } else if (focusTarget === "account") {
      setActiveSection("account");
    } else if (focusTarget === "memory" && hasMemory) {
      setActiveSection("memory");
    }
  }, [focusTarget, hasMemory]);
  useEffect(() => {
    const frame = window.requestAnimationFrame(() => {
      if (activeSection === "general" && focusTarget === "title") {
        generalHeading.current?.focus();
      } else if (activeSection === "account") {
        accountHeading.current?.focus();
      } else if (activeSection === "models") {
        modelsHeading.current?.focus();
      } else if (activeSection === "instructions") {
        instructionsHeading.current?.focus();
      } else if (activeSection === "memory") {
        memoryHeading.current?.focus();
      } else if (activeSection === "about") {
        aboutHeading.current?.focus();
      }
    });
    return () => window.cancelAnimationFrame(frame);
  }, [activeSection, focusTarget]);
  useEffect(() => {
    content.current?.scrollTo?.({ top: 0, behavior: "auto" });
  }, [activeSection]);
  useEffect(() => {
    onSectionChange?.(activeSection);
  }, [activeSection, onSectionChange]);
  return (
    <div
      className="settings-page"
      role="dialog"
      aria-modal="true"
      aria-labelledby="settings-page-title"
      tabIndex={-1}
      onKeyDown={(event) => {
        if (event.key !== "Escape" || event.defaultPrevented) return;
        const nestedOverlay = (event.target as HTMLElement).closest(
          '[role="menu"], [role="listbox"], [role="dialog"], [role="alertdialog"]',
        );
        if (nestedOverlay && nestedOverlay !== event.currentTarget) return;
        event.preventDefault();
        onBack();
      }}
    >
      <header className="settings-header">
        <div className="settings-back-slot">
          <button className="settings-back focus-ring" onClick={onBack}>
            <Icon name="arrow-left" />
            {t("settings.back")}
          </button>
        </div>
      </header>

      <div className="settings-layout">
        <nav className="settings-nav" aria-label={t("settings.sections")}>
          <a
            className="focus-ring"
            href="#settings-general"
            aria-current={activeSection === "general" ? "location" : undefined}
            onClick={(event) => {
              event.preventDefault();
              setActiveSection("general");
            }}
          >
            <span className="settings-nav-icon" aria-hidden="true">
              <Icon name="settings" />
            </span>
            <span>{t("settings.general")}</span>
          </a>
          <a
            className="focus-ring"
            href="#settings-account"
            aria-current={activeSection === "account" ? "location" : undefined}
            onClick={(event) => {
              event.preventDefault();
              setActiveSection("account");
            }}
          >
            <span className="settings-nav-icon" aria-hidden="true">
              <Icon name="account" />
            </span>
            <span>{t("settings.account")}</span>
          </a>
          <a
            className="focus-ring"
            href="#settings-models"
            aria-current={activeSection === "models" ? "location" : undefined}
            onClick={(event) => {
              event.preventDefault();
              setActiveSection("models");
            }}
          >
            <span className="settings-nav-icon" aria-hidden="true">
              <Icon name="model" />
            </span>
            <span>{t("settings.models")}</span>
          </a>
          {instructions && (
            <a
              className="focus-ring"
              href="#settings-instructions"
              aria-current={
                activeSection === "instructions" ? "location" : undefined
              }
              onClick={(event) => {
                event.preventDefault();
                setActiveSection("instructions");
              }}
            >
              <span className="settings-nav-icon" aria-hidden="true">
                <Icon name="instructions" />
              </span>
              <span>{t("settings.instructions")}</span>
            </a>
          )}
          {memory && (
            <a
              className="focus-ring"
              href="#settings-memory"
              aria-current={activeSection === "memory" ? "location" : undefined}
              onClick={(event) => {
                event.preventDefault();
                setActiveSection("memory");
              }}
            >
              <span className="settings-nav-icon" aria-hidden="true">
                <Icon name="history" />
              </span>
              <span>{t("settings.memory")}</span>
            </a>
          )}
          <a
            className="focus-ring"
            href="#settings-archived"
            aria-current={activeSection === "archived" ? "location" : undefined}
            onClick={(event) => {
              event.preventDefault();
              setActiveSection("archived");
            }}
          >
            <span className="settings-nav-icon" aria-hidden="true">
              <Icon name="archive" />
            </span>
            <span>{t("settings.archived_tasks")}</span>
          </a>
          <a
            className="focus-ring"
            href="#settings-about"
            aria-current={activeSection === "about" ? "location" : undefined}
            onClick={(event) => {
              event.preventDefault();
              setActiveSection("about");
            }}
          >
            <span className="settings-nav-icon" aria-hidden="true">
              <Icon name="info" />
            </span>
            <span>{t("settings.about")}</span>
          </a>
        </nav>

        <div ref={content} className="settings-content">
          <h1
            id="settings-page-title"
            ref={title}
            className="sr-only"
            tabIndex={-1}
          >
            {t("settings.title")}
          </h1>
          {activeSection === "instructions" &&
            instructions?.(instructionsHeading)}
          {activeSection === "memory" && memory?.(memoryHeading)}
          {activeSection === "archived" && archived}
          {activeSection === "about" && (
            <section
              id="settings-about"
              className="settings-section"
              aria-labelledby="settings-about-title"
            >
              <div className="settings-section-heading">
                <h2 id="settings-about-title" ref={aboutHeading} tabIndex={-1}>
                  {aboutTitle}
                </h2>
              </div>
              {about}
            </section>
          )}
          {activeSection === "general" && (
            <section id="settings-general" className="settings-section">
              <div className="settings-section-heading">
                <h2 ref={generalHeading} tabIndex={-1}>
                  {t("settings.general")}
                </h2>
              </div>
              {general}
            </section>
          )}

          {activeSection === "account" && (
            <section id="settings-account" className="settings-section">
              <div className="settings-section-heading">
                <h2 ref={accountHeading} tabIndex={-1}>
                  {t("settings.account")}
                </h2>
              </div>
              {account}
            </section>
          )}

          {activeSection === "models" && (
            <section id="settings-models" className="settings-section">
              <div className="settings-section-heading">
                <h2 ref={modelsHeading} tabIndex={-1}>
                  {t("settings.models")}
                </h2>
              </div>
              {models}
            </section>
          )}
        </div>
      </div>
    </div>
  );
}
