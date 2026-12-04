// Manual desktop measurement. Prerequisites: Git, Node.js 24, Zig 0.16.0,
// and the platform's normal MetaWork development toolchain.
//
// Windows (PowerShell), from a clean checkout of this branch:
//   npm ci
//   $env:METAWORK_STREAMING_TIMING_ONLY = '1'
//   $env:METAWORK_STREAMING_TIMING_ROUNDS = '3'
//   node scripts/run-agentcore-vertical-windows.mjs
// Set METAWORK_STREAMING_TIMING_ROUNDS to '1' for a single review round.
// METAWORK_STREAMING_TIMING_HISTORY_ONLY=1 measures just the B/C/D tables.
//
// macOS one-round self-check, from a clean checkout:
//   npm ci
//   METAWORK_STREAMING_TIMING_ONLY=1 METAWORK_STREAMING_TIMING_ROUNDS=1 node scripts/test-agentcore-vertical-macos.mjs
//
// The entry point builds the automation Debug Host once. This scenario creates
// a detached worktree at HEAD, runs git revert --no-commit -m 1 8b255ab2,
// npm ci and the production Renderer build there, then removes the worktree.
// Each launch uses fresh app data and a copy of the same Host executable.
// Keep the window visible. Results: .zig-cache/streaming-timing-evidence.json.

