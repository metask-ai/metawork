// The Renderer's dependency direction, as one table and one pure check.
//
// `checkBoundaries` takes every file of frontend/src (path relative to it,
// with "/" separators, mapped to its source) and returns the violations. The
// real tree and the synthetic violation samples in
// scripts/frontend-boundaries.test.mjs go through the same function.
//
// Layer names are the directory names, whose owners
// docs/project-structure.md §2 defines. A rename that forgets this table
// fails R1 on every file it moved, instead of the rules going quiet.
// services/react/ is a layer of its own: the only part of services/ that may
// use React. stores/react/ is the same for stores/: the React binding of the
// stores, so that stores/ itself stays React-free (R6).
import { posix } from "node:path";
import ts from "typescript";

/**
 * R1: the entries frontend/src may hold at its top level. Anything else, and
 * any import into a layer this table does not know, is a violation.
 */
export const registeredDirectories = [
  "app",
  "components",
  "contracts",
  "features",
  "i18n",
  "platform",
  "services",
  "stores",
  "styles",
];
export const registeredRootFiles = ["main.tsx", "bootstrap.ts", "index.css"];
// Plus any root `*.d.ts` (ambient declarations).

/**
 * R11: services/ carries the Host/SDK channel — the only adapter of
 * window.zero — and nothing else: no business orchestration, theme,
 * localization, local capability or global state. Its top-level entries are
 * registered here with the channel each one serves; a new entry names its
 * channel in this list, where review sees it.
 */
export const registeredServiceEntries = {
  "client.ts":
    "every Host command and event: transport, timeouts and connection-level state",
  "command-timeout.ts":
    "the error a Host command raises when the client stops waiting for it, which features tell apart without the client",
  "requests/":
    "the typed requests of one Host namespace each, split out of client.ts",
  "react/":
    "the React binding of that channel: HostProvider, which holds the client and its connection, and the session hooks (a layer row of its own)",
  "connection.ts":
    "revision and Host signal events, and the scoped snapshot reads they trigger",
  "snapshot/":
    "snapshot and snapshot chunk reads, and the view cache they fill",
  "file-preview.ts": "file, media and thumbnail preview transfer",
  "preview-image-pool.ts":
    "decode admission for preview bytes received over that transfer",
  "preview-slots.ts":
    "the bounded queue for preview preparation, receipt and decode",
  "attachment-receive.ts": "attachment add: staged chunks and their cleanup",
  "window-chrome.ts": "window chrome connect, refresh, control and disconnect",
  "renderer-errors.ts": "Renderer error reports",
};

const any = "any";

/**
 * Layer → the layers it may import. `values` may be imported in any way;
 * `types` only through type-only imports (`import type`, `export type`, every
 * specifier marked `type`, or an `import("…")` type). "feature" means the
 * importing feature's own directory. `react: false` forbids importing React
 * (R6); `tsx: false` forbids .tsx files, whose JSX imports React implicitly.
 */
export const layers = {
  // main.tsx, bootstrap.ts and root declarations compose the whole Renderer.
  entry: { values: any },
  app: { values: any },
  features: {
    values: [
      "feature",
      "stores",
      "contracts",
      "services",
      "services/react",
      "stores/react",
      "components",
      "i18n",
      "platform",
    ],
  },
  // stores/ may name a message by its catalog type: feedback records which
  // message to show. The catalog itself, a value, stays out.
  stores: {
    values: ["stores", "contracts"],
    types: ["i18n"],
    react: false,
    tsx: false,
  },
  // The React binding of the stores: reading a store, and the Contexts of
  // what the app layer implements for features (navigation). No views.
  "stores/react": {
    values: ["stores/react", "stores", "contracts"],
    tsx: false,
  },
  contracts: {
    values: ["contracts"],
    types: ["platform"],
    react: false,
    tsx: false,
  },
  services: {
    values: ["services", "contracts"],
    types: ["platform"],
    react: false,
    tsx: false,
  },
  // The React binding of the Host session, over the rest of services/.
  "services/react": { values: ["services/react", "services", "contracts"] },
  // components/ (with ai/ and ui/) may take contract types only, the way
  // Cherry Studio lets its renderer take only types from its contracts.
  components: {
    values: ["components", "i18n", "platform"],
    types: ["contracts"],
  },
  i18n: { values: ["i18n", "platform"], types: ["contracts"] },
  platform: { values: ["platform"] },
  styles: { values: ["styles"] },
};

