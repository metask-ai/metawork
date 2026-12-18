import {
  createContext,
  useContext,
  useState,
  useSyncExternalStore,
} from "react";
import type { PreviewImageResource } from "./PreviewImageView.tsx";

/**
 * The signed-in account's picture, as the Host delivered it, or null for the
 * neutral one. Every account entry reads the same value.
 */
export const AccountAvatarImage = createContext<PreviewImageResource | null>(
  null,
);

export function AccountAvatarIcon() {
  const image = useContext(AccountAvatarImage);
  return image ? <AvatarImage key={image.id} image={image} /> : <PersonIcon />;
}

/// A picture that is revoked or does not decode shows the neutral one.
function AvatarImage({ image }: { image: PreviewImageResource }) {
  const valid = useSyncExternalStore(image.subscribe, image.valid, image.valid);
  const [failed, setFailed] = useState(false);
  if (!valid || failed) return <PersonIcon />;
  return (
    <img
      className="account-avatar-image"
      src={image.src}
      alt=""
      draggable={false}
      onError={() => setFailed(true)}
    />
  );
}

function PersonIcon() {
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
