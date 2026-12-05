import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { componentHost } from "./office_component_host.mjs";
import { windowsPowerShell } from "../../scripts/test-support/windows-powershell.mjs";

async function waitFor(check) {
  const deadline = Date.now() + 60000;
  while (Date.now() < deadline) {
    if (await check()) return;
    await delay(50);
  }
  throw Error("Component restart fixture timed out");
}

export async function prepareRestart(executable, workspace) {
  const data = join(workspace, "host-data");
  mkdirSync(data);
  const root = join(data, "components", "office-python");
  const launch = () =>
    componentHost(
      executable,
      data,
      process.env.METAWORK_OFFICE_COMPONENT_ARCHIVE,
    );
  let host = launch();
  async function install(action) {
    const state = await host.request("snapshot");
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
    win ? "python/python.exe" : "OfficePython.app/Contents/MacOS/python3.13",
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
    "-I -B -S",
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
      await host.close();
      host = launch();
      await host.request("snapshot");
      assert.ok(
        existsSync(directory),
        "new primary removed the running interpreter",
      );
      writeFileSync(join(workspace, "host-restarted"), "");
      await waitFor(
        () => existsSync(exited) && readFileSync(exited, "utf8").length > 0,
      );
      assert.equal(readFileSync(exited, "utf8"), "0");
      assert.equal(readFileSync(join(workspace, "actual-sha"), "utf8"), digest);
      await host.close();
      host = launch();
      await host.request("snapshot");
      assert.equal(
        existsSync(directory),
        false,
        "next primary retained an idle generation",
      );
      await host.close();
    },
  };
}