/** Composition: what lower layers and side branches must never reach. */
const composition = new Set(["entry", "app", "features"]);

/** R9: the only layer that may touch the raw Host channel. */
const rawChannelLayers = new Set(["services"]);

/**
 * R12: the Native SDK package, which types window.zero and its payloads.
 * Only services/ imports it, type-only imports included, so the SDK's types
 * stay behind the one channel adapter. The root declaration file that brings
 * window.zero's global type into the program is the one exception.
 */
const nativeSdkPackage = "@native-sdk/cli";
export const nativeSdkImportExceptions = ["native-sdk.d.ts"];

/**
 * R13: the component that draws Office documents. One module names it, types
 * included, so that another can take its place there alone.
 */
const officeComponentPackage = "@silurus/ooxml";
export const officeComponentModule = "features/task-panel/office-document.ts";

/**
 * R7: the Host access points. Getting the client, whether through
 * `useHostClient` or by importing services/client.ts for a value, is for a
 * feature's hooks (`features/<x>/hooks.ts` or `features/<x>/hooks/`) and
 * app/provider.tsx. services/ itself is the implementation. The app/ files
 * R10 lists are registered Host access points too: App.tsx for the shell's
 * own (native events, notification text, external links, the file menu),
 * and the provider-level resources; R10 caps the client members each names.
 * The connection handle, `useHostConnection`, installs the snapshot
 * acceptance hub and sets the view scope, and `HostProvider` makes the
 * connection and takes the feedback port: only app/ takes them.
 * services/react/runtime.ts holds what useHostCommand and useHostRead need
 * beyond the session (the generation now, the pending registry, the port):
 * nothing outside services/react takes it, types included, so those are
 * reached only through the hooks that pair them.
 */
const hostClientModule = "services/client.ts";
const hostBindingModule = "services/react/host.tsx";
const hostRuntimeModule = "services/react/runtime.ts";
const hostClientHook = "useHostClient";
const hostConnectionNames = ["useHostConnection", "HostProvider"];
function isHostAccessPoint(path) {
  return (
    path === "app/provider.tsx" ||
    /^features\/[^/]+\/(?:hooks\.ts|hooks\/.+)$/.test(path)
  );
}
/**
 * Files outside the access points that still import services/client.ts for a
 * value, each with the PR that removes it. The real tree must still need each
 * entry.
 */
export const hostAccessExceptions = {};

/**
 * R8: a store's write side, `stores/<name>-writer.ts`, which holds the store
 * and is the only module that can change it. Only app/ imports it, types
 * included. The one exception is the store's own read module,
 * `stores/<name>.ts`, and it takes the read side alone: the binding
 * `<name>Source` (camel case), by name. Anything else it takes from the
 * writer, a namespace or `export *` included, could hand the writes on.
 */
const storeWriter = /^stores\/([^/]+)-writer\.ts$/;
function storeSource(name) {
  return `${name.replace(/-(\w)/g, (_, letter) => letter.toUpperCase())}Source`;
}
/**
 * R8, the providers of what the app layer implements for features: a
 * feature that rendered one could reroute the features below it, so only
 * app/ takes them.
 */
export const storeProviders = {
  "stores/react/navigation.ts": "NavigationProvider",
};

/**
 * R10: the most distinct `client.<member>` an app/ file may name, each cap
 * what the file names now. An app/ file not listed may name none, so a
 * feature's requests cannot land in app/: they belong in the feature's
 * hooks (R7). The two legacy imports are registered transition code and
 * leave the table with their files (docs/transition-compatibility.md).
 * Counted on the syntax tree: member accesses whose object is `client` (or
 * `….client`).
 */
export const clientMemberCaps = {
  "app/App.tsx": 6,
  "app/host-settings.ts": 2,
  "app/legacy-handoff-drafts-import.ts": 2,
  "app/legacy-preferences-import.ts": 1,
};

const codeExtension = /\.(?:[cm]?[jt]s|[jt]sx)$/;

function isRegisteredEntry(path) {
  const parts = path.split("/");
  if (parts.length > 1) return registeredDirectories.includes(parts[0]);
  return registeredRootFiles.includes(path) || path.endsWith(".d.ts");
}

