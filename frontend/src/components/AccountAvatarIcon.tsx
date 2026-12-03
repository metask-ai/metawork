import { useEffect, useState } from "react";

import type { MessageId } from "../i18n/context.ts";
import {
  readLocalPreference,
  writeLocalPreference,
} from "../platform/local-preferences.ts";

export type AccountAvatarIconId =
  | "person"
  | "cube"
  | "infinity"
  | "prism"
  | "terminal"
  | "orbit"
  | "grid"
  | "spark";

export const ACCOUNT_AVATAR_PREFERENCE = "metawork.account.avatar";
export const DEFAULT_ACCOUNT_AVATAR_ICON: AccountAvatarIconId = "person";

const AVATAR_CHANGE_EVENT = "metawork:account-avatar-change";

export const ACCOUNT_AVATAR_OPTIONS: readonly {
  id: AccountAvatarIconId;
  labelId: MessageId;
}[] = [
  { id: "person", labelId: "account.avatar.person" },
  { id: "cube", labelId: "account.avatar.cube" },
  { id: "infinity", labelId: "account.avatar.infinity" },
  { id: "prism", labelId: "account.avatar.prism" },
  { id: "terminal", labelId: "account.avatar.terminal" },
  { id: "orbit", labelId: "account.avatar.orbit" },
  { id: "grid", labelId: "account.avatar.grid" },
  { id: "spark", labelId: "account.avatar.spark" },
];

function isAccountAvatarIconId(
  value: string | null,
): value is AccountAvatarIconId {
  return (
    value !== null &&
    ACCOUNT_AVATAR_OPTIONS.some((option) => option.id === value)
  );
}

export function readAccountAvatarIcon(): AccountAvatarIconId {
  const stored = readLocalPreference(ACCOUNT_AVATAR_PREFERENCE);
  return isAccountAvatarIconId(stored) ? stored : DEFAULT_ACCOUNT_AVATAR_ICON;
}

export function writeAccountAvatarIcon(id: AccountAvatarIconId) {
  writeLocalPreference(ACCOUNT_AVATAR_PREFERENCE, id);
  if (typeof window !== "undefined") {
    window.dispatchEvent(new CustomEvent(AVATAR_CHANGE_EVENT, { detail: id }));
  }
}

export function useAccountAvatarIcon(): [
  AccountAvatarIconId,
  (id: AccountAvatarIconId) => void,
] {
  const [icon, setIcon] = useState<AccountAvatarIconId>(readAccountAvatarIcon);

  useEffect(() => {
    const sync = (event: Event) => {
      const next = (event as CustomEvent<string>).detail ?? null;
      if (isAccountAvatarIconId(next)) setIcon(next);
    };
    window.addEventListener(AVATAR_CHANGE_EVENT, sync);
    return () => window.removeEventListener(AVATAR_CHANGE_EVENT, sync);
  }, []);

  const update = (next: AccountAvatarIconId) => {
    setIcon(next);
    writeAccountAvatarIcon(next);
  };

  return [icon, update];
}

export function AccountAvatarIcon({ icon }: { icon: AccountAvatarIconId }) {
  switch (icon) {
    case "person":
      return (
        <svg viewBox="0 0 32 32" fill="none" aria-hidden="true">
          <circle
            cx="16"
            cy="12.6"
            r="3.3"
            stroke="currentColor"
            strokeWidth="1.6"
          />
          <path
            d="M9.8 23.1c1.2-2.8 3.6-4.1 6.2-4.1s5 1.3 6.2 4.1"
            stroke="currentColor"
            strokeWidth="1.6"
            strokeLinecap="round"
          />
        </svg>
      );
    case "cube":
      return (
        <svg viewBox="0 0 32 32" fill="none" aria-hidden="true">
          <path
            d="M16 8.3 22.6 12v8L16 23.7 9.4 20v-8L16 8.3Z"
            stroke="currentColor"
            strokeWidth="1.55"
            strokeLinejoin="round"
          />
          <path
            d="M9.4 12 16 15.7 22.6 12M16 15.7v8"
            stroke="currentColor"
            strokeWidth="1.55"
            strokeLinecap="round"
            strokeLinejoin="round"
          />
        </svg>
      );
    case "infinity":
      return (
        <svg viewBox="0 0 32 32" fill="none" aria-hidden="true">
          <path
            d="M11.8 12.7c-1.9 0-3.3 1.4-3.3 3.3s1.4 3.3 3.3 3.3c2.3 0 4.2-3.3 4.2-3.3s1.9-3.3 4.2-3.3c1.9 0 3.3 1.4 3.3 3.3s-1.4 3.3-3.3 3.3c-2.3 0-4.2-3.3-4.2-3.3s-1.9-3.3-4.2-3.3Z"
            stroke="var(--ui-action-primary)"
            strokeWidth="1.7"
            strokeLinecap="round"
            strokeLinejoin="round"
          />
        </svg>
      );
    case "prism":
      return (
        <svg viewBox="0 0 32 32" fill="none" aria-hidden="true">
          <path
            d="M16 9.2 22.8 21.3H9.2L16 9.2Z"
            stroke="currentColor"
            strokeWidth="1.55"
            strokeLinejoin="round"
          />
          <path d="M16 9.2v12.1" stroke="currentColor" strokeWidth="1.3" />
        </svg>
      );
    case "terminal":
      return (
        <svg viewBox="0 0 32 32" fill="none" aria-hidden="true">
          <path
            d="m11.2 12.6 3.4 3.4-3.4 3.4"
            stroke="currentColor"
            strokeWidth="1.6"
            strokeLinecap="round"
            strokeLinejoin="round"
          />
          <path
            d="M16.5 19.4h4.3"
            stroke="currentColor"
            strokeWidth="1.6"
            strokeLinecap="round"
          />
        </svg>
      );
    case "orbit":
      return (
        <svg viewBox="0 0 32 32" fill="none" aria-hidden="true">
          <circle cx="16" cy="16" r="2" fill="currentColor" />
          <ellipse
            cx="16"
            cy="16"
            rx="8"
            ry="3.7"
            transform="rotate(-28 16 16)"
            stroke="currentColor"
            strokeWidth="1.45"
          />
        </svg>
      );
    case "grid":
      return (
        <svg viewBox="0 0 32 32" fill="none" aria-hidden="true">
          <rect
            x="10.4"
            y="10.4"
            width="4.4"
            height="4.4"
            rx="0.9"
            fill="currentColor"
          />
          <rect
            x="17.2"
            y="10.4"
            width="4.4"
            height="4.4"
            rx="0.9"
            stroke="currentColor"
            strokeWidth="1.4"
          />
          <rect
            x="10.4"
            y="17.2"
            width="4.4"
            height="4.4"
            rx="0.9"
            stroke="currentColor"
            strokeWidth="1.4"
          />
          <rect
            x="17.2"
            y="17.2"
            width="4.4"
            height="4.4"
            rx="0.9"
            fill="currentColor"
          />
        </svg>
      );
    case "spark":
      return (
        <svg viewBox="0 0 32 32" fill="none" aria-hidden="true">
          <path
            d="M16 9 17.6 14.4 23 16l-5.4 1.6L16 23l-1.6-5.4L9 16l5.4-1.6L16 9Z"
            stroke="currentColor"
            strokeWidth="1.5"
            strokeLinejoin="round"
          />
        </svg>
      );
  }
}
