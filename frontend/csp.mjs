import { createHash } from "node:crypto";

export const cspPlaceholder = "__METAWORK_CSP__";

// What the component that draws Office documents needs, and no more: to compile
// the WebAssembly it ships with, and to start its worker, which it builds from
// its own text. Neither lets a string of the page run: `eval` and inline
// scripts stay refused, and the worker is held to this same policy.
const documentScript = "'wasm-unsafe-eval'";
const documentWorker = "worker-src blob:";

export const releaseCsp = `default-src 'self'; script-src 'self' ${documentScript}; ${documentWorker}; style-src 'self'; img-src 'self' data: blob:; media-src 'self'; connect-src 'self'`;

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
  return `default-src 'self'; script-src 'self' ${documentScript} ${hashes.join(" ")}; ${documentWorker}; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; media-src 'self' ${previewOrigins}; connect-src 'self' ws://127.0.0.1:5173 http://127.0.0.1:5173 ${previewOrigins}`;
}
