import type { KeyboardEvent } from "react";
import type { MediaStatus } from "./media-calls.ts";

/**
 * One tile of a reply's media grid, in reading order: one of the group's
 * files, or a generation that has none to show (yet).
 */
export type MediaSlot =
  { key: string; item: number } | { key: string; call: MediaStatus };

/** A group with no generations of its own shows its files in their order. */
export function itemSlots(ids: readonly string[]): MediaSlot[] {
  return ids.map((key, item) => ({ key, item }));
}

/** Arrow keys, Home and End move between the grid's openable tiles. */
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
  buttons[next]?.focus();
}
