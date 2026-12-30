import assert from "node:assert/strict";
import { readdir, readFile } from "node:fs/promises";
import test from "node:test";

import ts from "typescript";

import { enUS } from "../frontend/src/i18n/messages/en-US.ts";
import { zhCN } from "../frontend/src/i18n/messages/zh-CN.ts";
import { taskCountMessageId } from "../frontend/src/i18n/formatters.ts";
import { initialLocale, translate } from "../frontend/src/i18n/runtime.ts";
import {
  readLocalPreference,
  removeLocalPreference,
  writeLocalPreference,
} from "../frontend/src/platform/local-preferences.ts";

function placeholders(message) {
  return [...message.matchAll(/\{([a-zA-Z0-9_]+)\}/g)]
    .map((match) => match[1])
    .sort();
}

async function productSourceFiles(directory, extensions = [".tsx"]) {
  const entries = await readdir(directory, { withFileTypes: true });
  const sources = [];
  for (const entry of entries) {
    const url = new URL(
      `${entry.name}${entry.isDirectory() ? "/" : ""}`,
      directory,
    );
    if (entry.isDirectory())
      sources.push(...(await productSourceFiles(url, extensions)));
    else if (extensions.some((extension) => entry.name.endsWith(extension)))
      sources.push(url);
  }
  return sources;
}

/** The message ids an argument names in place, in either branch of a choice. */
function literalMessageIds(node) {
  if (ts.isStringLiteralLike(node)) return [node.text];
  if (ts.isParenthesizedExpression(node) || ts.isAsExpression(node))
    return literalMessageIds(node.expression);
  if (ts.isConditionalExpression(node))
    return [node.whenTrue, node.whenFalse].flatMap(literalMessageIds);
  return [];
}

/** The names an object literal gives; null when it cannot be read here. */
function givenNames(node) {
  if (!node) return [];
  if (!ts.isObjectLiteralExpression(node)) return null;
  if (node.properties.some(ts.isSpreadAssignment)) return null;
  return node.properties.map((property) => property.name.getText());
}

/**
 * The messages with placeholders that a call names without giving their
 * values, as `file:line id {name}`: `t(id, values)`, and a feedback status,
 * `attentionStatus(id, audience, { values })`. An id held in a variable is
 * not followed.
 */
function missingMessageValues(name, text) {
  const file = ts.createSourceFile(name, text, ts.ScriptTarget.Latest, true);
  const missing = [];
  const visit = (node) => {
    ts.forEachChild(node, visit);
    if (!ts.isCallExpression(node) || !ts.isIdentifier(node.expression)) return;
    const status = /^(attention|notice|quiet)Status$/.test(
      node.expression.text,
    );
    if (!status && node.expression.text !== "t") return;
    const [id, second, details] = node.arguments;
    let values = second;
    if (status) {
      const given = givenNames(details);
      if (given === null) return;
      values = details?.properties.find(
        (property) => property.name.getText() === "values",
      );
      if (values) values = values.initializer ?? values.name;
    }
    const given = givenNames(values);
    if (!id || given === null) return;
    for (const message of literalMessageIds(id))
      for (const placeholder of new Set(placeholders(enUS[message] ?? "")))
        if (!given.includes(placeholder)) {
          const { line } = file.getLineAndCharacterOfPosition(id.getStart());
          missing.push(`${name}:${line + 1} ${message} {${placeholder}}`);
        }
  };
  visit(file);
  return missing;
}

test("English is the complete source catalog and zh-CN has exact key parity", () => {
  assert.deepEqual(Object.keys(zhCN).sort(), Object.keys(enUS).sort());
  assert.equal(Object.values(enUS).every(Boolean), true);
  assert.equal(Object.values(zhCN).every(Boolean), true);
  for (const id of Object.keys(enUS)) {
    assert.deepEqual(placeholders(zhCN[id]), placeholders(enUS[id]), id);
  }
});

test("feedback product copy never interpolates raw diagnostics", () => {
  const attentionMessages = [
    "workspace.selection_failed",
    "task.create_failed",
    "task.rename_failed",
    "task.archive_failed",
    "task.restore_failed",
    "task.delete_failed",
    "run.start_failed",
    "run.stop_failed",
    "approval.response_failed",
    "view.refresh_after_commit_failed",
  ];
  for (const id of attentionMessages) {
    assert.equal(enUS[id].includes("{error}"), false, id);
    assert.equal(zhCN[id].includes("{error}"), false, id);
  }
});

test("Metask authorization rejection tells the user to sign in again", () => {
  assert.match(enUS["account.error.metask_access"], /sign in again/iu);
  assert.doesNotMatch(enUS["account.error.metask_access"], /kept/iu);
  assert.match(zhCN["account.error.metask_access"], /重新登录/u);
  assert.doesNotMatch(zhCN["account.error.metask_access"], /保留/u);
});