import assert from "node:assert/strict";
import { execFile, spawn } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { once } from "node:events";
import {
  copyFile,
  cp,
  mkdir,
  mkdtemp,
  readFile,
  realpath,
  rm,
  writeFile,
} from "node:fs/promises";
import { createServer } from "node:http";
import { release, tmpdir } from "node:os";
import { basename, dirname, join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { promisify } from "node:util";
import { build } from "vite";
import { stageAgentCoreRuntimeAssets } from "./agentcore-runtime-assets.mjs";
import { runChild } from "./run-child-process.mjs";
import { verifyFrontendBuild } from "./verify-frontend-build.mjs";

const exec = promisify(execFile);
const revertedMerge = "8b255ab243bb2f8c1769bef58af80617602c9676";
const chunkCharacters = 16;
const chunkIntervalMs = 22;
const textDeltaPrefix = 'data: {"type":"content_block_delta",';
const historyRunCount = 100;
const historyCharacters = 2_560;
const isWindows = process.platform === "win32";

// Reuse the exact fixture text from the #322 reproduction and #346 probe.
const table = (
  "|站点|周一|周二|周三|周四|周五|\n|---|---:|---:|---:|---:|---:|\n" +
  Array.from(
    { length: 2999 },
    (_, row) => `|S${String(row + 1).padStart(4, "0")}|32|28|34|27|31|\n`,
  ).join("")
).slice(0, 17_600);
const mixed = Array.from({ length: 450 }, (_, index) =>
  [
    `## Batch ${index + 1}`,
    "The first **station** finishes its reading, and the second reports the same daily estimate.",
    "- Check the east station\n- Compare the west station",
    "```js\nconst readings = [32, 28, 34];\n```",
    "| Station | Value |\n| --- | ---: |\n| East | 32 |\n| West | 28 |",
    "",
  ].join("\n\n"),
)
  .join("")
  .slice(0, 32_768);
const cases = [
  { id: "table", text: table, historyRuns: 0, loadedRuns: 0 },
  { id: "mixed", text: mixed, historyRuns: 0, loadedRuns: 0 },
  {
    id: "history-table",
    text: table,
    historyRuns: historyRunCount,
    loadedRuns: historyRunCount,
  },
  {
    id: "latest-page-table",
    text: table,
    historyRuns: historyRunCount,
    loadedRuns: 4,
  },
];

async function git(cwd, ...args) {
  const { stdout } = await exec("git", args, { cwd });
  return stdout.trim();
}

async function npm(cwd, args, label) {
  const command = isWindows ? "cmd.exe" : "npm";
  const commandArgs = isWindows ? ["/d", "/c", "npm", ...args] : args;
  await runChild(command, commandArgs, { cwd, label, timeoutMs: null });
}

function assertTableParser(lock, version) {
  assert.equal(
    JSON.parse(lock).packages["node_modules/micromark-extension-gfm-table"]
      ?.version,
    version,
  );
}

async function buildBaseline(root, container, sourceCommit) {
  const checkout = join(container, "worktree");
  await git(root, "worktree", "add", "--detach", checkout, sourceCommit);
  try {
    await git(checkout, "revert", "--no-commit", "-m", "1", revertedMerge);
    assertTableParser(
      await readFile(join(checkout, "package-lock.json"), "utf8"),
      "2.1.1",
    );
    const sourceTree = await git(checkout, "write-tree");
    await npm(checkout, ["ci"], "baseline npm ci");
    await npm(
      checkout,
      ["--workspace", "@metawork/renderer", "run", "build"],
      "baseline production Renderer",
    );
    await verifyFrontendBuild(checkout);
    const dist = join(container, "dist");
    await cp(join(checkout, "frontend", "dist"), dist, { recursive: true });
    return { dist, sourceCommit, sourceTree, revertedMerge };
  } finally {
    try {
      await git(root, "worktree", "remove", "--force", checkout);
    } catch {
      // Git for Windows can leave a worktree containing npm files behind.
      await rm(checkout, {
        recursive: true,
        force: true,
        maxRetries: 20,
        retryDelay: 250,
      });
      await git(root, "worktree", "prune", "--expire", "now");
    }
  }
}

async function buildProbe(root) {
  const result = await build({
    configFile: false,
    logLevel: "warn",
    build: {
      lib: {
        entry: join(root, "scripts", "streaming-timing-renderer.mjs"),
        formats: ["es"],
        fileName: () => "streaming-timing-probe.js",
      },
      minify: false,
      target: "safari16",
      write: false,
    },
  });
  const [output] = Array.isArray(result) ? result : [result];
  const [chunk] = output.output;
  assert.equal(output.output.length, 1);
  assert.equal(chunk.type, "chunk");
  return chunk.code;
}

function prepareResponses(selectedCases, textSse, textSseFromChunks) {
  const streams = selectedCases.map((scenario) => {
    const chunks = [];
    for (
      let offset = 0;
      offset < scenario.text.length;
      offset += chunkCharacters
    )
      chunks.push(scenario.text.slice(offset, offset + chunkCharacters));
    assert.ok(chunks.every((chunk) => chunk.length === chunkCharacters));
    const sent = [];
    let start;
    const streaming = {
      body: textSseFromChunks(scenario.id, chunks),
      beforeFrame: async (frame) => {
        if (!frame.startsWith(textDeltaPrefix)) return;
        // Pace against a monotonic deadline to avoid cumulative timer drift.
        start ??= performance.now() + chunkIntervalMs;
        const deadline = start + sent.length * chunkIntervalMs;
        while (performance.now() < deadline)
          await delay(Math.ceil(deadline - performance.now()));
      },
      onFrameWritten: (frame) => {
        if (frame.startsWith(textDeltaPrefix))
          sent.push(performance.timeOrigin + performance.now());
      },
    };
    const history = Array.from({ length: scenario.historyRuns }, (_, index) =>
      textSse(`history-${index + 1}`, mixed.slice(0, historyCharacters)),
    );
    return { sent, responses: [...history, streaming] };
  });
  return { streams, responses: streams.flatMap((stream) => stream.responses) };
}

async function stopHost(child, exited, native, cwd) {
  if (!child.pid || child.exitCode !== null || child.signalCode !== null)
    return;
  try {
    await exec(process.execPath, [native, "automate", "tray-action", "2"], {
      cwd,
      timeout: 20_000,
    });
    const [code, signal] = await Promise.race([
      exited,
      delay(20_000, [null, "timeout"], { ref: false }),
    ]);
    assert.equal(code, 0, `Host quit: ${signal ?? code}`);
  } finally {
    if (child.exitCode === null && child.signalCode === null) {
      child.kill("SIGKILL");
      await exited;
    }
  }
}

async function stageRenderer(dist, install, probe, config) {
  await cp(dist, install, { recursive: true });
  const index = join(install, "index.html");
  const html = await readFile(index, "utf8");
  const connect = "connect-src 'self'";
  assert.ok(html.includes(connect) && html.includes("</body>"));
  // Allow the one loopback receipt endpoint only in the disposable copy.
  // The production JS/CSS and the original build artifacts stay untouched.
  await writeFile(
    index,
    html
      .replace(connect, `${connect} ${new URL(config.receipt).origin}`)
      .replace(
        "</body>",
        '<script type="module" src="/streaming-timing-start.js"></script></body>',
      ),
  );
  await writeFile(join(install, "streaming-timing-probe.js"), probe);
  await writeFile(
    join(install, "streaming-timing-start.js"),
    'import { runStreamingTimingRenderer } from "./streaming-timing-probe.js";\n' +
      `void runStreamingTimingRenderer(${JSON.stringify(config)});\n`,
  );
}

async function stageHost(binary, destination) {
  await copyFile(binary, join(destination, basename(binary)));
  if (!isWindows) return;

  const loader = "WebView2Loader.dll";
  await copyFile(join(dirname(binary), loader), join(destination, loader));
  const symbols = basename(binary, ".exe") + ".pdb";
  try {
    await copyFile(join(dirname(binary), symbols), join(destination, symbols));
  } catch (error) {
    if (error.code !== "ENOENT") throw error;
  }
}

async function launch({
  binary,
  bundle,
  native,
  renderer,
  probe,
  selectedCases,
  provider,
}) {
  const fixture = await realpath(
    await mkdtemp(join(tmpdir(), "metawork-timing-")),
  );
  const home = join(fixture, "home");
  const workspace = join(fixture, "work");
  const receiptPath = "/" + randomUUID();
  const receipt = Promise.withResolvers();
  const server = createServer(async (request, response) => {
    if (request.url !== receiptPath || request.method !== "POST") {
      response.writeHead(404).end();
      return;
    }
    try {
      const chunks = [];
      let bytes = 0;
      for await (const chunk of request) {
        bytes += chunk.length;
        assert.ok(bytes <= 256 * 1024, "Renderer receipt exceeded its bound");
        chunks.push(chunk);
      }
      const value = JSON.parse(Buffer.concat(chunks).toString("utf8"));
      response.writeHead(204, { "Access-Control-Allow-Origin": "*" }).end();
      receipt.resolve(value);
    } catch (error) {
      response.writeHead(400).end();
      receipt.resolve({ error: String(error) });
    }
  });
  try {
    const listening = once(server, "listening");
    server.listen(0, "127.0.0.1");
    await listening;
    const providerUrl = await provider.listen();
    const app = join(fixture, basename(binary));
    await Promise.all([
      mkdir(home),
      mkdir(workspace),
      stageHost(binary, fixture),
      stageAgentCoreRuntimeAssets(bundle, fixture),
      stageRenderer(renderer.dist, join(fixture, "frontend", "dist"), probe, {
        receipt: `http://127.0.0.1:${server.address().port}${receiptPath}`,
        cases: selectedCases.map(({ id, historyRuns, loadedRuns }) => ({
          id,
          historyRuns,
          loadedRuns,
        })),
      }),
    ]);
    const env = { ...process.env };
    for (const key of Object.keys(env))
      if (["PATH", "RG_BIN"].includes(key.toUpperCase())) delete env[key];
    const child = spawn(app, [], {
      cwd: fixture,
      env: {
        ...env,
        PATH: isWindows
          ? join(process.env.SystemRoot ?? "C:\\Windows", "System32")
          : "/usr/bin:/bin",
        ...(isWindows
          ? {
              APPDATA: home,
              LOCALAPPDATA: home,
              WEBVIEW2_USER_DATA_FOLDER: join(fixture, "webview"),
            }
          : { HOME: home }),
        NATIVE_SDK_DATA_DIR: join(fixture, "sdk"),
        METAWORK_AUTOMATION: "1",
        METAWORK_AUTOMATION_WORKSPACE: workspace,
        METAWORK_AGENTCORE_VERTICAL_PROVIDER_BASE_URL: providerUrl,
      },
      stdio: ["ignore", "ignore", "pipe"],
    });
    const exited = once(child, "exit");
    let diagnostic = "";
    child.stderr.on("data", (chunk) => {
      diagnostic = (diagnostic + chunk).slice(-16_384);
    });
    try {
      const result = await Promise.race([
        receipt.promise,
        exited.then(([code, signal]) => ({
          error: `Host exited before the Renderer receipt: ${code ?? signal}`,
        })),
        delay(
          300_000,
          { error: "Timed out waiting for the Renderer receipt" },
          { ref: false },
        ),
      ]);
      if (provider.error) throw provider.error;
      if (result.error) throw new Error(result.error);
      return result.samples;
    } catch (error) {
      console.error(diagnostic);
      throw error;
    } finally {
      await stopHost(child, exited, native, fixture);
    }
  } finally {
    server.closeAllConnections();
    await new Promise((resolve) => server.close(resolve));
    await provider.close();
    await rm(fixture, {
      recursive: true,
      force: true,
      maxRetries: 20,
      retryDelay: 250,
    });
  }
}

function summarize(scenario, sample, sent) {
  assert.equal(sample.id, scenario.id);
  assert.equal(sample.loadedRuns, scenario.loadedRuns);
  assert.equal(sent.length, scenario.text.length / chunkCharacters);
  assert.ok(
    sample.finalText === scenario.text,
    `${scenario.id}: terminal reply did not match the Provider text`,
  );
  const middle = sent[sent.length / 2];
  const frames = sample.frames.filter(
    (frame) => frame >= sent[0] && frame <= sent.at(-1),
  );
  const halves = [[], []];
  const frameCounts = [0, 0];
  const duplicateTimestampPairs = [0, 0];
  for (const [index, frame] of frames.entries()) {
    // The interval belongs to the half containing its ending visible frame.
    const half = Number(frame >= middle);
    frameCounts[half] += 1;
    if (index > 0) {
      const gap = frame - frames[index - 1];
      assert.ok(gap >= 0, `Frame timestamps went backwards for ${scenario.id}`);
      if (gap === 0) duplicateTimestampPairs[half] += 1;
      else halves[half].push(gap);
    }
  }
  const [front, back] = halves.map((gaps, half) => {
    assert.ok(
      gaps.length > 0,
      `No visible intervals in half ${half + 1} for ${scenario.id}`,
    );
    gaps.sort((a, b) => a - b);
    return {
      frames: frameCounts[half],
      duplicateTimestampPairs: duplicateTimestampPairs[half],
      p95Ms: gaps[Math.ceil(gaps.length * 0.95) - 1],
      maxMs: gaps.at(-1),
    };
  });
  return {
    input: scenario.id === "mixed" ? "mixed" : "table",
    historyRuns: scenario.historyRuns,
    loadedRuns: sample.loadedRuns,
    pagingMs: sample.pagingMs,
    front,
    back,
  };
}

function median(values) {
  const sorted = values.toSorted((a, b) => a - b);
  return (
    (sorted[Math.floor((sorted.length - 1) / 2)] +
      sorted[Math.floor(sorted.length / 2)]) /
    2
  );
}

function summarizeRounds(rounds) {
  return rounds[0].cases.map(
    ({ group, input, historyRuns, loadedRuns }, index) => {
      const selected = rounds.map((round) => round.cases[index]);
      const halfMedian = (half) =>
        Object.fromEntries(
          ["frames", "duplicateTimestampPairs", "p95Ms", "maxMs"].map(
            (metric) => [
              metric,
              median(selected.map((sample) => sample[half][metric])),
            ],
          ),
        );
      return {
        group,
        input,
        historyRuns,
        loadedRuns,
        pagingMs:
          selected[0].pagingMs === null
            ? null
            : median(selected.map((sample) => sample.pagingMs)),
        front: halfMedian("front"),
        back: halfMedian("back"),
      };
    },
  );
}

function printTable(rounds, medians) {
  console.log(
    "| Round | Group | Input | Loaded Runs | Front frames | Front P95 (ms) | Front max (ms) | Back frames | Back P95 (ms) | Back max (ms) | Paging (ms) |",
  );
  console.log(
    "| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
  );
  for (const { number, cases } of [
    ...rounds,
    { number: "Median", cases: medians },
  ])
    for (const { group, input, loadedRuns, front, back, pagingMs } of cases)
      console.log(
        `| ${number} | ${group} | ${input} | ${loadedRuns} | ${front.frames} | ${front.p95Ms.toFixed(2)} | ${front.maxMs.toFixed(2)} | ${back.frames} | ${back.p95Ms.toFixed(2)} | ${back.maxMs.toFixed(2)} | ${pagingMs?.toFixed(0) ?? "—"} |`,
      );
}

export async function runStreamingTimingVertical({
  root,
  binary,
  bundle,
  native,
  createProvider,
  textSse,
  textSseFromChunks,
}) {
  const roundCount = Number(process.env.METAWORK_STREAMING_TIMING_ROUNDS ?? 3);
  assert.ok(
    roundCount === 1 || roundCount === 3,
    "Streaming timing expects 1 or 3 rounds",
  );
  assert.equal(
    await git(
      root,
      "status",
      "--porcelain",
      "--",
      "frontend",
      "package.json",
      "package-lock.json",
    ),
    "",
    "The current production Renderer requires a clean source tree",
  );
  assertTableParser(
    await readFile(join(root, "package-lock.json"), "utf8"),
    "2.1.2",
  );
  const sourceCommit = await git(root, "rev-parse", "HEAD");
  const cache = join(root, ".zig-cache");
  await mkdir(cache, { recursive: true });
  const stamp = new Date().toISOString();
  const host = {
    build: "automation Debug",
    sha256: createHash("sha256")
      .update(await readFile(binary))
      .digest("hex"),
    agentCore: bundle.manifest.version,
  };
  const currentDist = join(root, "frontend", "dist");
  await verifyFrontendBuild(root);
  const baselineDirectory = await mkdtemp(
    join(cache, "streaming-timing-baseline-"),
  );
  try {
    const historyOnly =
      process.env.METAWORK_STREAMING_TIMING_HISTORY_ONLY === "1";
    const baseline = historyOnly
      ? null
      : await buildBaseline(root, baselineDirectory, sourceCommit);
    const probe = await buildProbe(root);
    const rounds = [];
    for (let number = 1; number <= roundCount; number++) {
      const results = [];
      for (const [group, selectedCases] of [
        ...(historyOnly ? [] : [["A", cases.slice(0, 2)]]),
        ["B", cases.slice(0, historyOnly ? 1 : 2)],
        ["C", [cases[2]]],
        ["D", [cases[3]]],
      ]) {
        const { streams, responses } = prepareResponses(
          selectedCases,
          textSse,
          textSseFromChunks,
        );
        const provider = createProvider(responses);
        console.log(`Round ${number}: starting Renderer ${group}`);
        const samples = await launch({
          binary,
          bundle,
          native,
          probe,
          selectedCases,
          provider,
          renderer: { dist: group === "A" ? baseline.dist : currentDist },
        });
        assert.equal(provider.served, responses.length);
        assert.equal(samples.length, selectedCases.length);
        for (const [index, scenario] of selectedCases.entries()) {
          results.push({
            group,
            ...summarize(scenario, samples[index], streams[index].sent),
          });
        }
      }
      rounds.push({ number, cases: results });
    }
    const medians = summarizeRounds(rounds);
    const evidence = {
      metric: "相邻可见更新间隔",
      platform: {
        os: process.platform,
        release: release(),
        arch: process.arch,
        webview: isWindows ? "WebView2" : "WKWebView",
      },
      host,
      renderers: {
        ...(baseline && {
          A: { sourceCommit, sourceTree: baseline.sourceTree, revertedMerge },
        }),
        B: { sourceCommit },
        C: { sourceCommit },
        D: { sourceCommit },
      },
      provider: { chunkCharacters, chunkIntervalMs },
      startedAt: stamp,
      rounds,
      medians,
    };
    const evidencePath = join(cache, "streaming-timing-evidence.json");
    await writeFile(evidencePath, JSON.stringify(evidence, null, 2) + "\n");
    console.log(evidence.metric);
    printTable(rounds, medians);
    console.log(`Evidence: ${evidencePath}`);
  } finally {
    await rm(baselineDirectory, {
      recursive: true,
      force: true,
      maxRetries: 10,
    });
  }
}
