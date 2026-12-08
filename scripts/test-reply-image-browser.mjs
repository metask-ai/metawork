// node scripts/test-reply-image-browser.mjs <Chrome or Chromium executable>
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { createServer } from "vite";
import { productStateFixture } from "./test-support/product-view-fixture.mjs";
import {
  allocateWebViewTestPort,
  connectTestWebView,
} from "./window-top-resize-paint.mjs";

const executable = process.argv[2];
assert.ok(executable, "Pass the path to a Chromium browser executable");
const snapshot = JSON.parse(
  await readFile(
    "frontend/src/bridge/__fixtures__/workbench-snapshot.fixture",
    "utf8",
  ),
);
const task = snapshot.tasks[0];
task.title = "Image hit test";
const run = task.runs[0];
const reference = {
  id: "scene",
  title: "",
  displayPath: "scene.png",
  generatedImage: true,
  presentationAnchor: { afterOutputCount: 0, presentationOrder: "1" },
};
run.tools = [
  {
    name: "GenerateImage",
    order: "1",
    state: "completed",
    fileRefs: [reference],
  },
];
const server = await createServer({
  root: "frontend",
  server: { port: await allocateWebViewTestPort(), host: "127.0.0.1" },
  logLevel: "error",
  plugins: [
    {
      name: "reply-image-browser-fixture",
      enforce: "pre",
      load(id) {
        if (id.endsWith("/src/bootstrap.ts"))
          return readFile(
            new URL("./fixtures/reply-image-browser.mjs", import.meta.url),
            "utf8",
          );
      },
      configureServer(server) {
        server.middlewares.use("/test-snapshot", (req, res) => {
          const scope = JSON.parse(
            new URL(req.url, "http://localhost").searchParams.get("scope"),
          );
          res.setHeader("Content-Type", "application/json");
          res.end(JSON.stringify(productStateFixture(snapshot, scope)));
        });
      },
    },
  ],
});

const profile = await mkdtemp(path.join(tmpdir(), "reply-image-test-"));
let browser, exited, page;
try {
  await server.listen();
  const origin = new URL(server.resolvedUrls.local[0]).origin;
  const port = await allocateWebViewTestPort();
  browser = spawn(
    executable,
    [
      "--headless",
      "--disable-background-networking",
      "--no-first-run",
      "--remote-debugging-port=" + port,
      "--user-data-dir=" + profile,
      "about:blank",
    ],
    { stdio: "ignore" },
  );
  await once(browser, "spawn");
  exited = once(browser, "exit");
  page = await connectTestWebView(port, {
    origin: new URL("about:blank").origin,
    connectTimeoutMs: 60_000,
  });
  async function waitFor(expression, timeoutMs = 15000) {
    const deadline = Date.now() + timeoutMs;
    do {
      const result = await page.evaluate("Boolean(" + expression + ")");
      if (result) return result;
      await delay(25);
    } while (Date.now() < deadline);
    const pageText = await page.evaluate(
      "document.body.innerText.slice(0, 300)",
    );
    throw new Error(
      "Timed out waiting for " + expression + " on page " + pageText,
    );
  }
  async function click(point, clickCount = 1) {
    for (const type of ["mousePressed", "mouseReleased"]) {
      await page.send("Input.dispatchMouseEvent", {
        type,
        ...point,
        button: "left",
        buttons: type === "mousePressed" ? 1 : 0,
        clickCount,
      });
    }
  }
  const reply = "document.querySelector('.task-stage button.reply-image-open')";
  const panelOpen =
    "document.querySelector('.app-window')?.dataset.rightPanelOpen === 'true'";
  const dialog = "document.querySelector('.media-lightbox')";
  const pointOnReply = `(() => {
    const r = ${reply}.getBoundingClientRect();
    return {x:Math.round(r.left + r.width*0.85), y:Math.round(r.top + r.height/2)};
  })()`;
  for (const { width, doubleClick } of [
    { width: 1440, doubleClick: true },
    { width: 1000, doubleClick: true },
    { width: 1440, doubleClick: false },
  ]) {
    await page.send("Emulation.setDeviceMetricsOverride", {
      width,
      height: 740,
      deviceScaleFactor: 1,
      mobile: false,
    });
    await page.send("Page.navigate", { url: origin });
    await waitFor("document.querySelector('.task-list-item')", 60000);
    await page.evaluate("document.querySelector('.task-list-item').click()");
    await waitFor(reply + "?.querySelector('[data-ready=true]')");
    await page.evaluate(reply + ".scrollIntoView({block:'center'})");
    assert.equal(await page.evaluate(panelOpen), false);
    const point = await page.evaluate(pointOnReply);
    const hit = `document.elementFromPoint(${point.x},${point.y})`;
    assert.ok(await page.evaluate(`${reply}.contains(${hit})`));
    await page.evaluate(`window.clickHits = [];
      window.addEventListener('click', event => window.clickHits.push({
        detail: event.detail, trusted: event.isTrusted,
        onReply: ${reply}.contains(event.target),
        target: event.target.className || event.target.tagName,
      }), true);`);
    await click(point);
    assert.ok(
      await page.evaluate(panelOpen),
      "the first click should open the panel immediately",
    );
    assert.equal(await page.evaluate("Boolean(" + dialog + ")"), false);
    // Wait until layout actually retargets the second physical click.
    await waitFor(`!${reply}.contains(${hit})`);
    if (!doubleClick) {
      await delay(700);
      // For two independent activations of the same thumbnail, the user
      // follows it to its new position after the panel opens.
      await click(await page.evaluate(pointOnReply));
      assert.deepEqual(
        await page.evaluate(
          "window.clickHits.map(hit => [hit.detail, hit.trusted, hit.onReply])",
        ),
        [
          [1, true, true],
          [1, true, true],
        ],
      );
      assert.ok(await page.evaluate(panelOpen));
      assert.equal(await page.evaluate(`Boolean(${dialog})`), false);
      await waitFor(
        `document.querySelector('.task-panel-preview-image-open img[alt="scene.png"]')`,
      );
      console.log(
        "Two independent single clicks on the thumbnail kept scene.png in the panel.",
      );
      continue;
    }
    await click(point, 2);
    const hits = await page.evaluate("window.clickHits");
    assert.deepEqual(
      hits.map(({ detail, trusted, onReply }) => [detail, trusted, onReply]),
      [
        [1, true, true],
        [2, true, false],
      ],
    );
    await waitFor(dialog + "?.querySelector('img[alt=\"scene.png\"]')");
    assert.ok(
      await page.evaluate(`${dialog}.querySelector('img').src ===
      document.querySelector('.task-panel-preview-image-open img').src`),
    );
    await page.send("Input.dispatchKeyEvent", {
      type: "keyDown",
      key: "Escape",
      code: "Escape",
      windowsVirtualKeyCode: 27,
    });
    await page.send("Input.dispatchKeyEvent", {
      type: "keyUp",
      key: "Escape",
      code: "Escape",
      windowsVirtualKeyCode: 27,
    });
    await waitFor(`!${dialog} && document.activeElement === ${reply}`);
    assert.ok(await page.evaluate(panelOpen));
    console.log(
      `${width} × 740 (${point.x},${point.y}): first click opened the panel; second hit ${hits[1].target}, enlarged scene.png; Escape restored focus and kept the panel open.`,
    );
  }
} finally {
  page?.close();
  if (browser?.pid && browser.exitCode === null) {
    browser.kill();
    await exited;
  }
  await server.close();
  await rm(profile, { recursive: true, force: true });
}