/** The layer of a code file under frontend/src, or null when unregistered. */
export function layerOf(path) {
  if (!isRegisteredEntry(path)) return null;
  const parts = path.split("/");
  if (parts.length === 1)
    return codeExtension.test(path) ? { layer: "entry" } : null;
  if (parts[0] === "features") return { layer: "features", feature: parts[1] };
  if (
    (parts[0] === "services" || parts[0] === "stores") &&
    parts[1] === "react" &&
    parts.length > 2
  )
    return { layer: `${parts[0]}/react` };
  return { layer: parts[0] };
}

function isTypeOnlyImport(node) {
  const clause = node.importClause;
  if (!clause) return false; // import "x" runs the module.
  if (clause.isTypeOnly) return true;
  if (clause.name) return false;
  const bindings = clause.namedBindings;
  return (
    bindings !== undefined &&
    ts.isNamedImports(bindings) &&
    bindings.elements.length > 0 &&
    bindings.elements.every((element) => element.isTypeOnly)
  );
}

function isTypeOnlyExport(node) {
  if (node.isTypeOnly) return true;
  const clause = node.exportClause;
  return (
    clause !== undefined &&
    ts.isNamedExports(clause) &&
    clause.elements.length > 0 &&
    clause.elements.every((element) => element.isTypeOnly)
  );
}

/**
 * The names an import declaration binds, "*" for a namespace; with
 * `types` false, only those bound as values.
 */
function importedNames(node, types) {
  const clause = node.importClause;
  if (!clause || (clause.isTypeOnly && !types)) return [];
  const names = clause.name ? ["default"] : [];
  const bindings = clause.namedBindings;
  if (bindings && ts.isNamespaceImport(bindings)) names.push("*");
  else if (bindings)
    for (const element of bindings.elements)
      if (types || !element.isTypeOnly)
        names.push((element.propertyName ?? element.name).text);
  return names;
}

/**
 * The names an export declaration passes on, "*" for all; with `types`
 * false, only those passed on as values.
 */
function exportedNames(node, types) {
  if (node.isTypeOnly && !types) return [];
  const clause = node.exportClause;
  if (!clause || ts.isNamespaceExport(clause)) return ["*"];
  return clause.elements
    .filter((element) => types || !element.isTypeOnly)
    .map((element) => (element.propertyName ?? element.name).text);
}

/**
 * Every module reference of one file: import and export declarations,
 * `import x = require(…)`, `import(…)` calls and `import("…")` types.
 * Comments and strings are not references. `specifier` is null for an
 * `import()` whose target is not a literal. `names` lists what the
 * reference binds, types included, and `values` what it binds as values;
 * "*" means the whole module.
 */
export function moduleReferences(path, source) {
  const file = ts.createSourceFile(
    path,
    source,
    ts.ScriptTarget.Latest,
    true,
    path.endsWith(".tsx") ? ts.ScriptKind.TSX : ts.ScriptKind.TS,
  );
  const references = [];
  const visit = (node) => {
    if (ts.isImportDeclaration(node))
      references.push({
        specifier: node.moduleSpecifier.text,
        typeOnly: isTypeOnlyImport(node),
        names: importedNames(node, true),
        values: importedNames(node, false),
      });
    else if (ts.isExportDeclaration(node) && node.moduleSpecifier)
      references.push({
        specifier: node.moduleSpecifier.text,
        typeOnly: isTypeOnlyExport(node),
        names: exportedNames(node, true),
        values: exportedNames(node, false),
      });
    else if (
      ts.isImportEqualsDeclaration(node) &&
      ts.isExternalModuleReference(node.moduleReference)
    )
      references.push({
        specifier: node.moduleReference.expression.text,
        typeOnly: node.isTypeOnly,
        names: ["*"],
        values: node.isTypeOnly ? [] : ["*"],
      });
    else if (
      ts.isCallExpression(node) &&
      node.expression.kind === ts.SyntaxKind.ImportKeyword
    ) {
      const [argument] = node.arguments;
      references.push({
        specifier:
          argument && ts.isStringLiteralLike(argument) ? argument.text : null,
        typeOnly: false,
        names: ["*"],
        values: ["*"],
      });
    } else if (
      ts.isImportTypeNode(node) &&
      ts.isLiteralTypeNode(node.argument) &&
      ts.isStringLiteral(node.argument.literal)
    )
      references.push({
        specifier: node.argument.literal.text,
        typeOnly: true,
        names: ["*"],
        values: [],
      });
    ts.forEachChild(node, visit);
  };
  visit(file);
  return { file, references };
}

