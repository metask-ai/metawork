import tailwindcss from "@tailwindcss/vite";
import react from "@vitejs/plugin-react";
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { defineConfig } from "vite";
import { readNativePackageManifest } from "../scripts/package-metadata.mjs";
import { cspPlaceholder, developmentCsp, releaseCsp } from "./csp.mjs";

const repositoryRoot = fileURLToPath(new URL("../", import.meta.url));
const productMetadata = readNativePackageManifest(repositoryRoot).metadata;

export default defineConfig(({ command }) => ({
  define: {
    __METAWORK_PRODUCT_VERSION__: JSON.stringify(productMetadata.version),
  },
  plugins: [
    react(),
    tailwindcss(),
    {
      name: "metawork-license",
      apply: "build",
      async generateBundle() {
        this.emitFile({
          type: "asset",
          fileName: "licenses/METAWORK.txt",
          source: await readFile(new URL("../LICENSE", import.meta.url)),
        });
        // Its own licence and those of what it is built from, as the installed
        // version states them.
        const notices = await Promise.all(
          ["LICENSE", "THIRD_PARTY_NOTICES.md"].map((name) =>
            readFile(
              new URL(
                `../node_modules/@silurus/ooxml/${name}`,
                import.meta.url,
              ),
              "utf8",
            ),
          ),
        );
        this.emitFile({
          type: "asset",
          fileName: "licenses/SILURUS-OOXML.txt",
          source: ["@silurus/ooxml", ...notices].join("\n\n"),
        });
      },
    },
    {
      // Draws whole pages in a worker, which nothing here asks for: three more
      // copies of the component, and none an older WebKit could read.
      name: "metawork-office-render-worker",
      apply: "build",
      enforce: "pre",
      load(id) {
        return /@silurus[\\/]ooxml[\\/]dist[\\/]render-worker-host-/.test(id)
          ? "export function createRenderWorker() { throw new Error('left out of the build'); }"
          : undefined;
      },
    },
    {
      name: "metawork-csp",
      transformIndexHtml: {
        order: "post",
        handler(html) {
          if (!html.includes(cspPlaceholder)) {
            throw new Error(`missing CSP placeholder: ${cspPlaceholder}`);
          }
          return html.replace(
            cspPlaceholder,
            command === "serve" ? developmentCsp(html) : releaseCsp,
          );
        },
      },
    },
  ],
  build: {
    target: "safari16",
    cssTarget: "safari16",
    rolldownOptions: {
      output: {
        codeSplitting: {
          // One file under one name, fetched with the first Office document.
          // What it shares with the interface stays out of it, or the
          // interface would fetch it at every start.
          includeDependenciesRecursively: false,
          groups: [{ name: "office-preview", test: /@silurus[\\/]ooxml/ }],
        },
      },
    },
  },
  server: {
    host: "127.0.0.1",
    port: 5173,
    strictPort: true,
  },
}));