test("account refresh failure copy states sign-out and sign-in again without assuming a single cause", () => {
  assert.match(zhCN["account.error.refresh"], /已退出登录/u);
  assert.match(zhCN["account.error.refresh"], /请重新登录/u);
  assert.doesNotMatch(
    zhCN["account.error.refresh"],
    /没能确认|未能确认|确认结果|保护账号安全|连接中断|断网|过期|失效|撤销|移除/u,
  );
  assert.match(enUS["account.error.refresh"], /signed out/iu);
  assert.match(enUS["account.error.refresh"], /sign in again/iu);
  assert.doesNotMatch(
    enUS["account.error.refresh"],
    /confirm|secure|security|interrupted|disconnect|expired|revoked|removed/iu,
  );
});

test("task counts follow locale plural rules", () => {
  assert.equal(taskCountMessageId("en-US", 1), "task.count.one");
  assert.equal(taskCountMessageId("en-US", 0), "task.count.other");
  assert.equal(taskCountMessageId("zh-CN", 1), "task.count.other");
  assert.equal(taskCountMessageId("pseudo", 1), "task.count.one");
});

test("optional local preferences cannot break startup", () => {
  const previousWindow = globalThis.window;
  globalThis.window = {
    get localStorage() {
      throw new Error("storage denied");
    },
  };
  try {
    assert.equal(readLocalPreference("locale"), null);
    assert.doesNotThrow(() => writeLocalPreference("locale", "en-US"));
    assert.doesNotThrow(() => removeLocalPreference("locale"));
  } finally {
    if (previousWindow === undefined) delete globalThis.window;
    else globalThis.window = previousWindow;
  }
});

test("locale selection honors a saved choice and otherwise follows the system", () => {
  assert.equal(initialLocale("en-US", ["zh-CN"]), "en-US");
  assert.equal(initialLocale("pseudo", ["zh-CN"]), "zh-CN");
  assert.equal(initialLocale("pseudo", ["zh-CN"], true), "pseudo");
  assert.equal(initialLocale(null, ["zh-Hans-CN", "en-US"]), "zh-CN");
  assert.equal(initialLocale(null, ["fr-FR"]), "en-US");
});

test("runtime translation interpolates values and pseudo-locale expands copy", () => {
  assert.equal(translate("en-US", "task.item", { id: 7 }), "Task 7");
  assert.equal(translate("zh-CN", "task.item", { id: 7 }), "任务 7");
  const pseudo = translate("pseudo", "task.item", { id: 7 });
  assert.match(pseudo, /^［/);
  assert.match(pseudo, /7/);
  assert.ok(pseudo.length >= enUS["task.item"].length * 1.3);
});

test("application product copy is catalog-backed", async () => {
  const sourceFiles = await productSourceFiles(
    new URL("../frontend/src/", import.meta.url),
  );
  const sources = await Promise.all(
    sourceFiles.map((path) => readFile(path, "utf8")),
  );
  const source = sources.join("\n");
  const staticMessageIds = [...source.matchAll(/\bt\("([a-z0-9_.-]+)"/g)].map(
    (match) => match[1],
  );
  for (const id of staticMessageIds) {
    assert.equal(
      Object.hasOwn(enUS, id),
      true,
      `missing source message: ${id}`,
    );
  }
  for (const obsolete of [
    "Run desk",
    "Decision desk",
    "Create session",
    "Open a Session",
    "Host status",
  ]) {
    assert.equal(source.includes(obsolete), false, obsolete);
  }
});

test("a message with placeholders is given their values where it is named", async () => {
  // The guard itself: each way of leaving a value out is found.
  assert.deepEqual(
    missingMessageValues(
      "sample.ts",
      `t("task.item");
       t("task.item", { name: 7 });
       t("task.item", { id: 7 });
       attentionStatus("feedback.unconfirmed", audience);
       attentionStatus(lost ? "feedback.unconfirmed" : other, audience, {
         diagnostic,
       });
       attentionStatus("feedback.unconfirmed", audience, {
         values: { operation },
       });`,
    ),
    [
      "sample.ts:1 task.item {id}",
      "sample.ts:2 task.item {id}",
      "sample.ts:4 feedback.unconfirmed {operation}",
      "sample.ts:5 feedback.unconfirmed {operation}",
    ],
  );
  const root = new URL("../frontend/src/", import.meta.url);
  const missing = [];
  for (const url of await productSourceFiles(root, [".ts", ".tsx"]))
    missing.push(
      ...missingMessageValues(
        url.href.slice(root.href.length),
        await readFile(url, "utf8"),
      ),
    );
  assert.deepEqual(missing, []);
});