function clientMembers(file) {
  const members = new Set();
  const visit = (node) => {
    if (ts.isPropertyAccessExpression(node)) {
      const object = node.expression;
      if (
        (ts.isIdentifier(object) && object.text === "client") ||
        (ts.isPropertyAccessExpression(object) && object.name.text === "client")
      )
        members.add(node.name.text);
    }
    ts.forEachChild(node, visit);
  };
  visit(file);
  return members;
}

/** R10's count: distinct `client.<member>` names in each app/ code file. */
export function clientMemberCounts(files) {
  const counts = new Map();
  for (const [path, source] of files)
    if (path.startsWith("app/") && codeExtension.test(path))
      counts.set(path, clientMembers(moduleReferences(path, source).file).size);
  return counts;
}

/** The top-level entry of services/ a path belongs to, as R11 registers it. */
function serviceEntry(path) {
  const parts = path.split("/");
  return parts.length > 2 ? `${parts[1]}/` : parts[1];
}

function isReact(specifier) {
  return /^react(?:-dom)?(?:\/|$)/.test(specifier);
}

function isNativeSdk(specifier) {
  return (
    specifier === nativeSdkPackage ||
    specifier.startsWith(`${nativeSdkPackage}/`)
  );
}

/** Whether a reference to `target` reaches the Host connection (R7). */
function reachesHostConnection(target, values) {
  if (!target.startsWith("services/react/")) return false;
  return (
    hostConnectionNames.some((name) => values.includes(name)) ||
    (target === hostBindingModule && values.includes("*"))
  );
}

/** Whether a reference to `target` reaches a store provider (R8). */
function reachesStoreProvider(target, values) {
  const provider = storeProviders[target];
  return (
    provider !== undefined &&
    (values.includes(provider) || values.includes("*"))
  );
}

/** Whether a store's read module takes only its read side (R8). */
function takesReadSideOnly(name, names) {
  return names.length > 0 && names.every((each) => each === storeSource(name));
}

/** Whether a reference to `target` reaches the Host client (R7). */
function reachesHostClient(target, typeOnly, values) {
  if (target === hostClientModule) return !typeOnly;
  if (!target.startsWith("services/react/")) return false;
  return (
    values.includes(hostClientHook) ||
    (target === hostBindingModule && values.includes("*"))
  );
}

/** The rule a disallowed import breaks, by the layers it crosses. */
function directionRule(from, to) {
  if (from.layer === "features" && to.layer === "features") return "R3";
  if (from.layer === "features" && composition.has(to.layer)) return "R2";
  if (!composition.has(from.layer) && composition.has(to.layer)) return "R4";
  return "R5";
}

function allows(from, to, typeOnly) {
  const rule = layers[from.layer];
  if (rule.values === any) return true;
  const name =
    to.layer === "features" && to.feature === from.feature
      ? "feature"
      : to.layer;
  return (
    rule.values.includes(name) ||
    (typeOnly && (rule.types ?? []).includes(name))
  );
}

/**
 * @param {Map<string, string>} files every file under frontend/src, by path
 *   relative to it with "/" separators. Only .ts/.tsx contents are read; any
 *   other file only counts as a top-level entry (R1).
 * @param {{
 *   clientMemberCaps?: Record<string, number>,
 *   hostAccessExceptions?: Record<string, string>,
 * }} [options]
 * @returns {{ rule: string, file: string, target: string | null, message: string }[]}
 */
