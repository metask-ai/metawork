import { useEffect, useRef, useState, type RefObject } from "react";

import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n, type MessageId } from "../../i18n/context.ts";

type CapabilityStarterItem = {
  id: "automation" | "plugins" | "workspace";
  icon: "clock" | "skills" | "workspace";
  labelId: MessageId;
  summaryId: MessageId;
  promptId: MessageId;
};

const CAPABILITY_STARTERS: readonly CapabilityStarterItem[] = [
  {
    id: "automation",
    icon: "clock",
    labelId: "task.starter.automation.label",
    summaryId: "task.starter.automation.summary",
    promptId: "task.starter.automation.prompt",
  },
  {
    id: "plugins",
    icon: "skills",
    labelId: "task.starter.plugins.label",
    summaryId: "task.starter.plugins.summary",
    promptId: "task.starter.plugins.prompt",
  },
  {
    id: "workspace",
    icon: "workspace",
    labelId: "task.starter.workspace.label",
    summaryId: "task.starter.workspace.summary",
    promptId: "task.starter.workspace.prompt",
  },
];

function clamp01(value: number) {
  return value < 0 ? 0 : value > 1 ? 1 : value;
}

function smoothstep(edge0: number, edge1: number, x: number) {
  const t = clamp01((x - edge0) / (edge1 - edge0));
  return t * t * (3 - 2 * t);
}

function easeInOutCubic(t: number) {
  return t < 0.5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2;
}

function easeOutQuart(t: number) {
  return 1 - Math.pow(1 - t, 4);
}

export type CapabilityStarterProps = {
  disabled: boolean;
  hasDraft: boolean;
  scheduledTasksAvailable: boolean;
  targetTextareaRef: RefObject<HTMLTextAreaElement | null>;
  onApplyPrompt: (prompt: string) => void;
};

