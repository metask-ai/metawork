import { execFile, spawn } from "node:child_process";
import { mkdtemp, readFile, realpath, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import process from "node:process";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { buildAutomationDebugArtifact } from "./build.mjs";
import {
  allocateWebViewTestPort,
  connectTestWebView,
} from "./window-top-resize-paint.mjs";

if (process.platform !== "win32")
  throw new Error("test-single-instance-windows requires Windows");

const execFileAsync = promisify(execFile);
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const appCwd = process.env.METAWORK_SINGLE_INSTANCE_APP_CWD
  ? path.resolve(process.env.METAWORK_SINGLE_INSTANCE_APP_CWD)
  : path.join(root, "zig-out", "bin");
const binary = path.join(appCwd, "metawork.exe");
const native = path.join(
  root,
  "node_modules",
  "@native-sdk",
  "cli",
  "bin",
  "native.js",
);
const windowProbe = path.join(
  root,
  "scripts",
  "probe-windows-window-chrome.ps1",
);
const automationDir = path.join(appCwd, ".zig-cache", "native-sdk-automation");
const timeoutMs = 20_000;
const outputLimit = 1024 * 1024;
const powershell =
  "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe";

if (process.env.METAWORK_SINGLE_INSTANCE_PREBUILT !== "1")
  await buildAutomationDebugArtifact(root);

const fixtureRoot = await mkdtemp(
  path.join(tmpdir(), "metawork-single-instance-"),
);
const canonicalFixtureRoot = await realpath(fixtureRoot);
const isolatedRoot = await realpath(
  await mkdtemp(path.join(tmpdir(), "metawork-single-instance-isolated-")),
);
const children = new Set();
// Each data root's WebView gets its own debugging port, through which the
// test reads the Renderer's window chrome state.
const debugPorts = new Map();
async function fixtureEnvironment(dataRoot) {
  if (!debugPorts.has(dataRoot))
    debugPorts.set(dataRoot, await allocateWebViewTestPort());
  return {
    ...process.env,
    APPDATA: dataRoot,
    LOCALAPPDATA: dataRoot,
    METAWORK_AUTOMATION: "1",
    METAWORK_AUTOMATION_WORKSPACE: dataRoot,
    WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS: `--remote-debugging-port=${debugPorts.get(dataRoot)} --remote-debugging-address=127.0.0.1`,
  };
}
const environment = await fixtureEnvironment(canonicalFixtureRoot);
// MetaWork's own log: SDK traces are off in every MetaWork build.
const uiLogPath = path.join(
  canonicalFixtureRoot,
  "MetaWork Automation",
  "Logs",
  "ui.log",
);

await rm(automationDir, { recursive: true, force: true });

try {
  const contenders = Array.from({ length: 20 }, (_, index) =>
    startInstance([`--single-instance-contender=${index}`]),
  );
  let primary = await waitForPrimary(contenders);
  for (const contender of contenders) {
    if (contender === primary) continue;
    assertCleanSecondary(
      await withTimeout(contender.exited, timeoutMs, "concurrent Secondary"),
    );
  }
  assertAlive(primary, "concurrent Primary");
  await waitForRendererChromeReady(primary);

  await hideThroughRenderer(primary);
  await runSecondary(primary, ["--from-hidden-window"], canonicalFixtureRoot);
  await runWindowProbe(primary.child.pid, "activated");

  await runWindowProbe(primary.child.pid, "minimize");
  await runSecondary(primary, ["--from-minimized-window"], fixtureRoot);
  await runWindowProbe(primary.child.pid, "activated");

  // A protocol link opened while MetaWork runs, as the OAuth callback page's
  // `metawork://open` does: Windows starts a second process with the link,
  // which hands it to the primary.
  await hideThroughRenderer(primary);
  await runSecondary(primary, ["metawork://open"], canonicalFixtureRoot);
  await runWindowProbe(primary.child.pid, "activated");

  // Another data root is another owner: a launch on a temporary data
  // directory becomes that directory's own primary and never reaches the
  // running one.
  const isolated = startInstance(
    ["--isolated-data-root"],
    isolatedRoot,
    await fixtureEnvironment(isolatedRoot),
  );
  await waitForOutput(isolated, /metawork\.smoke\.event_ack sequence=1/u);
  assertAlive(primary, "Primary beside another data root");
  if (!isolated.child.kill())
    throw new Error("failed to terminate the isolated Primary");
  await withTimeout(isolated.exited, timeoutMs, "isolated Primary termination");

  await requestTrayQuit();
  await assertCleanPrimaryShutdown(primary, "graceful Primary shutdown");

  primary = startInstance(["--after-graceful-shutdown"]);
  await waitForOutput(primary, /metawork\.smoke\.event_ack sequence=1/u);
  await runSecondary(
    primary,
    ["--after-graceful-restart"],
    canonicalFixtureRoot,
  );

  if (!primary.child.kill()) throw new Error("failed to terminate Primary");
  await withTimeout(primary.exited, timeoutMs, "forced Primary termination");
  await rm(automationDir, { recursive: true, force: true });

  primary = startInstance(["--after-crash"]);
  await waitForOutput(primary, /metawork\.smoke\.event_ack sequence=1/u);
  await runSecondary(primary, ["--lease-recovered"], canonicalFixtureRoot);

  await requestTrayQuit();
  await assertCleanPrimaryShutdown(primary, "final Primary shutdown");

  process.stdout.write(
    "Windows 20-process arbitration, hidden/minimized activation, metawork:// handoff, data-root isolation, argv/cwd handoff, graceful restart, crash recovery, and clean shutdown passed.\n",
  );
} catch (error) {
  process.stderr.write(`${error?.stack ?? error}\n`);
  for (const child of children)
    if (child.exitState() === null) process.stderr.write(child.output());
  throw error;
} finally {
  for (const child of children)
    if (child.exitState() === null) child.child.kill();
  await Promise.all(
    [...children].map((child) =>
      withTimeout(child.exited, 5_000, "app cleanup").catch(() => {}),
    ),
  );
  // WebView2 helpers may hold their profile lock for a moment after the app
  // exits; cleanup failure must not hide the test's own result.
  for (const directory of [fixtureRoot, isolatedRoot])
    await rm(directory, {
      recursive: true,
      force: true,
      maxRetries: 20,
      retryDelay: 250,
    }).catch((error) =>
      process.stderr.write(
        `cleanup of ${directory} failed: ${error.message}\n`,
      ),
    );
}

function startInstance(args = [], cwd = appCwd, env = environment) {
  let output = "";
  let exitState = null;
  const child = spawn(binary, args, {
    cwd,
    env,
    stdio: ["ignore", "pipe", "pipe"],
  });
  for (const stream of [child.stdout, child.stderr]) {
    stream.setEncoding("utf8");
    stream.on("data", (chunk) => {
      output += chunk;
      if (output.length > outputLimit)
        output = output.slice(output.length - outputLimit);
    });
  }
  const exited = new Promise((resolve, reject) => {
    child.once("error", reject);
    child.once("exit", (code, signal) => {
      exitState = { code, signal };
      resolve(exitState);
    });
  });
  const instance = {
    child,
    exited,
    output: () => output,
    exitState: () => exitState,
  };
  children.add(instance);
  return instance;
}

async function waitForPrimary(instances) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const ready = instances.filter((instance) =>
      /metawork\.smoke\.event_ack sequence=1/u.test(instance.output()),
    );
    if (ready.length > 1)
      throw new Error(
        `multiple Primary processes reached Runtime readiness: ${ready.length}`,
      );
    if (ready.length === 1) return ready[0];
    if (instances.every((instance) => instance.exitState() !== null))
      throw new Error(
        "all contenders exited before a Primary reached readiness",
      );
    await delay(25);
  }
  throw new Error("concurrent Primary readiness timed out");
}

