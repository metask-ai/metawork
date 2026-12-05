import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, writeFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const scanner = fileURLToPath(
  new URL("../tests/fixtures/scan_runtime_logs.mjs", import.meta.url),
);

for (const mode of ["", "--renderer", "--bridge"]) {
  test(`runtime log scanner rejects unknown events and unexpected messages in ${mode || "default"} mode`, (t) => {
    const dir = mkdtempSync(join(tmpdir(), "metawork-log-scan-"));
    t.after(() => rmSync(dir, { recursive: true, force: true }));
    const header = {
      seq: 1,
      ts: "2026-01-01T00:00:00.000Z",
      session: "a".repeat(32),
      pid: 1,
      tid: 1,
      proc: "ui",
      level: "info",
      event: "log.header",
      fields: {
        optimize: "Debug",
        ui_language: "en-US",
        webview_version: "17.1",
      },
    };
    for (const [event, fields, diagnostic] of [
      ["unregistered.test_event", {}, /unregistered log event/],
      ["app.started", { message: "text" }, /unexpected message field/],
    ]) {
      const row = { ...header, seq: 2, event, fields };
      writeFileSync(
        join(dir, "ui.log"),
        [header, row].map((v) => JSON.stringify(v)).join("\n") + "\n",
      );
      const run = spawnSync(
        process.execPath,
        [scanner, dir, "en-US", ...(mode ? [mode] : [])],
        { encoding: "utf8" },
      );
      assert.ifError(run.error);
      assert.equal(run.status, 1);
      assert.match(run.stderr, diagnostic);
    }
  });
}