export function CapabilityStarterCards({
  disabled,
  hasDraft,
  scheduledTasksAvailable,
  targetTextareaRef,
  onApplyPrompt,
}: CapabilityStarterProps) {
  const { t } = useI18n();
  const [pickedId, setPickedId] = useState<CapabilityStarterItem["id"] | null>(
    null,
  );
  const activeRunRef = useRef<{
    cleanup: () => void;
  } | null>(null);

  useEffect(() => {
    return () => {
      activeRunRef.current?.cleanup();
      activeRunRef.current = null;
    };
  }, []);

  useEffect(() => {
    if (!hasDraft && !activeRunRef.current) {
      setPickedId(null);
    }
  }, [hasDraft]);

  const items = scheduledTasksAvailable
    ? CAPABILITY_STARTERS
    : CAPABILITY_STARTERS.filter((item) => item.id !== "automation");

  const hidden = hasDraft || pickedId !== null;

  function handleSelect(
    item: CapabilityStarterItem,
    cardElement: HTMLButtonElement,
  ) {
    if (disabled || activeRunRef.current) return;
    const prompt = t(item.promptId);
    const label = t(item.labelId);
    const textarea = targetTextareaRef.current;
    const reducedMotion =
      typeof window.matchMedia === "function" &&
      window.matchMedia("(prefers-reduced-motion: reduce)").matches;
    const src = cardElement.getBoundingClientRect();
    const dst = textarea?.getBoundingClientRect();

    if (
      reducedMotion ||
      !textarea ||
      !dst ||
      src.width <= 0 ||
      src.height <= 0 ||
      dst.width <= 0
    ) {
      onApplyPrompt(prompt);
      textarea?.focus();
      return;
    }

    setPickedId(item.id);
    const composerRoot = textarea.closest(".ai-composer");
    const textareaStyle = getComputedStyle(textarea);
    const padLeft = parseFloat(textareaStyle.paddingLeft) || 0;
    const padTop = parseFloat(textareaStyle.paddingTop) || 0;

    const ghost = document.createElement("div");
    ghost.className = "capability-morph-ghost";
    const ghostContent = document.createElement("div");
    ghostContent.className = "capability-morph-content";
    ghostContent.innerHTML = cardElement.innerHTML;
    const ghostBadge = document.createElement("div");
    ghostBadge.className = "capability-morph-badge";
    const badgeDot = document.createElement("span");
    badgeDot.className = "capability-morph-dot";
    const badgeText = document.createElement("span");
    badgeText.textContent = label;
    ghostBadge.append(badgeDot, badgeText);
    ghost.append(ghostContent, ghostBadge);
    document.body.appendChild(ghost);

    const reveal = document.createElement("div");
    reveal.className = "capability-morph-reveal";
    reveal.style.left = `${dst.left + padLeft}px`;
    reveal.style.top = `${dst.top + padTop}px`;
    reveal.style.width = `${Math.max(0, dst.width - padLeft * 2)}px`;
    reveal.style.fontFamily = textareaStyle.fontFamily;
    reveal.style.fontSize = textareaStyle.fontSize;
    reveal.style.lineHeight = textareaStyle.lineHeight;
    document.body.appendChild(reveal);

    const revealText = document.createElement("span");
    const revealCaret = document.createElement("span");
    revealCaret.className = "capability-morph-caret";
    reveal.append(revealText, revealCaret);

    const pillW = 104;
    const pillH = 28;
    const p0x = src.left + src.width * 0.5;
    const p0y = src.top + src.height * 0.5;
    const p2x = dst.left + padLeft + pillW * 0.42;
    const p2y = dst.top + padTop + 11;
    const p1x = p0x + (p2x - p0x) * 0.35;
    const p1y = p0y + (p2y - p0y) * 0.18;

    const flightMs = 315;
    const textStartMs = 285;
    const textEndMs = 510;
    const startTime = performance.now();
    let rafId = 0;
    let pulseTimer = 0;
    let cleaned = false;

    const cleanup = () => {
      if (cleaned) return;
      cleaned = true;
      window.cancelAnimationFrame(rafId);
      window.clearTimeout(pulseTimer);
      ghost.remove();
      reveal.remove();
      textarea.style.opacity = "";
      textarea.removeAttribute("data-starter-hiding");
      composerRoot?.removeAttribute("data-starter-pulse");
      activeRunRef.current = null;
    };

    activeRunRef.current = { cleanup };

    const frame = (now: number) => {
      if (cleaned) return;
      const ms = now - startTime;
      const uRaw = clamp01(ms / flightMs);
      const uArc = easeInOutCubic(uRaw);
      const inv = 1 - uArc;
      const cx = inv * inv * p0x + 2 * inv * uArc * p1x + uArc * uArc * p2x;
      const cy = inv * inv * p0y + 2 * inv * uArc * p1y + uArc * uArc * p2y;

      const morph = easeOutQuart(clamp01(uRaw / 0.58));
      const curW = src.width + (pillW - src.width) * morph;
      const curH = src.height + (pillH - src.height) * morph;
      const curR = 12 + (14 - 12) * morph;

      const vanish = smoothstep(0.72, 0.96, uRaw);
      const ghostScale = 1 - 0.18 * vanish;
      const ghostOpacity = 1 - vanish;

      if (uRaw < 0.98) {
        ghost.style.width = `${curW.toFixed(2)}px`;
        ghost.style.height = `${curH.toFixed(2)}px`;
        ghost.style.borderRadius = `${curR.toFixed(2)}px`;
        ghost.style.opacity = ghostOpacity.toFixed(3);
        ghost.style.transform = `translate3d(${(cx - curW * 0.5).toFixed(2)}px, ${(cy - curH * 0.5).toFixed(2)}px, 0) scale(${ghostScale.toFixed(3)})`;
        ghostContent.style.opacity = (1 - smoothstep(0, 0.22, uRaw)).toFixed(3);
        const badgeOpacity =
          smoothstep(0.24, 0.42, uRaw) * (1 - smoothstep(0.64, 0.84, uRaw));
        ghostBadge.style.opacity = badgeOpacity.toFixed(3);
      } else {
        ghost.style.opacity = "0";
      }

      if (ms >= 200) {
        textarea.setAttribute("data-starter-hiding", "true");
      }

      if (ms >= textStartMs) {
        composerRoot?.setAttribute("data-starter-pulse", "true");
        const tp = clamp01((ms - textStartMs) / (textEndMs - textStartMs));
        const te = 1 - Math.pow(1 - tp, 2.1);
        const count = Math.max(1, Math.round(prompt.length * te));
        textarea.style.opacity = "0";
        reveal.style.opacity = "1";
        revealText.textContent = prompt.slice(0, count);
        revealCaret.style.opacity = tp < 1 ? "1" : "0";
      }

      if (ms >= textEndMs) {
        ghost.remove();
        reveal.remove();
        textarea.style.opacity = "";
        textarea.removeAttribute("data-starter-hiding");
        activeRunRef.current = null;
        cleaned = true;
        onApplyPrompt(prompt);
        window.requestAnimationFrame(() => {
          textarea.focus();
          textarea.setSelectionRange(prompt.length, prompt.length);
        });
        pulseTimer = window.setTimeout(() => {
          composerRoot?.removeAttribute("data-starter-pulse");
        }, 180);
        return;
      }

      rafId = window.requestAnimationFrame(frame);
    };

    rafId = window.requestAnimationFrame(frame);
  }

  return (
    <div
      className="capability-starters-slot"
      data-hidden={hidden}
      aria-hidden={hidden || undefined}
    >
      <div className="capability-starters-grid">
        {items.map((item) => (
          <button
            key={item.id}
            type="button"
            className="capability-card focus-ring"
            data-picked={pickedId === item.id}
            data-receding={pickedId !== null && pickedId !== item.id}
            disabled={disabled || hidden}
            tabIndex={hidden ? -1 : undefined}
            onClick={(event) => handleSelect(item, event.currentTarget)}
          >
            <span className="capability-card-top">
              <span className="capability-card-heading">
                <span className="capability-card-icon">
                  <Icon name={item.icon} />
                </span>
                <span className="capability-card-label">{t(item.labelId)}</span>
              </span>
              <span className="capability-card-arrow">
                <Icon name="arrow-right" />
              </span>
            </span>
            <span className="capability-card-summary">{t(item.summaryId)}</span>
          </button>
        ))}
      </div>
    </div>
  );
}
