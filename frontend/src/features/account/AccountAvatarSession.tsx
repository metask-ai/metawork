import {
  createContext,
  useContext,
  useLayoutEffect,
  useRef,
  useState,
  type ReactNode,
} from "react";
import {
  AccountAvatarIcon,
  AccountAvatarSource,
} from "../../components/AccountAvatarIcon.tsx";
import { Button } from "../../components/ui/button.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import type { AccountView } from "../../contracts/contracts.ts";
import { useI18n } from "../../i18n/context.ts";
import "./account-avatar.css";

type Editor = { scope: string; replace: (source: string) => void };
const AvatarEditor = createContext<Editor | null>(null);

/** The avatar belongs to the current sign-in, not a settings page or a Task. */
export function AccountAvatarSession({
  account,
  generation,
  securityEpoch,
  children,
}: {
  account: AccountView;
  generation: string | null;
  securityEpoch: string;
  children: ReactNode;
}) {
  const scope =
    account.state === "authenticated" && account.accountId && generation
      ? JSON.stringify([generation, securityEpoch, account.accountId])
      : null;
  const [avatar, setAvatar] = useState<{
    scope: string;
    source: string;
  } | null>(null);
  // Hide the previous image in the first render, then drop its bytes. Keep
  // the shell mounted so changing identity cannot reset unrelated UI state.
  useLayoutEffect(() => setAvatar(null), [scope]);
  const source = avatar && avatar.scope === scope ? avatar.source : null;
  return (
    <AccountAvatarSource.Provider value={source}>
      <AvatarEditor.Provider
        value={
          scope
            ? { scope, replace: (source) => setAvatar({ scope, source }) }
            : null
        }
      >
        {children}
      </AvatarEditor.Provider>
    </AccountAvatarSource.Provider>
  );
}

const formats = ["image/jpeg", "image/png", "image/webp"];

function matchesFormat(type: string, header: Uint8Array) {
  const prefix = (...bytes: number[]) =>
    bytes.every((byte, index) => byte === header[index]);
  switch (type) {
    case "image/jpeg":
      return prefix(0xff, 0xd8, 0xff);
    case "image/png":
      return prefix(0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a);
    case "image/webp":
      return (
        prefix(0x52, 0x49, 0x46, 0x46) &&
        String.fromCharCode(...header.slice(8, 12)) === "WEBP"
      );
    default:
      return false;
  }
}

// Only the cropped pixels are retained. The input file, its path and image
// metadata never go to the Host or to local preferences.
async function thumbnail(file: File, signal: AbortSignal) {
  const bitmap = await createImageBitmap(file);
  try {
    signal.throwIfAborted();
    const edge = Math.min(bitmap.width, bitmap.height);
    const canvas = document.createElement("canvas");
    canvas.width = canvas.height = 128;
    const context = canvas.getContext("2d");
    if (!context || !edge) throw new Error("Avatar decode failed");
    context.drawImage(
      bitmap,
      (bitmap.width - edge) / 2,
      (bitmap.height - edge) / 2,
      edge,
      edge,
      0,
      0,
      canvas.width,
      canvas.height,
    );
    const source = canvas.toDataURL("image/png");
    if (!source.startsWith("data:image/png;base64,"))
      throw new Error("Avatar encoding failed");
    return source;
  } finally {
    bitmap.close();
  }
}

export function SettingsAvatar({ disabled }: { disabled: boolean }) {
  const editor = useContext(AvatarEditor);
  if (!editor)
    return (
      <span
        className="settings-avatar"
        data-avatar-icon="person"
        aria-hidden="true"
      >
        <AccountAvatarIcon />
      </span>
    );
  // A picker opened for an old identity must not deliver into the new one.
  return (
    <AvatarPicker
      key={editor.scope}
      disabled={disabled}
      replace={editor.replace}
    />
  );
}

function AvatarPicker({
  disabled,
  replace,
}: {
  disabled: boolean;
  replace: Editor["replace"];
}) {
  const { t } = useI18n();
  const image = useContext(AccountAvatarSource);
  const input = useRef<HTMLInputElement>(null);
  const request = useRef<AbortController | null>(null);
  const [error, setError] = useState<"invalid" | "unreadable" | null>(null);
  const [busy, setBusy] = useState(false);
  useLayoutEffect(() => () => request.current?.abort(), []);

  async function choose(file: File) {
    request.current?.abort();
    const controller = new AbortController();
    request.current = controller;
    const { signal } = controller;
    setError(null);
    setBusy(true);
    try {
      if (
        !file.size ||
        file.size > 2 * 1024 * 1024 ||
        !formats.includes(file.type)
      ) {
        setError("invalid");
        return;
      }
      const header = new Uint8Array(await file.slice(0, 12).arrayBuffer());
      if (signal.aborted) return;
      if (!matchesFormat(file.type, header)) {
        setError("invalid");
        return;
      }
      const source = await thumbnail(file, signal);
      if (!signal.aborted) replace(source);
    } catch {
      if (!signal.aborted) setError("unreadable");
    } finally {
      if (!signal.aborted) {
        request.current = null;
        setBusy(false);
      }
    }
  }

  return (
    <>
      <Button
        type="button"
        size="icon"
        variant="ghost"
        className="settings-avatar session-avatar-edit"
        aria-label={t("account.avatar.choose")}
        title={t("account.avatar.choose")}
        disabled={disabled}
        aria-busy={busy}
        onClick={() => input.current?.click()}
      >
        <AccountAvatarIcon />
        <span className="session-avatar-pencil" aria-hidden="true">
          <Icon name="edit" />
        </span>
      </Button>
      <input
        hidden
        type="file"
        ref={input}
        disabled={disabled}
        accept={formats.join(",")}
        onChange={(event) => {
          const file = event.currentTarget.files?.[0];
          event.currentTarget.value = "";
          if (file && !disabled) void choose(file);
        }}
      />
      {error ? (
        <p className="session-avatar-message" role="alert">
          {t(`account.avatar.${error}`)}
        </p>
      ) : image ? (
        <p className="session-avatar-message" role="status">
          {t("account.avatar.session")}
        </p>
      ) : null}
    </>
  );
}
