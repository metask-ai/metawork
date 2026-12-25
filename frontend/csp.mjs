import { createHash } from "node:crypto";

export const cspPlaceholder = "__METAWORK_CSP__";

export const releaseCsp =
  "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data: blob:; media-src 'self' blob:; connect-src 'self'";

// Where the Host serves what a preview hands over. The packaged interface is of
// the same origin; one a development server serves is not.
const previewOrigins = "https://native-sdk-app.localhost zero://app";

export function developmentCsp(html) {
  // React Fast Refresh injects an inline preamble. Permit its exact bytes
  // after Vite's HTML transforms without allowing arbitrary inline scripts.
  const hashes = [...html.matchAll(/<script\b[^>]*>([\s\S]*?)<\/script>/gu)]
    .map(([, script]) => script)
    .filter((script) => script.trim())
    .map(
      (script) =>
        `'sha256-${createHash("sha256").update(script).digest("base64")}'`,
    );
  return `default-src 'self'; script-src 'self' ${hashes.join(" ")}; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; media-src 'self' blob: ${previewOrigins}; connect-src 'self' ws://127.0.0.1:5173 http://127.0.0.1:5173 ${previewOrigins}`;
}
