import assert from "node:assert/strict";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";
import { build } from "vite";

import { releaseCsp } from "../frontend/csp.mjs";
import { verifyFrontendBuild } from "./verify-frontend-build.mjs";

async function frontendBuildFixture(t, css) {
  const root = await mkdtemp(path.join(tmpdir(), "metawork-frontend-build-"));
  t.after(() => rm(root, { recursive: true, force: true }));
  const assetsPath = path.join(root, "frontend", "dist", "assets");
  await mkdir(assetsPath, { recursive: true });
  await writeFile(
    path.join(root, "frontend", "dist", "index.html"),
    `<meta http-equiv="Content-Security-Policy" content="${releaseCsp}">`,
  );
  await writeFile(path.join(assetsPath, "index.css"), css);
  return root;
}

test("production CSS accepts the current responsive contract", async (t) => {
  const root = await frontendBuildFixture(
    t,
    "@media (max-width:819px){}@media (max-width:619px){}@media (max-width:560px){}",
  );
  await assert.doesNotReject(verifyFrontendBuild(root));
});

test("the retired 1100px query cannot replace the 619px contract", async (t) => {
  const root = await frontendBuildFixture(
    t,
    "@media (max-width:1100px){}@media (max-width:819px){}@media (max-width:560px){}",
  );
  await assert.rejects(verifyFrontendBuild(root), /missing the 619px/u);
});

test("a new production chunk needs a Host-recognized error location", async (t) => {
  const root = await frontendBuildFixture(t, "");
  await writeFile(
    path.join(root, "frontend/dist/assets/new-main-ABCdef12.js"),
    "",
  );
  await assert.rejects(
    verifyFrontendBuild(root),
    /Unregistered Renderer chunk: new-main/,
  );
});

test("no build shows the pages that only development does", async () => {
  const app = path.resolve("frontend/src/app/App.tsx");
  const [{ output }] = await build({
    configFile: false,
    logLevel: "silent",
    build: {
      write: false,
      minify: false,
      lib: { entry: app, formats: ["es"] },
      rolldownOptions: { external: (id) => path.resolve(id) !== app },
    },
  });
  assert.match(output[0].code, /"scheduled-tasks",\s*"scheduled\.title"/u);
  assert.doesNotMatch(output[0].code, /"knowledge\.title",\s*"book"/u);
});

test("the component for Office documents is never fetched with the interface", async (t) => {
  const responsive =
    "@media (max-width:819px){}@media (max-width:619px){}@media (max-width:560px){}";
  const build = async (files) => {
    const root = await frontendBuildFixture(t, responsive);
    const dist = path.join(root, "frontend/dist");
    await writeFile(
      path.join(dist, "index.html"),
      `<meta http-equiv="Content-Security-Policy" content="${releaseCsp}"><script type="module" src="/assets/main-ABCdef12.js"></script>`,
    );
    for (const [name, source] of Object.entries({
      "office-preview-ABCdef12.js": "export const a=1",
      ...files,
    }))
      await writeFile(path.join(dist, "assets", name), source);
    return root;
  };
  await assert.doesNotReject(
    verifyFrontendBuild(
      await build({
        "main-ABCdef12.js":
          'import{a}from"./index-ABCdef12.js";const b=()=>import("./office-preview-ABCdef12.js")',
        "index-ABCdef12.js": "export const a=1",
      }),
    ),
  );
  // Directly, for its effect alone, or through another file.
  for (const files of [
    { "main-ABCdef12.js": 'import{a}from"./office-preview-ABCdef12.js"' },
    { "main-ABCdef12.js": 'import"./office-preview-ABCdef12.js"' },
    {
      "main-ABCdef12.js": 'import{a}from"./index-ABCdef12.js"',
      "index-ABCdef12.js": 'export{a}from"./office-preview-ABCdef12.js"',
    },
  ])
    await assert.rejects(
      verifyFrontendBuild(await build(files)),
      /office-preview-ABCdef12\.js at every start/u,
    );
  await assert.rejects(
    verifyFrontendBuild(
      await build({
        "main-ABCdef12.js": "",
        "render-worker-x-ABCdef12.mjs": "",
      }),
    ),
    /unused Office render worker/u,
  );
});
