import { readFileSync } from "node:fs";

import { decodeAppSnapshot } from "../../frontend/src/contracts/decode-contracts.ts";
import { productViewFixture } from "./product-view-fixture.mjs";

const fixtures = new URL(
  "../../frontend/src/contracts/__fixtures__/",
  import.meta.url,
);

/** What the Host writes: its own tests compare this file with that. */
export function hostFixture(name) {
  return JSON.parse(readFileSync(new URL(`${name}.fixture`, fixtures), "utf8"));
}

/** `fields` of the open Task as the App has them: read by the decoder of the
 * real connection, from a view of the Host's. `atRest`: of a Task nothing goes
 * on in. */
export function decodedTaskFields(fields, { atRest = false } = {}) {
  const snapshot = hostFixture("app-snapshot");
  if (atRest)
    Object.assign(snapshot.tasks[0], {
      runs: [],
      activeOperation: null,
      currentRunId: "0",
      currentRunPhase: null,
      pendingUi: null,
    });
  const view = productViewFixture(snapshot);
  Object.assign(view.taskPage.task, structuredClone(fields));
  const { task } = decodeAppSnapshot(view).taskPage;
  return Object.fromEntries(
    Object.keys(fields).map((name) => [name, task[name]]),
  );
}
