import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import {
  copyFileSync,
  existsSync,
  mkdirSync,
  readFileSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import { join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { componentHost } from "./office_component_host.mjs";
import { windowsPowerShell } from "../../scripts/test-support/windows-powershell.mjs";

// The POSIX interpreter is named for the locked Python series.
const lockedSeries = JSON.parse(
  readFileSync(
    new URL("../../build_support/office-python.lock.json", import.meta.url),
    "utf8",
  ),
).python
  .split(".")
  .slice(0, 2)
  .join(".");

async function waitFor(check) {
  const deadline = Date.now() + 60000;
  while (Date.now() < deadline) {
    if (await check()) return;
    await delay(50);
  }
  throw Error("Component restart fixture timed out");
}

const busy = (phase) =>
  phase === "downloading" || phase === "verifying" || phase === "installing";

// Startup recovery runs on the host's worker; a launch has settled once its
// snapshot leaves the busy phases.
async function settled(host) {
  let view;
  await waitFor(
    async () => !busy((view = await host.request("snapshot")).phase),
  );
  return view;
}

export async function prepareRestart(executable, workspace) {
  const data = join(workspace, "host-data");
  mkdirSync(data);
  const root = join(data, "components", "office-python");
  const launch = () =>
    componentHost(executable, data, process.env.METAWORK_OFFICE_INPUT_DIR);
  let host = launch();
  async function install(action) {
    const state = await settled(host);
    assert.equal(
      await host.request({ revision: state.revision, action }),
      true,
    );
    await waitFor(async () => {
      const view = await host.request("snapshot");
      assert.notEqual(view.phase, "failed", view.reason);
      return view.phase === "ready";
    });
    return readFileSync(join(root, "current"), "utf8");
  }
  const old = await install("install");
  const directory = join(root, old);
  const index = readFileSync(join(directory, "inventory.json"));
  const digest = createHash("sha256").update(index).digest("hex");
  const win = process.platform === "win32";
  const python = join(
    directory,
    win ? "python/python.exe" : `python/bin/python${lockedSeries}`,
  );
  const script = join(workspace, "read-generation.py");
  writeFileSync(
    script,
    `from pathlib import Path
import hashlib, sys, time
workspace = Path(__file__).parent
(workspace / "python-ready").touch()
deadline = time.monotonic() + 60
while not (workspace / "host-restarted").exists():
    if time.monotonic() >= deadline: raise TimeoutError("waiting for primary restart")
    time.sleep(0.02)
import fractions
(workspace / "actual-sha").write_text(hashlib.sha256(Path(sys.argv[1]).read_bytes()).hexdigest())
`,
  );
  const quote = win
    ? (s) => "'" + s.replaceAll("'", "''") + "'"
    : (s) => "'" + s.replaceAll("'", "'\\''") + "'";
  const command = [
    quote(python),
    "-I -S",
    quote(script),
    quote(join(directory, "inventory.json")),
  ].join(" ");
  const exited = join(workspace, "python-exited");
  return {
    command: win
      ? windowsPowerShell(
          "& " +
            command +
            "; [IO.File]::WriteAllText(" +
            quote(exited) +
            ", [string]$LASTEXITCODE)",
        )
      : command + '; printf "%s" "$?" > ' + quote(exited),
    async verify() {
      await waitFor(() => existsSync(join(workspace, "python-ready")));
      assert.notEqual(await install("reinstall"), old);
      // A running, unrelated image without a directory entry gives Darwin's
      // proc_pidpath ENOENT throughout both launches, including after Bash exits.
      let unrelated;
      try {
        if (process.platform === "darwin") {
          const copy = join(workspace, "unrelated-host");
          const otherData = join(workspace, "unrelated-data");
          mkdirSync(otherData);
          copyFileSync(executable, copy);
          unrelated = componentHost(copy, otherData);
          await unrelated.request("snapshot");
          unlinkSync(copy);
          unlinkSync(python);
        }
        await host.close();
        host = launch();
        await settled(host);
        const retained = existsSync(directory);
        assert.ok(retained, "new primary removed the running interpreter");
        writeFileSync(join(workspace, "host-restarted"), "");
        await waitFor(
          () => existsSync(exited) && readFileSync(exited, "utf8").length > 0,
        );
        const exitCode = readFileSync(exited, "utf8");
        const readDigest = readFileSync(join(workspace, "actual-sha"), "utf8");
        assert.equal(exitCode, "0");
        assert.equal(readDigest, digest);
        await host.close();
        host = launch();
        await settled(host);
        const collected = !existsSync(directory);
        assert.ok(collected, "next primary retained an idle generation");
        return { generation: old, retained, exitCode, readDigest, collected };
      } finally {
        await host.close();
        if (unrelated) await unrelated.close();
      }
    },
  };
}
