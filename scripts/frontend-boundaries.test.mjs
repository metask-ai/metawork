import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { readdir, readFile } from "node:fs/promises";
import { relative, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";
import {
  checkBoundaries,
  clientMemberCaps,
  clientMemberCounts,
  hostAccessExceptions,
  layerOf,
  layers,
  nativeSdkImportExceptions,
  officeComponentModule,
  registeredDirectories,
} from "./test-support/frontend-boundaries.mjs";

const sourceRoot = fileURLToPath(new URL("../frontend/src/", import.meta.url));

async function sourceFiles(directory) {
  const entries = await readdir(directory, { withFileTypes: true });
  const files = [];
  for (const entry of entries) {
    const path = resolve(directory, entry.name);
    if (entry.isDirectory()) files.push(...(await sourceFiles(path)));
    else if (/\.(?:ts|tsx)$/.test(entry.name) && !entry.name.endsWith(".d.ts"))
      files.push(path);
  }
  return files;
}

function relativeImports(source) {
  return new Set(
    [
      ...source.matchAll(
        /(?:from\s+|import\s*\()\s*["'](\.{1,2}\/[^"']+)["']/g,
      ),
      ...source.matchAll(/\bimport\s+["'](\.{1,2}\/[^"']+)["']/g),
    ].map((match) => match[1]),
  );
}

/** Every file under frontend/src; only .ts/.tsx contents are read. */
async function sourceTree(directory = sourceRoot, tree = new Map()) {
  for (const entry of await readdir(directory, { withFileTypes: true })) {
    const path = resolve(directory, entry.name);
    if (entry.isDirectory()) await sourceTree(path, tree);
    else
      tree.set(
        relative(sourceRoot, path).split(sep).join("/"),
        /\.(?:ts|tsx)$/.test(entry.name) ? await readFile(path, "utf8") : "",
      );
  }
  return tree;
}

function rulesBroken(files, options) {
  return checkBoundaries(new Map(Object.entries(files)), options).map(
    (violation) => violation.rule,
  );
}

test("Renderer modules preserve the approved dependency direction", async () => {
  const tree = await sourceTree();
  assert.deepEqual(checkBoundaries(tree), []);

  // App composition belongs in app/.
  assert.equal(tree.has("app/App.tsx"), true);
  // An R12 exception names a file that exists.
  for (const path of nativeSdkImportExceptions)
    assert.equal(tree.has(path), true, path);
  // So does the one module R13 lets name the Office component.
  assert.equal(tree.has(officeComponentModule), true);
  // An R7 exception is still needed: without it, its file breaks R7.
  assert.deepEqual(
    checkBoundaries(tree, { hostAccessExceptions: {} })
      .map(({ rule, file }) => `${rule} ${file}`)
      .sort(),
    Object.keys(hostAccessExceptions)
      .map((path) => `R7 ${path}`)
      .sort(),
  );
  // Every registered directory has a row in the layer table.
  for (const directory of registeredDirectories)
    assert.ok(layers[layerOf(`${directory}/x.ts`)?.layer], directory);

  // Each cap is what its file names now: a change that moves client calls
  // out of an app/ file lowers its cap with them, and drops the cap of a
  // file it removes.
  const counts = clientMemberCounts(tree);
  for (const [path, cap] of Object.entries(clientMemberCaps))
    assert.equal(
      counts.get(path),
      cap,
      `${path}: set its client member cap to what it names now`,
    );
});

/**
 * One synthetic violation per case, and the rule the checker must name. The
 * assertions of the regex-based check this table replaced are marked "was:".
 */
const violationSamples = [
  // R1: only registered top-level entries; no import may leave the table.
  ["R1", { "lib/x.ts": "export const x = 1;" }],
  ["R1", { "stores2/store.ts": "export const x = 1;" }],
  // The old store directory: its files live in stores/.
  ["R1", { "app-state/store.ts": "export const x = 1;" }],
  // The old transport directory: its files live in contracts/ and services/.
  ["R1", { "bridge/client.ts": "export const x = 1;" }],
  ["R1", { "features/x/a.ts": 'import { c } from "../../bridge/client.ts";' }],
  // was: App composition belongs in app/.
  ["R1", { "App.tsx": "export default function App() { return null; }" }],
  ["R1", { "features/x/a.ts": 'import { y } from "../../lib/y.ts";' }],
  [
    "R1",
    { "features/x/a.ts": "export const load = (n: string) => import(n);" },
  ],
  // R2: features never reach the composition layer, not even for a type.
  [
    "R2",
    {
      "features/x/A.tsx":
        'import { useHostSettings } from "../../app/host-settings.ts";',
    },
  ],
  [
    "R2",
    {
      "features/x/A.tsx":
        'import type { HostSettingsControl } from "../../app/host-settings.ts";',
    },
  ],
  [
    "R2",
    {
      "features/x/a.ts":
        'export { productVersion } from "../../app/product-identity.ts";',
    },
  ],
  ["R2", { "features/x/a.ts": 'void import("../../main.tsx");' }],
  // R3, was: features do not reach into each other.
  ["R3", { "features/mcp/A.tsx": 'import { B } from "../skills/B.ts";' }],
  ["R3", { "features/mcp/a.ts": 'type S = import("../skills/B.ts").Skill;' }],
  // R4: lower layers and side branches never import features or app/.
  ["R4", { "stores/s.ts": 'import { y } from "../features/x/y.ts";' }],
  ["R4", { "i18n/x.ts": 'import App from "../app/App.tsx";' }],
  // was: bridge/ (now services/ and contracts/) imports no product layer.
  ["R4", { "services/client.ts": 'import { y } from "../features/x/y.ts";' }],
  ["R4", { "contracts/contracts.ts": 'import "../app/App.tsx";' }],
  // was: components are reusable UI, below app/ and features.
  [
    "R4",
    { "components/ui/x.tsx": 'import { y } from "../../features/x/y.ts";' },
  ],
  ["R4", { "components/x.tsx": 'import { App } from "../app/App.tsx";' }],
  ["R4", { "platform/x.ts": 'import { y } from "../app/y.ts";' }],
  // R5: the order among lower layers.
  [
    "R5",
    { "services/client.ts": 'import { store } from "../stores/store.ts";' },
  ],
  // contracts/ imports no other layer, only platform/ types.
  [
    "R5",
    {
      "contracts/contracts.ts":
        'import { BridgeClient } from "../services/client.ts";',
    },
  ],
  [
    "R5",
    {
      "contracts/x.ts":
        'import type { C } from "../services/snapshot/view-cache.ts";',
    },
  ],
  [
    "R5",
    {
      "contracts/x.ts":
        'import { readLocalPreference } from "../platform/x.ts";',
    },
  ],
  ["R5", { "contracts/x.ts": 'import { store } from "../stores/store.ts";' }],
  [
    "R5",
    {
      "stores/x.ts":
        'import type { BridgeClient } from "../services/client.ts";',
    },
  ],
  [
    "R5",
    {
      "services/connection.ts":
        'import { readLocalPreference } from "../platform/x.ts";',
    },
  ],
  // was: bridge/ and app-state/ import no UI layer.
  [
    "R5",
    {
      "services/connection.ts":
        'import { Icon } from "../components/ui/Icon.tsx";',
    },
  ],
  [
    "R5",
    {
      "services/connection.ts":
        'import type { MessageId } from "../i18n/context.ts";',
    },
  ],
  [
    "R5",
    { "stores/x.ts": 'import { Icon } from "../components/ui/Icon.tsx";' },
  ],
  ["R5", { "stores/x.ts": 'export * from "../i18n/context.ts";' }],
  // stores/ names messages by their catalog type, never the catalog itself.
  ["R5", { "stores/x.ts": 'import { translate } from "../i18n/runtime.ts";' }],
  [
    "R5",
    {
      "stores/x.ts": 'import { type MessageId, t } from "../i18n/context.ts";',
    },
  ],
  // was: components import neither bridge/ nor app-state/. They may now take
  // contract types, but no contract value and nothing from services/.
  [
    "R5",
    {
      "components/FileMenu.tsx":
        'import { emptyView } from "../contracts/contracts.ts";',
    },
  ],
  [
    "R5",
    {
      "components/ui/x.tsx":
        'import type { BridgeClient } from "../../services/client.ts";',
    },
  ],
  [
    "R5",
    {
      "components/ai/x.tsx":
        'import { selectors } from "../../stores/selectors.ts";',
    },
  ],
  // i18n may take contract types only.
  [
    "R5",
    { "i18n/x.ts": 'import { commands } from "../contracts/contracts.ts";' },
  ],
  ["R5", { "i18n/x.ts": 'import type { C } from "../services/client.ts";' }],
  ["R5", { "platform/x.ts": 'import { t } from "../i18n/runtime.ts";' }],
  // services/react/ binds the channel to React: it takes services/ and
  // contracts/ only, and nothing below it takes it.
  [
    "R5",
    { "services/react/x.ts": 'import { store } from "../../stores/store.ts";' },
  ],
  [
    "R5",
    {
      "services/react/x.tsx":
        'import { Button } from "../../components/ui/button.tsx";',
    },
  ],
  [
    "R5",
    {
      "services/connection.ts":
        'import { useHostSession } from "./react/host.tsx";',
    },
  ],
  [
    "R5",
    {
      "stores/x.ts":
        'import type { HostSession } from "../services/react/host.tsx";',
    },
  ],
  [
    "R5",
    {
      "components/x.tsx":
        'import { useHostSession } from "../services/react/host.tsx";',
    },
  ],
  // stores/react/ binds the stores to React: it takes stores/ and
  // contracts/ only, and nothing below it takes it.
  [
    "R5",
    {
      "stores/selectors.ts": 'import { useStore } from "./react/use-store.ts";',
    },
  ],
  [
    "R5",
    {
      "stores/react/x.ts":
        'import type { BridgeClient } from "../../services/client.ts";',
    },
  ],
  [
    "R5",
    {
      "stores/react/x.ts":
        'import { useHostSession } from "../../services/react/host.tsx";',
    },
  ],
  [
    "R5",
    {
      "services/react/x.ts":
        'import { useNavigationActions } from "../../stores/react/navigation.ts";',
    },
  ],
  [
    "R5",
    {
      "components/x.tsx":
        'import { useNavigationActions } from "../stores/react/navigation.ts";',
    },
  ],
  ["R4", { "stores/react/x.ts": 'import { y } from "../../features/x/y.ts";' }],
  // R6: the transport and the store stay React-free.
  ["R6", { "services/connection.ts": 'import { useState } from "react";' }],
  [
    "R6",
    {
      "services/snapshot/view-cache.ts":
        'import type { ReactNode } from "react";',
    },
  ],
  ["R6", { "services/snapshot/view.tsx": "export const view = <div />;" }],
  [
    "R6",
    {
      "contracts/decode-contracts.ts":
        'import { createRoot } from "react-dom/client";',
    },
  ],
  ["R6", { "contracts/view.tsx": "export const view = <div />;" }],
  // was: app-state/ is React-free and holds no .tsx.
  ["R6", { "stores/x.ts": 'import { useMemo } from "react";' }],
  ["R6", { "stores/x.tsx": "export const x = 1;" }],
  // Their React binding holds no views.
  ["R6", { "stores/react/view.tsx": "export const view = <div />;" }],
  // R7: only a feature's hooks and app/provider.tsx get the Host client.
  [
    "R7",
    {
      "features/mcp/McpPage.tsx":
        'import { useHostClient } from "../../services/react/host.tsx";',
    },
  ],
  [
    "R7",
    {
      "features/mcp/McpPage.tsx":
        'import { useHostClient as host } from "../../services/react/host.tsx";',
    },
  ],
  [
    "R7",
    {
      "features/mcp/McpPage.tsx":
        'import * as host from "../../services/react/host.tsx";',
    },
  ],
  [
    "R7",
    {
      "features/mcp/server-row.ts":
        'export { useHostClient } from "../../services/react/host.tsx";',
    },
  ],
  [
    "R7",
    {
      "features/mcp/server-row.ts":
        'export const load = () => import("../../services/react/host.tsx");',
    },
  ],
  [
    "R7",
    {
      "features/mcp/McpPage.tsx":
        'import { BridgeClient } from "../../services/client.ts";',
    },
  ],
  ["R7", { "features/mcp/model.ts": 'import "../../services/client.ts";' }],
  // The error classes the client re-exports count as the client too: a
  // feature takes the timeout from services/command-timeout.ts.
  [
    "R7",
    {
      "features/scheduled-tasks/ScheduledTasksPage.tsx":
        'import { BridgeCommandTimeoutError } from "../../services/client.ts";',
    },
  ],
  // A hooks file by name only: hooks.ts or a file under hooks/.
  [
    "R7",
    {
      "features/mcp/hooks.tsx":
        'import { useHostClient } from "../../services/react/host.tsx";',
    },
  ],
  // An app/ file that R10 does not cap; App.tsx, which it does, is left to it.
  [
    "R7",
    {
      "app/navigation.ts":
        'import { useHostClient } from "../services/react/host.tsx";',
    },
  ],
  [
    "R7",
    { "main.tsx": 'import { BridgeClient } from "./services/client.ts";' },
  ],
  // The connection handle installs the acceptance hub and sets the view
  // scope: only app/ takes it, not even a feature's hooks.
  [
    "R7",
    {
      "features/x/y.tsx":
        'import { useHostConnection } from "../../services/react/host.tsx";',
    },
  ],
  [
    "R7",
    {
      "features/mcp/hooks.ts":
        'import { useHostConnection } from "../../services/react/host.tsx";',
    },
  ],
  [
    "R7",
    {
      "features/x/y.ts":
        'export { useHostConnection as connect } from "../../services/react/host.tsx";',
    },
  ],
  // The registered exception covers its client.ts import only.
  [
    "R7",
    {
      "features/scheduled-tasks/ScheduledTasksPage.tsx":
        'import { useHostConnection } from "../../services/react/host.tsx";',
    },
  ],
  [
    "R7",
    {
      "main.tsx":
        'import { useHostConnection } from "./services/react/host.tsx";',
    },
  ],
  // HostProvider makes a connection and takes the feedback port: only
  // app/ renders it.
  [
    "R7",
    {
      "features/x/y.tsx":
        'import { HostProvider } from "../../services/react/host.tsx";',
    },
  ],
  [
    "R7",
    {
      "features/mcp/hooks.ts":
        'import { HostProvider as Host } from "../../services/react/host.tsx";',
    },
  ],
  [
    "R7",
    { "main.tsx": 'import { HostProvider } from "./services/react/host.tsx";' },
  ],
  // The runtime of the shared hooks stays inside services/react, types
  // included, even for a feature's hooks and app/.
  [
    "R7",
    {
      "features/mcp/hooks.ts":
        'import { useHostRuntime } from "../../services/react/runtime.ts";',
    },
  ],
  [
    "R7",
    {
      "features/mcp/McpPage.tsx":
        'import type { HostRuntime } from "../../services/react/runtime.ts";',
    },
  ],
  [
    "R7",
    {
      "features/mcp/hooks.ts":
        'export { HostPendingContext } from "../../services/react/runtime.ts";',
    },
  ],
  [
    "R7",
    {
      "app/provider.tsx":
        'import { HostRuntimeContext } from "../services/react/runtime.ts";',
    },
  ],
  [
    "R7",
    {
      "app/App.tsx":
        'const runtime = import("../services/react/runtime.ts");\nexport {};',
    },
  ],
  ["R7", { "main.tsx": 'import "./services/react/runtime.ts";' }],
  // R8: only app/ imports a store's write side, types included.
  [
    "R8",
    {
      "features/x/y.ts":
        'import { snapshotWriter } from "../../stores/snapshot-writer.ts";',
    },
  ],
  [
    "R8",
    {
      "features/x/y.ts":
        'import type { W } from "../../stores/navigation-writer.ts";',
    },
  ],
  [
    "R8",
    {
      "stores/selectors.ts":
        'import { snapshotWriter } from "./snapshot-writer.ts";',
    },
  ],
  // Only a store's own read module takes from its writer.
  [
    "R8",
    {
      "stores/navigation.ts":
        'import { snapshotSource } from "./snapshot-writer.ts";',
    },
  ],
  [
    "R8",
    {
      "main.tsx":
        'import { snapshotWriter } from "./stores/snapshot-writer.ts";',
    },
  ],
  // The store's own read module takes the read side alone, so it cannot
  // hand the writes on.
  [
    "R8",
    {
      "stores/snapshot.ts": [
        'import { snapshotWriter } from "./snapshot-writer.ts";',
        "export const accept = snapshotWriter.accept;",
      ].join("\n"),
    },
  ],
  [
    "R8",
    {
      "stores/snapshot.ts":
        'export { snapshotWriter as accept } from "./snapshot-writer.ts";',
    },
  ],
  [
    "R8",
    {
      "stores/snapshot.ts":
        'import { snapshotSource, snapshotWriter } from "./snapshot-writer.ts";',
    },
  ],
  [
    "R8",
    { "stores/snapshot.ts": 'import * as writer from "./snapshot-writer.ts";' },
  ],
  ["R8", { "stores/snapshot.ts": 'export * from "./snapshot-writer.ts";' }],
  ["R8", { "stores/snapshot.ts": 'import "./snapshot-writer.ts";' }],
  [
    "R8",
    {
      "stores/snapshot.ts":
        'import type { SnapshotWrite } from "./snapshot-writer.ts";',
    },
  ],
  [
    "R8",
    {
      "stores/snapshot.ts":
        'type W = import("./snapshot-writer.ts").SnapshotWrite;\nexport {};',
    },
  ],
  // Only app/ provides what it implements for features.
  [
    "R8",
    {
      "features/x/y.tsx":
        'import { NavigationProvider } from "../../stores/react/navigation.ts";',
    },
  ],
  [
    "R8",
    {
      "features/x/y.ts":
        'import * as navigation from "../../stores/react/navigation.ts";',
    },
  ],
  [
    "R8",
    {
      "features/x/y.ts":
        'export { NavigationProvider as Provider } from "../../stores/react/navigation.ts";',
    },
  ],
  [
    "R8",
    {
      "main.tsx":
        'import { NavigationProvider } from "./stores/react/navigation.ts";',
    },
  ],
  // R9, was: window.zero only in bridge/ (now services/).
  ["R9", { "features/x/y.ts": 'window.zero.invoke("x");' }],
  ["R9", { "app/App.tsx": "// window.zero is not ours\nexport {};" }],
  ["R9", { "contracts/contracts.ts": "export const raw = window.zero;" }],
  ["R9", { "services/react/host.tsx": "export const raw = window.zero;" }],
  // R11: services/ holds only its registered Host/SDK channel entries.
  ["R11", { "services/theme.ts": "export const theme = {};" }],
  ["R11", { "services/format-date.ts": "export const format = () => '';" }],
  ["R11", { "services/utils/retry.ts": "export const retry = () => {};" }],
  ["R11", { "services/README.md": "" }],
  // R12: only services/ imports the Native SDK package, types included.
  [
    "R12",
    {
      "features/x/y.ts":
        'import type { NativeSdkJson } from "@native-sdk/cli";',
    },
  ],
  [
    "R12",
    {
      "contracts/x.ts":
        'type J = import("@native-sdk/cli").NativeSdkJson;\nexport {};',
    },
  ],
  ["R12", { "app/App.tsx": 'export { type X } from "@native-sdk/cli/x";' }],
  ["R12", { "main.tsx": 'import "@native-sdk/cli";' }],
  [
    "R12",
    {
      "services/react/x.ts":
        'import type { NativeSdkJson } from "@native-sdk/cli";',
    },
  ],
  ["R12", { "vite-env.d.ts": 'import "@native-sdk/cli";\nexport {};' }],
  // R13: one module names the Office component, types included.
  [
    "R13",
    {
      "features/task-panel/a.ts":
        'export const load = () => import("@silurus/ooxml/xlsx");',
    },
  ],
  [
    "R13",
    {
      "features/x/a.ts":
        'import type { XlsxWorkbook } from "@silurus/ooxml/xlsx";',
    },
  ],
  ["R13", { "app/App.tsx": 'import "@silurus/ooxml";' }],
];

test("each boundary rule rejects its synthetic violation", () => {
  for (const [rule, files] of violationSamples)
    assert.deepEqual(
      rulesBroken(files),
      [rule],
      `${rule}: ${JSON.stringify(files)}`,
    );
});

test("the boundary check reads real imports, not text", () => {
  for (const files of [
    // Comments and strings are not imports.
    {
      "features/x/a.ts":
        '// import { App } from "../../app/App.tsx";\nconst path = "../../app/App.tsx";',
    },
    // A feature takes its own files and the lower layers.
    {
      "features/mcp/a.ts": [
        'import { b } from "./b.ts";',
        'import { c } from "./nested/c.ts";',
        'import type { BridgeClient } from "../../services/client.ts";',
        'import { useHostSession } from "../../services/react/host.tsx";',
        'import { emptyView } from "../../contracts/contracts.ts";',
        'import { store } from "../../stores/store.ts";',
        'import { Button } from "../../components/ui/button.tsx";',
        'import { useI18n } from "../../i18n/context.ts";',
        'import { readLocalPreference } from "../../platform/local-preferences.ts";',
      ].join("\n"),
    },
    // Type-only, in every spelling, where only types are allowed.
    {
      "i18n/a.ts": 'import type { TaskView } from "../contracts/contracts.ts";',
      "i18n/b.ts": 'import { type TaskView } from "../contracts/contracts.ts";',
      "i18n/c.ts": 'export type { TaskView } from "../contracts/contracts.ts";',
      "i18n/d.ts": 'type T = import("../contracts/contracts.ts").TaskView;',
      "components/FileMenu.tsx":
        'import type { FileView } from "../contracts/contracts.ts";',
      "components/ai/x.tsx":
        'import { type TaskView } from "../../contracts/contracts.ts";',
      "contracts/settings.ts":
        'import type { Locale } from "../platform/local-preferences.ts";',
      "services/client.ts":
        'import type { P } from "../platform/local-preferences.ts";',
    },
    // stores/ takes contract values; services/ takes contract values.
    {
      "stores/store.ts":
        'import { emptyView } from "../contracts/contracts.ts";',
      // A message named by its catalog type.
      "stores/feedback-state.ts":
        'import type { MessageId } from "../i18n/context.ts";',
      "contracts/contracts.ts": 'import { commands } from "./commands.ts";',
      "services/client.ts":
        'import { commands } from "../contracts/commands.ts";',
      "services/snapshot/view-cache.ts":
        'import { decode } from "../../contracts/decode-contracts.ts";',
      "services/requests/mcp.ts":
        'import { BridgeClient } from "../client.ts";',
      "services/react/HostProvider.ts": 'import { c } from "../client.ts";',
    },
    // The React binding of the session, and who may take what from it.
    {
      "services/react/host.tsx": [
        'import { useState } from "react";',
        'import { BridgeClient } from "../client.ts";',
        'import type { ViewScope } from "../../contracts/contracts.ts";',
        "export const view = <div />;",
      ].join("\n"),
      "features/mcp/hooks.ts": [
        'import { useHostClient } from "../../services/react/host.tsx";',
        'import { BridgeClient } from "../../services/client.ts";',
      ].join("\n"),
      "features/mcp/hooks/server.ts":
        'import { useHostClient } from "../../../services/react/host.tsx";',
      "features/mcp/McpPage.tsx": [
        'import { useHostSession, type HostSession } from "../../services/react/host.tsx";',
        'import type { BridgeClient } from "../../services/client.ts";',
        'type C = import("../../services/client.ts").BridgeClient;',
      ].join("\n"),
      "app/provider.tsx": [
        'import { BridgeClient } from "../services/client.ts";',
        'import { HostProvider } from "../services/react/host.tsx";',
        'import { snapshotWriter } from "../stores/snapshot-writer.ts";',
      ].join("\n"),
      // A registered access point, capped by R10.
      "app/App.tsx":
        'import { useHostClient } from "../services/react/host.tsx";',
      // The command timeout has a module of its own.
      "features/scheduled-tasks/ScheduledTasksPage.tsx":
        'import { BridgeCommandTimeoutError } from "../../services/command-timeout.ts";',
      "stores/snapshot.ts":
        'import { snapshotSource } from "./snapshot-writer.ts";',
      "stores/run-input.ts":
        'export { runInputSource as runInputStore } from "./run-input-writer.ts";',
      "features/x/y.ts":
        'import { snapshotStore } from "../../stores/snapshot.ts";',
      // app/ holds the Host connection: the acceptance hub and the scope.
      "app/navigation.ts":
        'import { useHostConnection } from "../services/react/host.tsx";',
    },
    // The shared Host hooks: public to features and app/; their runtime
    // only to services/react.
    {
      "features/mcp/hooks.ts": [
        'import { useHostCommand } from "../../services/react/host-command.ts";',
        'import { useHostRead } from "../../services/react/host-read.ts";',
      ].join("\n"),
      "features/mcp/McpPage.tsx":
        'import { useHostCommandPending, type HostCommandOutcome } from "../../services/react/host-command.ts";',
      "app/App.tsx":
        'import { useHostCommand } from "../services/react/host-command.ts";',
      "services/react/host-command.ts":
        'import { useHostRuntime } from "./runtime.ts";',
      "services/react/host.tsx":
        'import { HostRuntimeContext } from "./runtime.ts";',
    },
    // The React binding of the stores, and who takes it.
    {
      "stores/react/navigation.ts": [
        'import { createContext, useContext } from "react";',
        'import type { NavigationActions } from "../navigation.ts";',
      ].join("\n"),
      "features/x/y.tsx":
        'import { useNavigationActions } from "../../stores/react/navigation.ts";',
      "app/App.tsx":
        'import { NavigationProvider } from "../stores/react/navigation.ts";',
    },
    // services/ and the global declaration entry take the Native SDK types.
    {
      "services/client.ts":
        'import type { NativeSdkJson } from "@native-sdk/cli";',
      "services/snapshot/snapshot-client.ts":
        'type J = import("@native-sdk/cli").NativeSdkJson;',
      "native-sdk.d.ts": 'import "@native-sdk/cli";\n\nexport {};',
    },
    // Assets and stylesheets have no layer; the root entries compose all.
    {
      "components/ui/Logo.tsx":
        'import logo from "../../../../assets/brand/logo.svg?url";',
      "features/inbox/Inbox.tsx": 'import "./inbox.css";',
      "main.tsx": 'import "./index.css";\nimport App from "./app/App.tsx";',
      "bootstrap.ts": 'void import("./main.tsx");',
      "vite-env.d.ts": "declare const version: string;",
      "index.css": "",
      "styles/tokens.css": "",
      "contracts/__fixtures__/view.fixture": "",
      "components/ai/README.md": "",
    },
  ])
    assert.deepEqual(rulesBroken(files), [], JSON.stringify(files));
});

test("R10 caps the distinct client members each app/ file names", () => {
  const app = {
    "app/App.tsx": [
      "client.renameTask(id);",
      "void client",
      "  .fileChangeDiff(taskId);",
      "props.client.renameTask(id);",
      "// client.notCounted()",
    ].join("\n"),
  };
  assert.deepEqual(
    rulesBroken(app, { clientMemberCaps: { "app/App.tsx": 2 } }),
    [],
  );
  assert.deepEqual(
    rulesBroken(app, { clientMemberCaps: { "app/App.tsx": 1 } }),
    ["R10"],
  );
  // An app/ file without a cap may name none.
  assert.deepEqual(rulesBroken({ "app/new.ts": "client.foo();" }), ["R10"]);
  // Features are not capped: R7 decides which of their files get the client.
  assert.deepEqual(rulesBroken({ "features/x/hooks.ts": "client.foo();" }), []);
});

test("R10 keeps the Run's requests out of App once the Run has moved", async () => {
  const tree = await sourceTree();
  const app = { "app/App.tsx": tree.get("app/App.tsx") };
  assert.deepEqual(rulesBroken(app), []);
  // Migration 13 took these to features/tasks: naming one in App again is
  // one member over App.tsx's cap.
  for (const call of [
    "client.tasks.compact(taskId, bindingEpoch);",
    "client.readRunProcess(taskId, runId, afterOrder);",
  ])
    assert.deepEqual(
      rulesBroken({ "app/App.tsx": `${app["app/App.tsx"]}\n${call}\n` }),
      ["R10"],
      call,
    );
});

test("R10 keeps the Composer's requests out of App once the Composer has moved", async () => {
  const tree = await sourceTree();
  const app = { "app/App.tsx": tree.get("app/App.tsx") };
  assert.deepEqual(rulesBroken(app), []);
  // Migration 14 took these to features/composer: naming one in App again is
  // one member over App.tsx's cap.
  for (const call of [
    "client.attachments.add(recover);",
    "client.media.thumbnail(target);",
    "client.tasks.selectModel(taskId, intent);",
    "client.workspaces.refreshSkillCatalog(workspaceId);",
    "client.onFileDrop(drop);",
  ])
    assert.deepEqual(
      rulesBroken({ "app/App.tsx": `${app["app/App.tsx"]}\n${call}\n` }),
      ["R10"],
      call,
    );
});

test("R10 keeps the submission's requests out of App once it has moved", async () => {
  const tree = await sourceTree();
  const app = { "app/App.tsx": tree.get("app/App.tsx") };
  assert.deepEqual(rulesBroken(app), []);
  // Migration 15 took these to features/composer: naming one in App again is
  // one member over App.tsx's cap.
  for (const call of [
    "client.tasks.create(workspace, intent);",
    "client.tasks.stop(taskId);",
    "client.fetchSnapshot(scope);",
    "client.readInboxTask(binding, taskId);",
  ])
    assert.deepEqual(
      rulesBroken({ "app/App.tsx": `${app["app/App.tsx"]}\n${call}\n` }),
      ["R10"],
      call,
    );
});

test("AI UI stays above Foundation UI and below product features", async () => {
  const aiRoot = resolve(sourceRoot, "components", "ai");
  const files = await sourceFiles(aiRoot);
  assert.deepEqual(
    files.map((file) => relative(aiRoot, file)).sort(),
    [
      "Activity.tsx",
      "CodeBlock.tsx",
      "Composer.tsx",
      "Conversation.tsx",
      "Intervention.tsx",
      "Markdown.tsx",
      "Message.tsx",
      "index.ts",
      "markdown-file-links.ts",
      "markdown-syntax.ts",
    ],
    "AI UI keeps one minimal public rendering vocabulary",
  );

  for (const file of files) {
    const source = await readFile(file, "utf8");
    const path = relative(sourceRoot, file);

    assert.doesNotMatch(
      source,
      /from\s+["']\.\.\/(?:features|contracts|services|stores|app)\//,
      `${path} must not import product or transport owners`,
    );
    assert.doesNotMatch(
      source,
      /<(?:button|input|textarea)\b/,
      `${path} must compose Foundation controls instead of recreating them`,
    );

    for (const specifier of relativeImports(source)) {
      if (specifier.startsWith("../")) {
        assert.match(
          specifier,
          /^\.\.\/ui(?:\/|$)/,
          `${path} may only reach Foundation UI through ../ui/*`,
        );
      }
    }
  }
});

test("central conversation paths use only the shared AI UI vocabulary", async () => {
  const [taskContent, approval, composer] = await Promise.all([
    readFile(
      resolve(sourceRoot, "features", "tasks", "TaskContent.tsx"),
      "utf8",
    ),
    readFile(
      resolve(sourceRoot, "features", "approvals", "ApprovalPanel.tsx"),
      "utf8",
    ),
    readFile(
      resolve(sourceRoot, "features", "composer", "ComposerFooter.tsx"),
      "utf8",
    ),
  ]);

  assert.match(taskContent, /<Conversation/);
  assert.match(taskContent, /<Message\s+role="user"/);
  assert.match(taskContent, /<Message\s+role="assistant"/);
  assert.match(taskContent, /<Activity/);
  assert.match(approval, /<Intervention/);
  assert.match(composer, /<Composer/);

  const legacy =
    /task-content|task-turn|task-input"|assistant-response|task-active-status|task-outcome|inline-request|className="composer"/;
  assert.doesNotMatch(taskContent, legacy);
  assert.doesNotMatch(approval, legacy);
  assert.doesNotMatch(composer, legacy);
});

test("Account states never replace or reinterpret the App", async () => {
  const app = await readFile(resolve(sourceRoot, "app", "App.tsx"), "utf8");
  // The Composer's admission is in features/composer.
  const composer = await readFile(
    resolve(sourceRoot, "features", "composer", "hooks", "composer.ts"),
    "utf8",
  );
  const newTask = await readFile(
    resolve(sourceRoot, "features", "tasks", "NewTaskView.tsx"),
    "utf8",
  );
  const accountIdentity = await readFile(
    resolve(sourceRoot, "features", "account", "AccountIdentity.tsx"),
    "utf8",
  );
  assert.doesNotMatch(app, /AccountGate|accountGateRequired/);
  assert.doesNotMatch(app, /accountSurfacePolicy|accountSetupRedirected/);
  assert.doesNotMatch(app, /newTaskSetup|task\.setup\./);
  assert.match(newTask, /\{composer\}/);
  assert.match(accountIdentity, /actions\.login &&[\s\S]*?onBeginLogin/);
  assert.match(accountIdentity, /actions\.cancel &&[\s\S]*?onCancel/);
  assert.doesNotMatch(app, /workbenchEntered|setWorkbenchEntered/);
  // New object admission still uses its actual model/Workspace authority.
  // Once identity acquisition began, continuous delivery uses that same Task.
  assert.match(
    composer,
    /const canCreateTask =\s*snapshot\.newTaskAdmission\.available &&\s*newTaskWorkspaceReady &&\s*newTaskModelState\.valid &&\s*!metaskAdmission\(/,
  );
  assert.match(
    composer,
    /!newTaskDraftActive \|\| taskIdentityPending \|\| canCreateTask/,
  );
  assert.match(composer, /activeTask\?\.inputAcceptance\.available/);
  assert.doesNotMatch(app, /setStatus\(\s*\{/);
  assert.doesNotMatch(app, /AccountPrerequisite|prerequisite=\{/);
  assert.doesNotMatch(
    await readFile(
      resolve(sourceRoot, "features", "composer", "ComposerFooter.tsx"),
      "utf8",
    ),
    /Account|prerequisite/,
  );
});

test("Task persistence failure remains diagnostic without blocking mutations", async () => {
  const app = await readFile(resolve(sourceRoot, "app", "App.tsx"), "utf8");
  const store = await readFile(
    resolve(sourceRoot, "stores", "store.ts"),
    "utf8",
  );
  const taskList = await readFile(
    resolve(sourceRoot, "features", "tasks", "TaskList.tsx"),
    "utf8",
  );
  const confirmationNotice = await readFile(
    resolve(sourceRoot, "components", "ConfirmationNotice.tsx"),
    "utf8",
  );
  const historyRecovery = await readFile(
    resolve(sourceRoot, "features", "tasks", "TaskHistoryRecovery.tsx"),
    "utf8",
  );
  assert.match(app, /const appMutationDisabled =\s*bridgeUnavailable;/);
  assert.doesNotMatch(app, /taskHistoryMutationBlocked/);
  assert.doesNotMatch(store, /taskHistoryMutationBlocked/);
  assert.match(app, /const taskMutationDisabled =\s*appMutationDisabled \|\|/);
  assert.match(app, /<TaskList[\s\S]*tasks=\{navigableTaskItems\}/);
  assert.match(taskList, /className="task-list-item focus-ring"/);
  assert.match(taskList, /disabled=\{\s*taskMutationDisabled/);
  // The Task list's history notice, which the App mounts in the sidebar.
  assert.match(app, /<TaskHistoryRecovery[\s\S]*?<TaskList/);
  assert.match(
    historyRecovery,
    /<ConfirmationNotice[\s\S]*?className="task-persistence-error"[\s\S]*?actionAvailable=\{/,
  );
  assert.match(confirmationNotice, /className=\{className\} role="alert"/);
});

// "degraded Task history does not create a permanent sidebar alert" read
// App.tsx's source; task-list-host tests it as behavior: "a damaged Task
// history offers recovery … a degraded one offers nothing".

test("draft Workspace selection stays local until Task creation", async () => {
  const [app, composer, search] = await Promise.all([
    readFile(resolve(sourceRoot, "app", "App.tsx"), "utf8"),
    readFile(
      resolve(sourceRoot, "features", "composer", "hooks", "composer.ts"),
      "utf8",
    ),
    readFile(
      resolve(sourceRoot, "features", "search", "useGlobalSearch.ts"),
      "utf8",
    ),
  ]);
  assert.match(
    composer,
    /function setDraftWorkspaceById\(workspaceId: string\) \{[\s\S]*?newTaskDrafts\.setDirectory\(\{[\s\S]*?kind: "explicit"/,
  );
  for (const source of [app, composer])
    assert.doesNotMatch(
      source,
      /client\.selectWorkspace|WorkspaceSelectionIntents/,
    );
  assert.match(app, /onSelectTask=\{\(id\) => \{\s*navigation\.openTask\(id\)/);
  assert.match(search, /openTask\(result\.taskId\)/);
});

test("Task and draft contexts do not recreate a global active Workspace", async () => {
  const [app, drafts, store, selectors] = await Promise.all([
    readFile(resolve(sourceRoot, "app", "App.tsx"), "utf8"),
    readFile(
      resolve(sourceRoot, "features", "composer", "hooks", "drafts.ts"),
      "utf8",
    ),
    readFile(resolve(sourceRoot, "stores", "store.ts"), "utf8"),
    readFile(resolve(sourceRoot, "stores", "selectors.ts"), "utf8"),
  ]);
  assert.doesNotMatch(app, /navigationWorkspaceId|activeWorkspaceId/);
  assert.doesNotMatch(store, /activeWorkspaceId/);
  assert.doesNotMatch(selectors, /selectCurrentWorkspace/);
  assert.doesNotMatch(app, /snapshot\.selectedWorkspaceId/);
  assert.doesNotMatch(drafts, /navigationWorkspaceId|activeWorkspaceId/);
  assert.match(
    drafts,
    /const composerWorkspaceId = newTaskDraftActive\s*\? draftDirectoryId\s*: (activeTask\?\.workspaceId \?\? selectedTaskSummary\?\.workspaceId|\(activeTask\?\.workspaceId \?\? selectedTaskSummary\?\.workspaceId\))/,
  );
  assert.match(
    app,
    /const selectedTaskSummary = snapshot\.taskIndex\.find\(\s*\(task\) => task\.id === appState\.activeTaskId/,
  );
});

test("Settings is a full content overlay that preserves the App mount", async () => {
  const [app, shell, navigation, css] = await Promise.all([
    readFile(resolve(sourceRoot, "app", "App.tsx"), "utf8"),
    readFile(resolve(sourceRoot, "app", "AppShell.tsx"), "utf8"),
    readFile(resolve(sourceRoot, "stores", "navigation.ts"), "utf8"),
    readFile(resolve(sourceRoot, "index.css"), "utf8"),
  ]);
  // Whether Settings is open is navigation state (stores/navigation.ts),
  // and where focus returns as it closes is navigation's
  // (app/navigation.ts). That Settings opens over the page, in the overlay
  // layer with the page inert and still mounted, and that closing it by
  // Escape or Back returns focus where it was opened from, are
  // navigation-host's behaviour tests "Settings opens over the page and
  // keeps it mounted…" and "Back closes Settings and returns focus…".
  assert.doesNotMatch(app, /route === "settings" \?\s*\(/);
  assert.doesNotMatch(app, /settingsOpen \? "settings" : route/);
  assert.doesNotMatch(navigation, /export type ShellRoute\s*=[^;]*"settings"/);
  assert.match(
    shell,
    /className="titlebar-leading-actions"[\s\S]*?inert=\{overlay \? true : undefined\}/,
  );
  assert.match(
    shell,
    /className="titlebar-context"[\s\S]*?inert=\{overlay \? true : undefined\}/,
  );
  assert.match(
    shell,
    /className="titlebar-actions"[\s\S]*?inert=\{overlay \? true : undefined\}/,
  );
  assert.match(
    shell,
    /className="titlebar-actions"[\s\S]*?<\/div>\s*<WindowControls/,
  );
  for (const group of [
    "titlebar-leading-actions",
    "titlebar-context",
    "titlebar-actions",
  ]) {
    assert.match(
      shell,
      new RegExp(
        `className="${group}"[^>]*data-native-window-drag-exclude[\\s\\S]*?className="titlebar-inert-content"[\\s\\S]*?inert=\\{overlay \\? true : undefined\\}`,
      ),
    );
  }
  assert.match(css, /\.titlebar-inert-content\s*\{\s*display: contents;/);

  assert.match(
    shell,
    /className="app-columns"\s+inert=\{overlay \? true : undefined\}/,
  );
  assert.match(
    css,
    /\.app-overlay-layer\s*\{[\s\S]*inset: var\(--window-bar-height\) 0 0;/,
  );
  assert.match(
    css,
    /\.settings-header,\s*\.settings-layout\s*\{[\s\S]*width: 100%;/,
  );
  assert.match(
    css,
    /\.settings-page\s*\{[^}]*--settings-navigation-track: calc\(\s*var\(--left-column-width\) \+ var\(--docked-navigation-width\)\s*\);[^}]*background: var\(--ui-surface-panel-2\);/,
  );
  assert.doesNotMatch(
    css,
    /\.settings-(?:back-slot|nav)\s*\{[^}]*border-(?:right|inline-end):/,
  );
  assert.match(
    css,
    /\.settings-header::after\s*\{[^}]*border-top-left-radius: 12px;[^}]*background: var\(--ui-surface-panel\);/,
  );
  assert.match(
    css,
    /\.settings-content\s*\{[^}]*background: var\(--ui-surface-panel\);/,
  );
  assert.match(
    css,
    /\.settings-content\s*\{[^}]*border-bottom-left-radius: 12px;/,
  );
  assert.doesNotMatch(css, /\.settings-page::before/);
  assert.match(
    css,
    /\.settings-header\s*\{[^}]*grid-template-columns: var\(--settings-navigation-track\) minmax\(0, 1fr\);/,
  );
  assert.match(
    css,
    /\.settings-layout\s*\{[^}]*grid-template-columns: var\(--settings-navigation-track\) minmax\(0, 1fr\);/,
  );
  assert.match(
    css,
    /\.settings-nav a\s*\{[\s\S]*grid-template-columns: 22px minmax\(0, 1fr\);[\s\S]*min-height: 36px;/,
  );
  const settings = await readFile(
    resolve(sourceRoot, "app", "settings", "SettingsPage.tsx"),
    "utf8",
  );
  assert.match(settings, /role="dialog"/);
  assert.match(settings, /aria-modal="true"/);
  assert.match(
    settings,
    /className="settings-back-slot"[\s\S]*className="settings-back focus-ring"/,
  );
  assert.match(
    settings,
    /<Icon name="settings" \/>[\s\S]*<Icon name="account" \/>[\s\S]*<Icon name="model" \/>/,
  );
  assert.doesNotMatch(settings, /settings-workspaces|WorkspaceSettings/);
});

test("app columns use bounded proportional Flex without an overlay resizer", async () => {
  const shell = await readFile(
    resolve(sourceRoot, "app", "AppShell.tsx"),
    "utf8",
  );
  const css = await readFile(resolve(sourceRoot, "index.css"), "utf8");

  assert.match(
    css,
    /\.app-window\s*\{[^}]*grid-template-columns: minmax\(0, 1fr\);[^}]*\}/,
  );
  assert.match(
    css,
    /\.app-columns\s*\{[^}]*display: flex;[^}]*width: 100%;[^}]*min-width: 0;[^}]*overflow: hidden;/,
  );
  assert.doesNotMatch(css, /\.app-columns\s*\{[^}]*grid-template-columns:/);
  assert.match(
    css,
    /\.workspace-sidebar\s*\{[\s\S]*?flex: 0 0 var\(--left-column\);/,
  );
  assert.match(
    css,
    /data-right-panel-open="true"\]\[data-right-panel-docked="true"\][\s\S]*?\.task-panel\s*\{[\s\S]*?flex: 0 0 var\(--right-panel-width\);/,
  );
  assert.doesNotMatch(css, /--task-(?:stage|panel)-share/);
  assert.match(
    css,
    /\.workspace-sidebar,\s*\.task-panel\s*\{[\s\S]*?transition: flex-basis 170ms cubic-bezier\(0\.2, 0, 0, 1\);/,
  );
  assert.match(
    css,
    /data-resizing-left="true"[\s\S]*?data-resizing-right="true"[\s\S]*?\.task-panel\s*\{\s*transition: none;/,
  );
  assert.doesNotMatch(
    css,
    /data-right-panel-open="true"\]\[data-right-panel-docked="true"\]\s*\.task-panel\s*\{[^}]*max-width:/,
  );
  assert.match(
    css,
    /\.task-panel-resize-handle\s*\{[\s\S]*?position: relative;[\s\S]*?flex: 0 0 10px;[\s\S]*?margin-inline: -5px;/,
  );
  assert.doesNotMatch(
    css,
    /data-right-panel-docked="false"\] \.task-panel-resize-handle/,
  );
  assert.match(shell, /metawork\.panel\.task\.share/);
  assert.doesNotMatch(shell, /metawork\.panel\.task\.width/);
  assert.match(shell, /new ResizeObserver/);
  assert.match(shell, /ref=\{appElement\}[\s\S]*?className="app-window"/);
  assert.doesNotMatch(shell, /<div\s+ref=\{[^}]+\}\s+className="app-columns"/);
  assert.match(shell, /\{effectiveRightPanelOpen && rightPanelDocked && \(/);
});

test("Renderer draws declarative titlebar controls while Bridge and Host own native behavior", async () => {
  const shell = await readFile(
    resolve(sourceRoot, "app", "AppShell.tsx"),
    "utf8",
  );
  const rootFailure = await readFile(
    resolve(
      sourceRoot,
      "features",
      "connection",
      "ConnectionFailureScreen.tsx",
    ),
    "utf8",
  );
  const css = await readFile(resolve(sourceRoot, "index.css"), "utf8");
  const titlebar = await readFile(
    resolve(sourceRoot, "components", "ui", "WindowTitlebar.tsx"),
    "utf8",
  );
  const controls = await readFile(
    resolve(sourceRoot, "components", "ui", "WindowControls.tsx"),
    "utf8",
  );
  const chromeBridge = await readFile(
    resolve(sourceRoot, "services", "window-chrome.ts"),
    "utf8",
  );
  const manifest = await readFile(
    new URL("../app.zon", import.meta.url),
    "utf8",
  );

  assert.match(shell, /window-titlebar/);
  assert.match(shell, /titlebar-actions/);
  // The live region is the shell root's first child, outside the title bar
  // and the overlay's inert content, so it reads out with Settings open.
  assert.match(
    shell,
    /className="app-window"[\s\S]*?>\s*<span\s+className="sr-only"\s+role="status"\s+aria-live="polite"\s+aria-atomic="true"\s*>[\s\S]*?<\/span>\s*<\/span>\s*<WindowTitlebar/,
  );
  assert.match(shell, /WindowTitlebar/);
  assert.match(rootFailure, /connection-failure-toolbar/);
  assert.match(rootFailure, /WindowTitlebar/);
  assert.match(titlebar, /data-native-window-drag=""/);
  assert.match(titlebar, /ref=\{ref\}/);
  assert.match(shell, /<WindowTitlebar ref=\{bindWindowTitlebar\}/);
  assert.match(rootFailure, /<WindowTitlebar\s+ref=\{bindWindowTitlebar\}/);
  assert.doesNotMatch(titlebar, /createPortal|window-drag-region/);
  assert.doesNotMatch(titlebar, /onPointerDown|onDoubleClick|onContextMenu/);
  assert.doesNotMatch(
    `${shell}\n${rootFailure}`,
    /onPointerMove|setPointerCapture/,
  );
  assert.match(manifest, /\.titlebar = "hidden_inset_tall"/);
  assert.match(manifest, /\.window_drag_regions = true/);
  assert.match(controls, /data-native-window-drag-exclude=""/);
  assert.match(
    rootFailure,
    /className="connection-failure-toolbar-actions"[\s\S]*?data-native-window-drag-exclude=""/,
  );
  assert.doesNotMatch(css, /-webkit-app-region:/);
  assert.match(`${shell}\n${rootFailure}`, /WindowControls/);
  assert.doesNotMatch(`${shell}\n${rootFailure}`, /windowPlatform/);
  assert.match(controls, /data-metawork-window-control="minimize"/);
  assert.match(controls, /data-metawork-window-control="toggle_maximize"/);
  assert.match(controls, /data-metawork-window-control="close"/);
  assert.doesNotMatch(controls, /window\.zero|onClick|onPointer|onDoubleClick/);
  assert.doesNotMatch(css, /\[data-platform=/);
  assert.match(css, /\.window-controls/);
  assert.match(css, /--window-bar-height: 52px/);
  assert.doesNotMatch(
    css,
    /\.window-titlebar::before\s*\{[^}]*border-right:/,
    "the resting sidebar divider starts below the titlebar",
  );
  assert.match(
    css,
    /\.titlebar-leading-actions\s*\{[^}]*justify-self: start;/,
    "the leading controls leave the rest of their titlebar column draggable",
  );
  assert.match(
    css,
    /\.workspace-resize-handle\s*\{[^}]*top: 0;[^}]*bottom: 0;[^}]*width: 10px;/,
    "left resizing retains the full-height transparent pointer hit target",
  );
  assert.match(
    css,
    /\.workspace-resize-handle::after\s*\{[^}]*height: 24px;[^}]*background: transparent;/,
    "resize feedback uses a short marker, without a full-height colored line",
  );
  assert.match(
    css,
    /\.workspace-resize-handle:focus-visible::after\s*\{[^}]*background: var\(--ui-content-muted\);/,
    "keyboard resizing retains a visible neutral focus marker",
  );
  assert.doesNotMatch(
    chromeBridge,
    /(?:document|window)\.addEventListener\("(?:pointerdown|mousedown|click|blur)"/,
  );
  assert.match(chromeBridge, /commands\.windowChromeConnect/);
  assert.match(chromeBridge, /commands\.windowChromeRefresh/);
  assert.doesNotMatch(
    chromeBridge,
    /windowChromeGesture|mousedown|pointerdown/,
  );
  assert.match(chromeBridge, /commands\.windowChromeControl/);
  assert.match(chromeBridge, /commands\.windowChromeDisconnect/);
  assert.match(chromeBridge, /decodeWindowChromeEnvironment/);
  assert.doesNotMatch(
    chromeBridge,
    /MutationObserver|ResizeObserver|getBoundingClientRect|windowChromeSync|ChromeRegion/,
  );
  assert.match(chromeBridge, /bridge\.on\("resize", scheduleRefresh\)/);
  assert.match(
    chromeBridge,
    /window\.addEventListener\("focus", scheduleRefresh\)/,
  );
  assert.match(chromeBridge, /event\.composedPath\(\)/);
  assert.match(chromeBridge, /refreshInFlight/);
  assert.match(chromeBridge, /stateEpoch === requestEpoch/);
  assert.match(chromeBridge, /value\.generation === requestGeneration/);
  assert.match(chromeBridge, /assertWindowChromeHandled/);
  assert.match(
    chromeBridge,
    /if \(disposed\) \{\s*void disconnect\(value\.generation\)/,
  );
  assert.doesNotMatch(chromeBridge, /window\.addEventListener\("resize"/);
  assert.doesNotMatch(css, /\.window-drag-region/);
  assert.match(
    css,
    /top: calc\(var\(--window-bar-height\) \+ env\(safe-area-inset-top, 0px\)\)/,
  );
  assert.doesNotMatch(css, /top: calc\(48px \+ env\(safe-area-inset-top/);
  assert.doesNotMatch(
    `${shell}\n${rootFailure}`,
    /app-titlebar|account-gate-titlebar|connection-failure-titlebar/,
  );
});

test("timed-out mutations resync from Host state without automatic replay", async () => {
  const client = await readFile(
    resolve(sourceRoot, "services", "client.ts"),
    "utf8",
  );

  assert.match(client, /Promise\.race\(\[pending, timeout\]\)/);
  assert.match(client, /BridgeCommandTimeoutError/);
  assert.doesNotMatch(client, /catch[^{]*\{[^}]*this\.invoke/s);
  // The Task commands' answers lost to a timeout read the Host's view and
  // are not sent again: behavior tests in task-list-host (a deletion, a
  // restore) and task-archive-visibility (rename, archive, a project move,
  // a pin) replace the App source match that stood here.
  // A cancellation keeps a slot of its own: account-host.test.mjs, "a
  // cancellation is sent while an operation is in flight, one at a time".
});

test("product CSS never overrides foundation popup geometry", async () => {
  const css = await readFile(resolve(sourceRoot, "index.css"), "utf8");
  // Popup resting geometry belongs to the ui presets (Dialog/Drawer). Product
  // stylesheets adapt through className utilities so tailwind-merge resolves
  // conflicts; custom-class geometry overrides depend on which CSS properties
  // the default utilities compile to, which is a library-internal detail.
  assert.doesNotMatch(
    css,
    /\.skill-drawer \{|\.mcp-drawer \{|\.scheduled-editor \{|\.search-dialog \{/,
  );
  assert.doesNotMatch(css, /translate: none/);
  assert.doesNotMatch(css, /(?<!text-)transform: none/);
});

test("feedback has no way back into the title bar", async () => {
  const [shell, feedback] = await Promise.all([
    readFile(resolve(sourceRoot, "app", "AppShell.tsx"), "utf8"),
    readFile(resolve(sourceRoot, "stores", "feedback-state.ts"), "utf8"),
  ]);
  // Feedback is said where it belongs: by the input, by the control that
  // asked, or where a result lands. The store selects nothing for the bar.
  assert.doesNotMatch(
    feedback,
    /export function (selectCommandBarFeedback|statusVisibleInCommandBar)\b/,
  );
  assert.doesNotMatch(feedback, /\blocal\?: boolean/);
  // The shell takes no feedback to show and draws no popover for it.
  assert.doesNotMatch(shell, /attention(Notice|Content|Busy|Announcement)/);
  assert.doesNotMatch(shell, /<details\b|(?:commandbar|titlebar)-alert/);
});

test("overlay popups stay mounted while their root can animate closed", async () => {
  // Conditionally rendering a Base UI Popup inside its Portal removes the
  // element in the same commit that flips open to false. Base UI's exit
  // detection (useAnimationsFinished) bails out on a null element, the portal
  // subtree never unmounts, and the faded backdrop stays behind as an
  // invisible click shield. Condition the popup content, never the popup.
  const roots = ["features", "app", "components"];
  for (const root of roots) {
    const entries = await readdir(resolve(sourceRoot, root), {
      recursive: true,
    });
    for (const entry of entries) {
      if (!entry.endsWith(".tsx")) continue;
      const source = await readFile(resolve(sourceRoot, root, entry), "utf8");
      assert.doesNotMatch(
        source,
        /&&\s*\(\s*<[A-Z][A-Za-z]*\.(Popup|Backdrop)\b/,
        `${root}/${entry}: render the popup unconditionally and gate its content instead`,
      );
      assert.doesNotMatch(
        source,
        /\?\s*\(\s*<[A-Z][A-Za-z]*\.Popup\b[\s\S]{0,400}?:\s*null/,
        `${root}/${entry}: render the popup unconditionally and gate its content instead`,
      );
    }
  }
});

test("the Renderer keeps the retired Workbench names of the whole App out", async () => {
  assert.equal(existsSync(resolve(sourceRoot, "workbench")), false);
  const retired =
    /\bWorkbench(?:Snapshot|Connection\w*|State|Action|ScopeSupersededError)\b|\b(?:decode|fetch)WorkbenchSnapshot\b|\bonWorkbenchRevision\b|\bworkbenchReducer\b|\binitialWorkbenchState\b|\bdispatchWorkbench\b|\bsearchWorkbench\b|\bopenWorkbenchPage\b|\bworkbenchMutationDisabled\b|metawork\.workbench\.|metawork:workbench-changed|\bdesktopWorkbenchWidth\b|\bresolveWorkbenchColumns\b|\bwideWorkbench\b|\bworkbenchElement\b|workbench-commandbar|--workbench-content-surface/;
  for (const file of [
    ...(await sourceFiles(sourceRoot)),
    resolve(sourceRoot, "index.css"),
  ])
    assert.doesNotMatch(
      await readFile(file, "utf8"),
      retired,
      relative(sourceRoot, file),
    );
});

/**
 * Transition T6 (frontend/src/app/legacy-preferences-import.ts): only its
 * module names the localStorage keys of the settings the Host now keeps, and
 * only the settings hook imports it.
 */
const legacyPreferenceModule = "app/legacy-preferences-import.ts";
const legacyPreferenceImporters = ["app/host-settings.ts"];
const legacyPreferenceKeys = [
  "metawork.locale",
  "metawork.feedback.automatic-error-reports",
  "metawork.model-setup-handled",
];

function legacyPreferenceViolations(path, source) {
  const violations = [];
  if (path !== legacyPreferenceModule)
    for (const key of legacyPreferenceKeys)
      if (new RegExp(`["'\`]${key.replaceAll(".", "\\.")}["'\`]`).test(source))
        violations.push(`${path} names ${key}`);
  if (
    !legacyPreferenceImporters.includes(path) &&
    [...relativeImports(source)].some((target) =>
      target.endsWith("legacy-preferences-import.ts"),
    )
  )
    violations.push(`${path} imports ${legacyPreferenceModule}`);
  return violations;
}

test("transition T6 keeps the old preference keys and their import in one module", async () => {
  const files = await sourceFiles(sourceRoot);
  for (const file of files) {
    const path = relative(sourceRoot, file).split(sep).join("/");
    assert.deepEqual(
      legacyPreferenceViolations(path, await readFile(file, "utf8")),
      [],
    );
  }
  assert.ok(
    files.some(
      (file) =>
        relative(sourceRoot, file).split(sep).join("/") ===
        legacyPreferenceModule,
    ),
    `${legacyPreferenceModule} is registered but missing`,
  );
  for (const [path, source] of [
    ["i18n/provider.tsx", 'const storageKey = "metawork.locale";'],
    [
      "features/feedback/FeedbackReports.tsx",
      "readLocalPreference('metawork.feedback.automatic-error-reports')",
    ],
    ["app/App.tsx", "const key = `metawork.model-setup-handled`;"],
    [
      "app/App.tsx",
      'import { importLegacyPreferences } from "./legacy-preferences-import.ts";',
    ],
  ])
    assert.notDeepEqual(
      legacyPreferenceViolations(path, source),
      [],
      `the T6 rule must reject ${source} in ${path}`,
    );
  // The first-paint hint is a different key, and the owning module may name the old ones.
  assert.deepEqual(
    legacyPreferenceViolations(
      "i18n/provider.tsx",
      'const hintKey = "metawork.locale-hint";',
    ),
    [],
  );
  assert.deepEqual(
    legacyPreferenceViolations(
      legacyPreferenceModule,
      'displayLanguage: "metawork.locale",',
    ),
    [],
  );
});

// Transition T4: the import of old credentials is one feature, used only
// by the App composition, and only it calls its Bridge command.
const legacyImportFeature = "features/legacy-import/";
const legacyImportUsers = ["app/App.tsx"];

function legacyImportViolations(path, source) {
  const violations = [];
  if (
    !path.startsWith(legacyImportFeature) &&
    !legacyImportUsers.includes(path) &&
    [...relativeImports(source)].some(
      (target) =>
        target.includes("features/legacy-import/") ||
        target.includes("../legacy-import/"),
    )
  )
    violations.push(`${path} imports ${legacyImportFeature}`);
  if (
    !path.startsWith(legacyImportFeature) &&
    path !== "services/client.ts" &&
    /\.legacyCredentials\(/u.test(source)
  )
    violations.push(`${path} calls the T4 command`);
  if (
    path !== "contracts/commands.ts" &&
    path !== "services/client.ts" &&
    /identityLegacyCredentials|metawork\.identity\.legacyCredentials/u.test(
      source,
    )
  )
    violations.push(`${path} names the T4 command`);
  return violations;
}

test("transition T4 keeps the import of old credentials in one feature that only the App uses", async () => {
  const files = await sourceFiles(sourceRoot);
  for (const file of files) {
    const path = relative(sourceRoot, file).split(sep).join("/");
    assert.deepEqual(
      legacyImportViolations(path, await readFile(file, "utf8")),
      [],
    );
  }
  const app = await readFile(resolve(sourceRoot, "app/App.tsx"), "utf8");
  assert.equal(
    [...relativeImports(app)].filter((target) =>
      target.includes("features/legacy-import/"),
    ).length,
    1,
  );
  for (const [path, source] of [
    [
      "app/settings/SettingsPage.tsx",
      'import { LegacyImportSettingsRow } from "../../features/legacy-import/LegacyImport.tsx";',
    ],
    [
      "app/AppShell.tsx",
      'import { LegacyImportNotice } from "../features/legacy-import/LegacyImport.tsx";',
    ],
    [
      "features/models/ModelSetup.tsx",
      'void client.legacyCredentials("request");',
    ],
    ["contracts/drafts.ts", "commands.identityLegacyCredentials"],
  ])
    assert.notDeepEqual(
      legacyImportViolations(path, source),
      [],
      `the T4 rule must reject ${source} in ${path}`,
    );
  for (const [path, source] of [
    [
      "app/App.tsx",
      'import { useLegacyImport } from "../features/legacy-import/LegacyImport.tsx";',
    ],
    [
      "features/legacy-import/LegacyImport.tsx",
      'void client.legacyCredentials("describe");',
    ],
  ])
    assert.deepEqual(
      legacyImportViolations(path, source),
      [],
      `the T4 rule must accept ${source} in ${path}`,
    );
});

const legacyHandoffModule = "app/legacy-handoff-drafts-import.ts";
const legacyHandoffImporters = ["app/host-drafts.ts"];
const legacyHandoffPrefixes = [
  "metawork.handoff.v1.",
  "metawork.new-task-project-draft.v1.",
  "metawork.task-draft.",
];

function legacyHandoffViolations(path, source) {
  const violations = [];
  if (path !== legacyHandoffModule)
    for (const prefix of legacyHandoffPrefixes)
      if (source.includes(prefix)) violations.push(`${path} names ${prefix}`);
  if (
    !legacyHandoffImporters.includes(path) &&
    [...relativeImports(source)].some((target) =>
      target.endsWith("legacy-handoff-drafts-import.ts"),
    )
  )
    violations.push(`${path} imports ${legacyHandoffModule}`);
  return violations;
}

test("the handoff drafts import keeps the old draft keys and its call in one module", async () => {
  const files = await sourceFiles(sourceRoot);
  for (const file of files) {
    const path = relative(sourceRoot, file).split(sep).join("/");
    assert.deepEqual(
      legacyHandoffViolations(path, await readFile(file, "utf8")),
      [],
    );
  }
  assert.ok(
    files.some(
      (file) =>
        relative(sourceRoot, file).split(sep).join("/") === legacyHandoffModule,
    ),
    `${legacyHandoffModule} is registered but missing`,
  );
  for (const [path, source] of [
    ["stores/handoff-drafts.ts", 'const prefix = "metawork.handoff.v1.";'],
    [
      "features/composer/drafts.ts",
      'const newTaskPrefix = "metawork.new-task-project-draft.v1.";',
    ],
    [
      "features/composer/drafts.ts",
      'const legacyTaskPrefix = "metawork.task-draft.";',
    ],
    [
      "app/App.tsx",
      'import { importLegacyHandoffDrafts } from "./legacy-handoff-drafts-import.ts";',
    ],
  ])
    assert.notDeepEqual(
      legacyHandoffViolations(path, source),
      [],
      `the handoff import rule must reject ${source} in ${path}`,
    );
  assert.deepEqual(
    legacyHandoffViolations(
      legacyHandoffModule,
      'const recordPrefix = "metawork.handoff.v1.";',
    ),
    [],
  );
});
