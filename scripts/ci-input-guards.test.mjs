import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { readFileSync, readdirSync } from "node:fs";
import path from "node:path";
import test from "node:test";
import ts from "typescript";
import { skipsNative, skipsPackaging } from "./classify-ci-inputs.mjs";

const root = new URL("../", import.meta.url);
const read = (file) => readFileSync(new URL(file, root), "utf8");
const entries = (dir) =>
  readdirSync(new URL(dir + "/", root), { withFileTypes: true });

test("Native repository inputs must schedule Native tests", () => {
  const tracked = execFileSync("git", ["ls-files", "-z"], {
    cwd: root,
    encoding: "utf8",
  })
    .split("\0")
    .filter(Boolean);
  const files = tracked.filter((file) =>
    /^(?:src|tests)\/.*\.zig$/u.test(file),
  );
  for (const file of ["build.zig", ...files]) {
    const source = read(file);
    for (const [, kind, expression] of source.matchAll(
      /(@embedFile|\bb\.path)\s*\(([^)]*)\)/gu,
    )) {
      let inputs;
      if (/^\s*"[^"\\]*"\s*$/u.test(expression)) {
        inputs = [JSON.parse(expression)];
      } else {
        // addLifecycleTests iterates a literal array of roots.
        assert.equal(file, "build.zig");
        assert.equal(expression, "root");
        const roots =
          /const roots = \[_\]\[\]const u8\{([^}]+)\};\s*for \(roots\) \|root\|/u.exec(
            source,
          );
        assert.ok(
          roots,
          "resolve computed b.path before allowing the Native job to skip",
        );
        inputs = [...roots[1].matchAll(/"([^"]+)"/gu)].map((match) => match[1]);
        assert.ok(inputs.length);
      }
      for (const input of inputs) {
        const base = kind === "@embedFile" ? path.posix.dirname(file) : ".";
        const name = path.posix.join(base, input);
        if (name === "frontend/dist" || name.startsWith("frontend/dist/"))
          continue;
        for (const candidate of [
          name,
          ...tracked.filter((item) => item.startsWith(name + "/")),
        ]) {
          assert.ok(
            !skipsNative(candidate),
            `${file}: Native reads ${candidate}`,
          );
        }
      }
    }
  }
});

test("packaging scripts and their transitive local inputs must schedule packaging", () => {
  const pending = [
    "scripts/build.mjs",
    ...entries("scripts")
      .filter(
        ({ name }) =>
          name.startsWith("package-") &&
          name.endsWith(".mjs") &&
          !name.endsWith(".test.mjs"),
      )
      .map(({ name }) => "scripts/" + name),
  ];
  const seen = new Set();
  while (pending.length) {
    const file = pending.pop();
    if (seen.has(file)) continue;
    seen.add(file);
    const source = ts.createSourceFile(
      file,
      read(file),
      ts.ScriptTarget.Latest,
      true,
      ts.ScriptKind.JS,
    );
    const constants = new Map();
    function recordConstants(node) {
      if (ts.isVariableDeclaration(node) && ts.isIdentifier(node.name)) {
        const name = node.name.text;
        constants.set(name, constants.has(name) ? undefined : node.initializer);
      }
      ts.forEachChild(node, recordConstants);
    }
    recordConstants(source);
    // Resolve literal and locally composed paths without evaluating packaging code.
    function pathValue(node, seenNames = new Set()) {
      if (ts.isStringLiteralLike(node)) return node.text;
      if (
        ts.isIdentifier(node) &&
        constants.get(node.text) &&
        !seenNames.has(node.text)
      ) {
        return pathValue(
          constants.get(node.text),
          new Set([...seenNames, node.text]),
        );
      }
      if (
        ts.isCallExpression(node) &&
        ts.isPropertyAccessExpression(node.expression) &&
        ["join", "resolve"].includes(node.expression.name.text)
      ) {
        const parts = [];
        for (const arg of node.arguments) {
          const part = pathValue(arg, seenNames);
          if (part === undefined) parts.length = 0;
          else parts.push(part);
        }
        if (parts.length) return path.posix.join(...parts);
      }
    }
    const check = (name) => {
      name = path.posix.normalize(name);
      // The generator compares its own output before replacing it. Packaging
      // gets the contents from the Zig generator; Node checks the checked-in copy.
      if (
        file === "scripts/generate-renderer-wire.mjs" &&
        name === "frontend/src/bridge/generated-wire.ts"
      )
        return;
      assert.ok(
        !skipsPackaging(name) && !skipsPackaging(name + "/"),
        `${file}: packaging references ${name}`,
      );
    };
    function visit(node) {
      if (ts.isStringLiteralLike(node)) {
        const value = node.text;
        const relative = path.posix.join(path.posix.dirname(file), value);
        check(value);
        if (value.startsWith(".")) check(relative);
        if (
          value.startsWith(".") &&
          relative.startsWith("scripts/") &&
          /\.(?:[cm]?js|ts)$/u.test(relative)
        )
          pending.push(relative);
        if (value.startsWith("scripts/") && value.endsWith(".mjs"))
          pending.push(value);
      }
      if (ts.isCallExpression(node)) {
        const candidate = pathValue(node);
        if (candidate) check(candidate);
      }
      ts.forEachChild(node, visit);
    }
    visit(source);
  }
});
