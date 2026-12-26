/** The longest address the Host takes, in bytes; a parsed URL is ASCII. */
const maximumLength = 4096;

const loopbackHost = /^(?:localhost|127\.0\.0\.1|\[::1\])$/i;
const addressHost =
  /^(?:localhost|\d{1,3}(?:\.\d{1,3}){3}|\[[\da-f:.]+\]|(?:[\p{L}\p{N}_](?:[\p{L}\p{M}\p{N}_-]*[\p{L}\p{M}\p{N}_])?\.)+(?=[^.]*\p{L})[\p{L}\p{M}\p{N}-]+\.?)$/iu;

/**
 * The absolute address of a web page, spelled the way the Host takes it, or
 * null: only http and https, without credentials or backslashes, which a
 * browser reads as something else than they show.
 */
export function webPageAddress(value: string): string | null {
  if (!/^https?:\/\//i.test(value) || value.includes("\\")) return null;
  let url: URL;
  try {
    url = new URL(value);
  } catch {
    return null;
  }
  if (!url.hostname || url.username || url.password) return null;
  return url.href.length <= maximumLength ? url.href : null;
}

/**
 * What the user typed in the address field, as an address to open. Without
 * a protocol a host name is opened over https, and this computer's own over
 * http. Anything that is not an address is null: nothing is searched for.
 */
export function typedWebAddress(typed: string): string | null {
  const value = typed.trim();
  if (!value || /\s/.test(value)) return null;
  if (/^[a-z][a-z\d+.-]*:\/\//i.test(value)) return webPageAddress(value);
  const authority = value.split(/[/?#]/, 1)[0]!;
  const [, host, port] =
    /^(\[[^\]]*\]|[^:]*)(:\d{1,5})?$/.exec(authority) ?? [];
  if (!host || !addressHost.test(host)) return null;
  const protocol = loopbackHost.test(host) ? "http" : "https";
  return webPageAddress(
    `${protocol}://${host}${port ?? ""}${value.slice(authority.length)}`,
  );
}
