// The Renderer's dependency direction, as one table and one pure check.
//
// `checkBoundaries` takes every file of frontend/src (path relative to it,
// with "/" separators, mapped to its source) and returns the violations. The
// real tree and the synthetic violation samples in
// scripts/frontend-boundaries.test.mjs go through the same function.
//
// Layer names are today's directory names. The approved plan
// (docs/plans/frontend-architecture.md §9) renames them in one mechanical PR:
// app-state/ → stores/, the contract files of bridge/ → contracts/, the rest
// of bridge/ → services/. That PR edits this table. A rename that forgets
// it fails R1 on every file it moved, instead of the rules going quiet.
import { posix } from "node:path";
import ts from "typescript";

/**
 * R1: the entries frontend/src may hold at its top level. Anything else, and
 * any import into a layer this table does not know, is a violation.
 */
export const registeredDirectories = [
  "app",
  "app-state",
  "bridge",
  "components",
  "features",
  "i18n",
  "platform",
  "styles",
];
export const registeredRootFiles = ["main.tsx", "bootstrap.ts", "index.css"];
// Plus any root `*.d.ts` (ambient declarations).

/**
 * The contract files: pure data and pure functions — wire types, decoding,
 * the generated wire format, command and event names, error classes. They
 * live in bridge/ today and form their own layer under it.
 */
export const contractFiles = [
  "contracts.ts",
  "decode-contracts.ts",
  "generated-wire.ts",
  "wire-codec.ts",
  "commands.ts",
  "drafts.ts",
  "feedback.ts",
  "settings.ts",
  "contract-error.ts",
  "metawork-error.ts",
].map((name) => `bridge/${name}`);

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
      "app-state",
      "contracts",
      "bridge",
      "components",
      "i18n",
      "platform",
    ],
  },
  "app-state": {
    values: ["app-state", "contracts"],
    react: false,
    tsx: false,
  },
  contracts: {
    values: ["contracts"],
    types: ["platform"],
    react: false,
    tsx: false,
  },
  bridge: {
    values: ["bridge", "contracts"],
    types: ["platform"],
    react: false,
    tsx: false,
  },
  // Today components/ (with ai/ and ui/) takes nothing from bridge/, not
  // even contract types. Once the contracts have their own directory (PR B),
  // this becomes: contract types only, the way Cherry Studio lets its
  // renderer take only types from its contracts.
  components: { values: ["components", "i18n", "platform"] },
  i18n: { values: ["i18n", "platform"], types: ["contracts"] },
  platform: { values: ["platform"] },
  styles: { values: ["styles"] },
};

/** Composition: what lower layers and side branches must never reach. */
const composition = new Set(["entry", "app", "features"]);

/**
 * R9: the only files that may touch the raw Host channel. Contract files
 * may not; they move out of bridge/ in PR B.
 */
const rawChannelLayers = new Set(["bridge"]);

/**
 * R10, the migration ratchet: the most distinct `client.<member>` an app/
 * file may name. Each migration PR lowers its number; an app/ file not listed
 * may name none, so calls cannot move into a new app/ file. Counted on the
 * syntax tree: member accesses whose object is `client` (or `….client`).
 */
export const clientMemberCaps = {
  "app/App.tsx": 103,
  "app/edit-custom-model.ts": 3,
  "app/host-settings.ts": 2,
  "app/legacy-handoff-drafts-import.ts": 2,
  "app/legacy-preferences-import.ts": 1,
};

const contractFileSet = new Set(contractFiles);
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
  if (contractFileSet.has(path)) return { layer: "contracts" };
  if (parts[0] === "features") return { layer: "features", feature: parts[1] };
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
 * Every module reference of one file: import and export declarations,
 * `import x = require(…)`, `import(…)` calls and `import("…")` types.
 * Comments and strings are not references. `specifier` is null for an
 * `import()` whose target is not a literal.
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
      });
    else if (ts.isExportDeclaration(node) && node.moduleSpecifier)
      references.push({
        specifier: node.moduleSpecifier.text,
        typeOnly: isTypeOnlyExport(node),
      });
    else if (
      ts.isImportEqualsDeclaration(node) &&
      ts.isExternalModuleReference(node.moduleReference)
    )
      references.push({
        specifier: node.moduleReference.expression.text,
        typeOnly: node.isTypeOnly,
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
      });
    } else if (
      ts.isImportTypeNode(node) &&
      ts.isLiteralTypeNode(node.argument) &&
      ts.isStringLiteral(node.argument.literal)
    )
      references.push({
        specifier: node.argument.literal.text,
        typeOnly: true,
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

function isReact(specifier) {
  return /^react(?:-dom)?(?:\/|$)/.test(specifier);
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
 * @param {{ clientMemberCaps?: Record<string, number> }} [options]
 * @returns {{ rule: string, file: string, target: string | null, message: string }[]}
 */
export function checkBoundaries(files, options = {}) {
  const caps = options.clientMemberCaps ?? clientMemberCaps;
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
        "only bridge/ touches the raw Host channel",
      );

    const { file, references } = moduleReferences(path, source);
    for (const { specifier, typeOnly } of references) {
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
    }

    if (from.layer === "app") {
      const members = clientMembers(file);
      const cap = caps[path] ?? 0;
      if (members.size > cap)
        report(
          "R10",
          path,
          null,
          `names ${members.size} distinct client members; the ratchet allows ${cap}`,
        );
    }
  }
  return violations;
}
