import type { CSSProperties, KeyboardEvent } from "react";

export type MediaSize = { width: number; height: number };
const stripLimit = 4;

export function stripLayout(sizes: MediaSize[]): CSSProperties {
  // At a common height h the first four previews occupy h * sum(width/height).
  // Let CSS solve for h so resizing the conversation never needs a DOM measure.
  const first = sizes.slice(0, stripLimit);
  return {
    "--strip-ratios": first.reduce(
      (sum, size) => sum + size.width / size.height,
      0,
    ),
    "--strip-spaces": first.length - 1,
  } as CSSProperties;
}

// Only move the preview row. Scrolling an ancestor would move the conversation.
export function revealMedia(row: HTMLElement, preview: HTMLElement) {
  const bounds = row.getBoundingClientRect();
  const rect = preview.getBoundingClientRect();
  if (rect.left < bounds.left) row.scrollLeft += rect.left - bounds.left;
  else if (rect.right > bounds.right)
    row.scrollLeft += rect.right - bounds.right;
}

export function navigateMedia(event: KeyboardEvent<HTMLDivElement>) {
  if (!["ArrowLeft", "ArrowRight", "Home", "End"].includes(event.key)) return;
  const row = event.currentTarget;
  const buttons = Array.from(
    row.querySelectorAll<HTMLButtonElement>(
      "button.reply-image-open, button.reply-video-open:enabled",
    ),
  );
  const current = buttons.indexOf(event.target as HTMLButtonElement);
  if (current < 0) return;
  event.preventDefault();
  event.stopPropagation();
  const next =
    event.key === "Home"
      ? 0
      : event.key === "End"
        ? buttons.length - 1
        : current + (event.key === "ArrowRight" ? 1 : -1);
  const button = buttons[next];
  if (!button) return;
  revealMedia(row, button);
  button.focus({ preventScroll: true });
}