async function runSecondary(primary, args, cwd) {
  const secondary = startInstance(args, cwd);
  assertCleanSecondary(
    await withTimeout(secondary.exited, timeoutMs, "Secondary handoff"),
  );
  assertAlive(primary, "Primary after Secondary handoff");
}

async function requestTrayQuit() {
  await execFileAsync(
    process.execPath,
    [native, "automate", "tray-action", "2"],
    {
      cwd: appCwd,
      timeout: timeoutMs,
      maxBuffer: outputLimit,
    },
  );
}

async function assertCleanPrimaryShutdown(primary, label) {
  const state = await withTimeout(primary.exited, timeoutMs, label);
  if (state.code !== 0 || state.signal !== null)
    throw new Error(`${label} exited abnormally: ${JSON.stringify(state)}`);
  const exits = (await readFile(uiLogPath, "utf8"))
    .trimEnd()
    .split("\n")
    .map((line) => {
      try {
        return JSON.parse(line);
      } catch {
        return null;
      }
    })
    .filter(
      (row) =>
        row?.proc === "ui" &&
        row.pid === primary.child.pid &&
        row.event === "app.exited",
    );
  if (exits.length !== 1 || exits[0].fields?.reason !== "user_quit")
    throw new Error(
      `${label} did not log one user_quit exit: ${JSON.stringify(exits)}`,
    );
}