export function checkBoundaries(files, options = {}) {
  const caps = options.clientMemberCaps ?? clientMemberCaps;
  const accessExceptions = options.hostAccessExceptions ?? hostAccessExceptions;
  const violations = [];
  const report = (rule, file, target, message) =>
    violations.push({ rule, file, target, message });

  for (const [path, source] of files) {
    if (!isRegisteredEntry(path)) {
      report(
        "R1",
        path,
        null,
        `${path.split("/")[0]} is not a registered entry of frontend/src`,
      );
      continue;
    }
    if (path.startsWith("services/")) {
      const entry = serviceEntry(path);
      if (!Object.hasOwn(registeredServiceEntries, entry))
        report(
          "R11",
          path,
          null,
          `services/${entry} is not a registered entry: services/ carries only the Host/SDK channel`,
        );
    }
    if (!codeExtension.test(path)) continue;
    const from = layerOf(path);
    const rule = layers[from.layer];

    if (rule.tsx === false && path.endsWith(".tsx"))
      report("R6", path, null, `${from.layer} holds no React views`);
    // Text, not syntax: a comment naming it is flagged too, as before.
    if (!rawChannelLayers.has(from.layer) && source.includes("window.zero"))
      report(
        "R9",
        path,
        "window.zero",
        "only services/ touches the raw Host channel",
      );

    // R7 sorts out the layers that may reach services/ at all; R5 keeps the
    // rest away. The app/ files R10 caps are registered access points, which
    // it holds to their caps.
    const hostAccessChecked =
      composition.has(from.layer) &&
      !isHostAccessPoint(path) &&
      !Object.hasOwn(accessExceptions, path) &&
      !(from.layer === "app" && Object.hasOwn(caps, path));

    const { file, references } = moduleReferences(path, source);
    for (const { specifier, typeOnly, names, values } of references) {
      if (specifier === null) {
        report(
          "R1",
          path,
          null,
          "an import() without a literal target cannot be placed in a layer",
        );
        continue;
      }
      if (!specifier.startsWith(".")) {
        if (rule.react === false && isReact(specifier))
          report("R6", path, specifier, `${from.layer} must stay React-free`);
        if (
          isNativeSdk(specifier) &&
          from.layer !== "services" &&
          !nativeSdkImportExceptions.includes(path)
        )
          report(
            "R12",
            path,
            specifier,
            `only services/ imports ${nativeSdkPackage}, types included`,
          );
        if (
          (specifier === officeComponentPackage ||
            specifier.startsWith(`${officeComponentPackage}/`)) &&
          path !== officeComponentModule
        )
          report(
            "R13",
            path,
            specifier,
            `only ${officeComponentModule} imports ${officeComponentPackage}, types included`,
          );
        continue;
      }
      const target = posix.normalize(
        posix.join(posix.dirname(path), specifier.replace(/[?#].*$/, "")),
      );
      // Assets outside frontend/src, stylesheets and images have no layer.
      if (target.startsWith("../")) continue;
      if (posix.extname(target) !== "" && !codeExtension.test(target)) continue;
      const to = layerOf(target);
      if (to === null) {
        report(
          "R1",
          path,
          target,
          `imports ${target}, which is in no registered layer`,
        );
        continue;
      }
      if (!allows(from, to, typeOnly))
        report(
          directionRule(from, to),
          path,
          target,
          `${from.layer} may not ${typeOnly ? "type-import" : "import"} ${to.layer}`,
        );
      const takesConnection =
        composition.has(from.layer) &&
        from.layer !== "app" &&
        reachesHostConnection(target, values);
      const takesRuntime =
        composition.has(from.layer) && target === hostRuntimeModule;
      if (
        takesRuntime ||
        takesConnection ||
        (hostAccessChecked && reachesHostClient(target, typeOnly, values))
      )
        report(
          "R7",
          path,
          target,
          takesRuntime
            ? "the Host runtime stays inside services/react"
            : takesConnection
              ? "only app/ holds the Host connection"
              : "only a feature's hooks and app/provider.tsx get the Host client",
        );
      const writer = storeWriter.exec(target);
      if (
        writer &&
        from.layer !== "app" &&
        !(
          path === `stores/${writer[1]}.ts` &&
          takesReadSideOnly(writer[1], names)
        )
      )
        report("R8", path, target, "only app/ writes a store");
      if (from.layer !== "app" && reachesStoreProvider(target, values))
        report(
          "R8",
          path,
          target,
          "only app/ provides what it implements for features",
        );
    }

    if (from.layer === "app") {
      const members = clientMembers(file);
      const cap = caps[path] ?? 0;
      if (members.size > cap)
        report(
          "R10",
          path,
          null,
          `names ${members.size} distinct client members; R10 allows ${cap}`,
        );
    }
  }
  return violations;
}
