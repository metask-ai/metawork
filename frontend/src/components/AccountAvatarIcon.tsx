import { createContext, useContext } from "react";

export const AccountAvatarSource = createContext<string | null>(null);

export function AccountAvatarIcon() {
  const image = useContext(AccountAvatarSource);
  if (image)
    return (
      <img
        className="session-avatar-image"
        src={image}
        alt=""
        draggable={false}
      />
    );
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
}