function assertCleanSecondary(state) {
  if (state.code !== 0 || state.signal !== null)
    throw new Error(`Secondary exited abnormally: ${JSON.stringify(state)}`);
}

function assertAlive(instance, label) {
  if (instance.exitState() !== null)
    throw new Error(
      `${label} exited unexpectedly: ${JSON.stringify(instance.exitState())}`,
    );
}

// The window's close control applies close_policy = hide. It is clicked in
// the page, not with the real mouse, so the run never moves the pointer.
async function hideThroughRenderer(instance) {
  const { handle } = await windowState(instance.child.pid);
  const webview = await connectTestWebView(
    debugPorts.get(canonicalFixtureRoot),
  );
  try {
    const clicked = await webview.evaluate(`(() => {
      const button = [...document.querySelectorAll('[data-metawork-window-control="close"]')]
        .find((b) => !b.disabled && b.getClientRects().length > 0);
      if (!button) return false;
      button.click();
      return true;
    })()`);
    if (!clicked) throw new Error("Renderer close control is not available");
  } finally {
    webview.close();
  }
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (!(await windowState(instance.child.pid, handle)).visible) return;
    assertAlive(instance, "Primary after its window closed");
    await delay(50);
  }
  throw new Error("Renderer close control did not hide the Native window");
}

async function windowState(processId, handle) {
  const { stdout } = await execFileAsync(
    powershell,
    [
      "-NoProfile",
      "-ExecutionPolicy",
      "Bypass",
      "-File",
      windowProbe,
      "-ProcessId",
      String(processId),
      "-Mode",
      "control-state",
      ...(handle ? ["-WindowHandle", handle] : []),
    ],
    { timeout: timeoutMs, maxBuffer: outputLimit },
  );
  return JSON.parse(stdout.trim().split("\n").pop());
}

async function runWindowProbe(processId, mode) {
  await execFileAsync(
    powershell,
    [
      "-NoProfile",
      "-ExecutionPolicy",
      "Bypass",
      "-File",
      windowProbe,
      "-ProcessId",
      String(processId),
      "-Mode",
      mode,
    ],
    { timeout: timeoutMs, maxBuffer: outputLimit },
  );
}

async function waitForOutput(instance, pattern) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (pattern.test(instance.output())) return;
    if (instance.exitState() !== null)
      throw new Error(
        `app exited before ${pattern}: ${JSON.stringify(instance.exitState())}`,
      );
    await delay(25);
  }
  throw new Error(`timed out waiting for ${pattern}`);
}

async function waitForRendererChromeReady(instance) {
  const webview = await connectTestWebView(
    debugPorts.get(canonicalFixtureRoot),
  );
  try {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      if (
        await webview.evaluate(
          `document.documentElement.dataset.metaworkWindowChrome === "ready"`,
        )
      )
        return;
      assertAlive(instance, "Primary before Renderer chrome readiness");
      await delay(20);
    }
  } finally {
    webview.close();
  }
  throw new Error("Renderer window chrome did not reach a synchronized state");
}

function withTimeout(promise, milliseconds, label) {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(
      () => reject(new Error(`${label} timed out after ${milliseconds}ms`)),
      milliseconds,
    );
    promise.then(
      (value) => {
        clearTimeout(timer);
        resolve(value);
      },
      (error) => {
        clearTimeout(timer);
        reject(error);
      },
    );
  });
}

function delay(milliseconds) {
  return new Promise((resolve) => setTimeout(resolve, milliseconds));
}
