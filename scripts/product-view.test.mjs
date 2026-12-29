import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import {
  newTasksNotSharedReasons,
  processToolKinds,
} from "../frontend/src/contracts/contracts.ts";
import { TaskDetailContractError } from "../frontend/src/contracts/contract-error.ts";
import {
  processToolsFixture,
  withToolSummary,
} from "./test-support/run-tools-fixture.mjs";
import {
  decodeViewScope,
  decodeAppSnapshot,
  decodeRunProcessPage,
} from "../frontend/src/contracts/decode-contracts.ts";

const fixture = JSON.parse(
  readFileSync(
    new URL(
      "../frontend/src/contracts/__fixtures__/product-view.fixture",
      import.meta.url,
    ),
    "utf8",
  ),
);

test("Product view decodes the exact Host fixture without reconstructing missing histories", () => {
  const view = decodeAppSnapshot(fixture);
  assert.equal(view.taskIndex[0].id, "3");
  assert.equal("runs" in view.taskIndex[0], false);
  assert.equal(view.taskPage.task.runs[0].id, "7");
  assert.equal(view.skillManagement.availability, "unavailable");
  assert.equal(view.mcp, null);
  assert.equal(view.scheduledTasks, null);
});

test("Product view takes every word the Host has about new Tasks being shared or not", () => {
  const written = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/shared-folder.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  for (const told of written) {
    const view = decodeAppSnapshot({
      ...fixture,
      context: { ...fixture.context, ...told },
    });
    for (const field of ["newTasksShared", "newTasksNotShared"])
      assert.deepEqual(view[field], told[field]);
  }
  assert.deepEqual(
    [
      ...new Set(
        written.flatMap((told) => told.newTasksNotShared?.reason ?? []),
      ),
    ].sort(),
    [...newTasksNotSharedReasons].sort(),
  );
});

test("Product view takes from the Host that nobody can tell whether the history was saved", () => {
  const told = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/history-unconfirmed.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  const { capabilities } = decodeAppSnapshot({
    ...fixture,
    context: {
      ...fixture.context,
      capabilities: { ...fixture.context.capabilities, ...told },
    },
  });
  assert.deepEqual(
    Object.fromEntries(
      Object.keys(told).map((name) => [name, capabilities[name]]),
    ),
    told,
  );
});

test("Product view says why new Tasks are not shared only when the Host does", () => {
  assert.equal("newTasksNotShared" in decodeAppSnapshot(fixture), false);
  const told = (value) =>
    decodeAppSnapshot({
      ...fixture,
      context: { ...fixture.context, newTasksNotShared: value },
    }).newTasksNotShared;
  for (const value of [
    { reason: "metacodes_elsewhere", path: "/other/sessions" },
    { reason: "metacodes_fell_back", path: null },
    { reason: "network_path", path: "/share/sessions" },
    { reason: "confirming", path: "/slow/sessions" },
    { reason: "unconfirmed", path: null },
    { reason: "directory_missing", path: "/drive/sessions" },
    { reason: "cannot_open", path: "/home/u/.metask/sessions" },
    { reason: "not_absolute", path: "sessions" },
    { reason: "overlaps_metawork", path: "/data/sessions" },
    { reason: "path_unusable", path: null },
    { reason: "no_home", path: null },
  ])
    assert.deepEqual(told(value), value);
  for (const value of [
    null,
    { reason: "unresolved", path: null },
    { reason: "network_path", path: "" },
    { reason: "network_path" },
  ])
    assert.throws(() => told(value), /newTasksNotShared/);
});

test("Product view says where new Tasks are shared, and never beside a reason why they are not", () => {
  assert.equal("newTasksShared" in decodeAppSnapshot(fixture), false);
  const told = (context) =>
    decodeAppSnapshot({
      ...fixture,
      context: { ...fixture.context, ...context },
    });
  for (const newTasksShared of [
    { path: "/home/u/.metask/sessions" },
    { path: null },
  ])
    assert.deepEqual(told({ newTasksShared }).newTasksShared, newTasksShared);
  for (const newTasksShared of [null, {}, { path: "" }])
    assert.throws(() => told({ newTasksShared }), /newTasksShared/);
  assert.throws(
    () =>
      told({
        newTasksShared: { path: null },
        newTasksNotShared: { reason: "no_home", path: null },
      }),
    /either shared or not/,
  );
});

test("Product view says of the shared folder only that it may come, or not in this run", () => {
  assert.equal("sharedFolder" in decodeAppSnapshot(fixture), false);
  const told = (value) =>
    decodeAppSnapshot({
      ...fixture,
      context: { ...fixture.context, sharedFolder: value },
    }).sharedFolder;
  for (const value of ["confirming", "not_this_run"])
    assert.equal(told(value), value);
  for (const value of [null, "usable", ""])
    assert.throws(() => told(value), /sharedFolder/);
});

test("process groups accept every Host tool kind, including ManageMcp in flight", () => {
  const { kinds, segment } = processToolsFixture;
  const view = structuredClone(fixture);
  const process = view.taskPage.task.runs[0].process;
  process.segments = [segment];
  assert.deepEqual(
    decodeAppSnapshot(view).taskPage.task.runs[0].process.segments,
    [segment],
  );
  assert.deepEqual(new Set(processToolKinds), new Set(Object.values(kinds)));
  for (const [name, kind] of Object.entries(kinds)) {
    const { process: summary } = withToolSummary({
      tools: [{ name, state: "running", fileRefs: [] }],
    });
    process.segments = summary.segments;
    const [group] =
      decodeAppSnapshot(view).taskPage.task.runs[0].process.segments;
    assert.deepEqual(group.tools, { [kind]: 1 });
    assert.equal(group.lastTool.kind, kind);
    assert.equal(group.running.kind, kind);
  }
  process.segments = [{ ...segment, tools: { future_tool: 2 } }];
  assert.throws(() => decodeAppSnapshot(view), /unexpected value for enum/);
});

test("a connector's calls decode with the names the Host kept for them", () => {
  const { segment, connectorSegment, connectorTool } = processToolsFixture;
  const view = structuredClone(fixture);
  const { process } = view.taskPage.task.runs[0];
  const decode = (value) => {
    process.segments = [value];
    return decodeAppSnapshot(view).taskPage.task.runs[0].process.segments[0];
  };
  assert.deepEqual(decode(connectorSegment), connectorSegment);
  for (const entry of ["lastTool", "running"]) {
    const { connectorNamespace: ignored, ...without } = connectorSegment[entry];
    assert.throws(() => decode({ ...connectorSegment, [entry]: without }));
    assert.throws(() =>
      decode({
        ...connectorSegment,
        [entry]: { ...connectorSegment[entry], connectorNamespace: "" },
      }),
    );
    // Only a connector's tool has one.
    assert.throws(() =>
      decode({
        ...segment,
        [entry]: { ...segment[entry], connectorNamespace: "demo" },
      }),
    );
  }
  process.segments = [];

  const page = (entry) =>
    decodeRunProcessPage(
      {
        generation: "1",
        requestId: "1",
        state: "ready",
        securityEpoch: "1",
        revision: "1",
        total: "1",
        entries: [entry],
        nextAfterOrder: null,
      },
      "0",
    ).entries[0];
  assert.deepEqual(page(connectorTool), connectorTool);
  const unnamed = { ...connectorTool, mcpToolName: null };
  assert.deepEqual(page(unnamed), unnamed);
  for (const field of ["mcpToolName", "connectorNamespace"]) {
    const { [field]: ignored, ...without } = connectorTool;
    assert.throws(() => page(without));
    assert.throws(() => page({ ...connectorTool, [field]: "" }));
    assert.throws(() => page({ ...connectorTool, [field]: 1 }));
  }

  // The names the calls are shown under come with every page.
  const connectors = [
    { namespace: "demo", displayName: "MW310QA" },
    { namespace: "files", displayName: "MW310QA" },
  ];
  view.context.mcpConnectors = connectors;
  const decoded = decodeAppSnapshot(view);
  assert.equal(decoded.mcp, null);
  assert.deepEqual(decoded.mcpConnectors, connectors);
  for (const invalid of [
    undefined,
    null,
    {},
    [{ namespace: "demo" }],
    [{ namespace: "demo", displayName: "" }],
    [{ namespace: "", displayName: "Demo" }],
    [{ namespace: "demo", displayName: "Demo", id: "server-1" }],
    [connectors[0], connectors[0]],
  ]) {
    view.context.mcpConnectors = invalid;
    assert.throws(() => decodeAppSnapshot(view), JSON.stringify(invalid));
  }
});

test("archived reply time decodes from the Host summary and requires an archived task", () => {
  const archived = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/archived-task-summary.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  const view = structuredClone(fixture);
  view.taskIndex.push(archived);
  assert.equal(
    decodeAppSnapshot(view).taskIndex.at(-1).lastReplyAtUnixMs,
    "1000",
  );
  for (const invalid of ["0", "8640000000000001", 1000, null]) {
    assert.throws(() =>
      decodeAppSnapshot({
        ...view,
        taskIndex: [
          ...fixture.taskIndex,
          { ...archived, lastReplyAtUnixMs: invalid },
        ],
      }),
    );
  }
  archived.archived = false;
  assert.throws(
    () => decodeAppSnapshot(view),
    /invalid archived reply timestamp/,
  );
});

test("Product view rejects mixed commits, wrong associations and malformed pages", () => {
  for (const mutate of [
    (view) => {
      view.context.revision = "1";
    },
    (view) => {
      view.scope.taskId = "4";
    },
    (view) => {
      view.taskPage.beforeRunId = "9";
    },
    (view) => {
      view.taskPage.runManifest = [];
    },
    (view) => {
      view.taskPage.runManifest.push(view.taskPage.runManifest[0]);
    },
    (view) => {
      view.taskPage.runManifest[0].phase = "queued";
    },
    (view) => {
      view.taskIndex[0].title = "different commit";
    },
    (view) => {
      view.taskIndex.push(view.taskIndex[0]);
    },
    (view) => {
      view.taskPage.nextBeforeRunId = "7";
    },
    (view) => {
      view.management.kind = "mcp";
    },
    (view) => {
      view.taskIndex[0].runs = [];
    },
  ]) {
    const candidate = structuredClone(fixture);
    mutate(candidate);
    assert.throws(() => decodeAppSnapshot(candidate));
  }
});

test("Run manifest carries the Run's own submission time and a bounded folded excerpt", () => {
  const entry = decodeAppSnapshot(fixture).taskPage.runManifest[0];
  assert.equal(entry.excerpt, "inspect");
  assert.equal(entry.submittedAtUnixMs, null);
  const accept = (mutate) => {
    const view = structuredClone(fixture);
    mutate(view);
    return decodeAppSnapshot(view).taskPage.runManifest[0];
  };
  assert.equal(
    accept((view) => {
      view.taskPage.runManifest[0].excerpt = null;
    }).excerpt,
    null,
  );
  assert.equal(
    accept((view) => {
      view.taskPage.runManifest[0].excerpt = "汉".repeat(60);
    }).excerpt,
    "汉".repeat(60),
  );
  assert.equal(
    accept((view) => {
      view.taskPage.runManifest[0].submittedAtUnixMs = "1700000000000";
      view.taskPage.task.runs[0].submittedAtUnixMs = "1700000000000";
    }).submittedAtUnixMs,
    "1700000000000",
  );
  for (const [mutate, reason] of [
    [
      (view) => {
        view.taskPage.runManifest[0].excerpt = `${"汉".repeat(60)}a`;
      },
      /excerpt/,
    ],
    [
      (view) => {
        view.taskPage.runManifest[0].excerpt = "two\nlines";
      },
      /excerpt/,
    ],
    [
      (view) => {
        view.taskPage.runManifest[0].excerpt = 7;
      },
      /excerpt/,
    ],
    [
      (view) => {
        delete view.taskPage.runManifest[0].excerpt;
      },
      /runManifest/,
    ],
    [
      (view) => {
        view.taskPage.runManifest[0].preview = "inspect";
      },
      /runManifest/,
    ],
    [
      (view) => {
        delete view.taskPage.runManifest[0].submittedAtUnixMs;
      },
      /runManifest/,
    ],
    [
      (view) => {
        view.taskPage.runManifest[0].submittedAtUnixMs = "0";
        view.taskPage.task.runs[0].submittedAtUnixMs = "0";
      },
      /submittedAtUnixMs/,
    ],
    [
      (view) => {
        view.taskPage.runManifest[0].submittedAtUnixMs = "1700000000000";
      },
      /disagrees with its manifest/,
    ],
  ]) {
    const view = structuredClone(fixture);
    mutate(view);
    assert.throws(() => decodeAppSnapshot(view), reason);
  }
});

test("a history page Run keeps completed MCP groups and must carry its manifest submission time", () => {
  const view = structuredClone(fixture);
  const older = {
    ...structuredClone(view.taskPage.task.runs[0]),
    id: "6",
    phase: "completed",
    activity: null,
    submittedAtUnixMs: "1700000000000",
    terminal: {
      outcome: "completed",
      cause: null,
      diagnosticDisposition: "absent",
      recordingIncomplete: false,
      feedback: {
        guidance: "none",
        reason: null,
      },
      environmentFault: null,
      modelError: null,
      executionLoss: null,
    },
  };
  older.process.segments = [
    { ...processToolsFixture.segment, runningCount: 0, running: null },
  ];
  view.taskPage.runManifest.unshift({
    ...structuredClone(view.taskPage.runManifest[0]),
    id: "6",
    phase: "completed",
    submittedAtUnixMs: "1700000000000",
    excerpt: "earlier",
    terminal: structuredClone(older.terminal),
  });
  // One Run per page: the current page holds Run 7, the history page Run 6.
  view.scope.runLimit = 1;
  view.scope.beforeRunId = "7";
  view.taskPage.nextBeforeRunId = "7";
  view.historyPage = { beforeRunId: "7", nextBeforeRunId: null, runs: [older] };
  const decoded = decodeAppSnapshot(view).historyPage.runs[0];
  assert.equal(decoded.submittedAtUnixMs, "1700000000000");
  assert.deepEqual(decoded.process.segments, older.process.segments);
  const corrupt = structuredClone(view);
  corrupt.historyPage.runs[0].process.segments[0].tools = { future_tool: 2 };
  assert.throws(
    () => decodeAppSnapshot(corrupt, view.scope),
    TaskDetailContractError,
  );
  const badManifest = structuredClone(view);
  badManifest.taskPage.runManifest[0].excerpt = "two\nlines";
  assert.throws(() => decodeAppSnapshot(badManifest), TaskDetailContractError);
  for (const candidate of [view, corrupt, badManifest]) {
    candidate.taskPage.runManifest[0].submittedAtUnixMs = "1700000000009";
    assert.throws(
      () => decodeAppSnapshot(candidate),
      (error) =>
        !(error instanceof TaskDetailContractError) &&
        /history Run manifest mismatch/.test(error.message),
    );
  }
  corrupt.historyPage.runs[0].id = "5";
  assert.throws(
    () => decodeAppSnapshot(corrupt),
    (error) =>
      !(error instanceof TaskDetailContractError) &&
      /missing or unexpected Run page/.test(error.message),
  );
});

test("Product consumer scope is closed and bounded", () => {
  for (const scope of [
    {},
    { ...fixture.scope, taskId: "0" },
    { ...fixture.scope, taskId: null, beforeRunId: "7" },
    { ...fixture.scope, runLimit: 5 },
    { ...fixture.scope, runLimit: 1.5 },
    { ...fixture.scope, management: "all" },
    { ...fixture.scope, fields: ["tasks"] },
  ])
    assert.throws(() => decodeViewScope(scope));
});

test("Product view rejects invalid safety epochs and missing or misassociated history", () => {
  for (const mutate of [
    (view) => {
      view.securityEpoch = "0";
    },
    (view) => {
      view.securityEpoch = "01";
    },
    (view) => {
      view.securityEpoch = 1;
    },
    (view) => {
      view.scope.beforeRunId = "7";
    },
    (view) => {
      view.historyPage = { beforeRunId: "7", nextBeforeRunId: null, runs: [] };
    },
    (view) => {
      view.scope.beforeRunId = "7";
      view.historyPage = { beforeRunId: "8", nextBeforeRunId: null, runs: [] };
    },
  ]) {
    const view = structuredClone(fixture);
    mutate(view);
    assert.throws(() => decodeAppSnapshot(view));
  }
  const empty = structuredClone(fixture);
  empty.scope.beforeRunId = "7";
  empty.historyPage = { beforeRunId: "7", nextBeforeRunId: null, runs: [] };
  const decoded = decodeAppSnapshot(empty);
  assert.equal(decoded.taskPage.task.currentRunId, "7");
  assert.equal(decoded.taskPage.task.runs[0].id, "7");
  assert.deepEqual(decoded.historyPage.runs, []);
});

const runOutput = JSON.parse(
  readFileSync(
    new URL(
      "../frontend/src/contracts/__fixtures__/run-output.fixture",
      import.meta.url,
    ),
    "utf8",
  ),
);

test("an output keeps the name its reply knows it by, as the Host writes it after later turns renamed it", () => {
  const renamed = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/renamed-outputs.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  const decode = (outputs) => {
    const value = structuredClone(fixture);
    value.taskPage.task.runs[0].outputs = outputs;
    return decodeAppSnapshot(value).taskPage.task.runs[0].outputs;
  };
  for (const outputs of Object.values(renamed))
    assert.deepEqual(decode(outputs), outputs);
  const [output] = renamed["7"];
  for (const change of [
    { replyPath: "../report.md" },
    { replyPath: "" },
    { replyPath: null },
    { replyPath: output.displayPath },
    { displayPath: "", redacted: true, contentVersion: null },
  ])
    assert.throws(() => decode([{ ...output, ...change }]));
});

test("Output wire consumes only bounded trusted metadata and rejects path authority", () => {
  const value = structuredClone(fixture);
  value.taskPage.task.runs[0].outputs = [structuredClone(runOutput)];
  const decoded = decodeAppSnapshot(value).taskPage.task.runs[0].outputs;
  assert.deepEqual(decoded, [runOutput]);
  for (const mutate of [
    (row) => {
      row.id = "0".repeat(32);
    },
    (row) => {
      row.id = "AB".repeat(16);
    },
    (row) => {
      row.id = "1";
    },
    (row) => {
      row.displayPath = "C:/secret.docx";
    },
    (row) => {
      row.displayPath = "../secret.docx";
    },
    (row) => {
      row.displayPath = "a//b";
    },
    (row) => {
      row.displayPath = "报告".repeat(100);
    },
    (row) => {
      row.displayPath = "line\nbreak";
    },
    (row) => {
      row.sizeBytes = 42;
    },
    (row) => {
      row.sizeBytes = "01";
    },
    (row) => {
      row.sizeBytes = "18446744073709551616";
    },
    (row) => {
      row.redacted = true;
    },
    (row) => {
      row.locator = "secret.docx";
    },
    (row) => {
      delete row.contentVersion;
    },
    (row) => {
      row.contentVersion = null;
    },
    (row) => {
      row.contentVersion = "02".repeat(32);
    },
    (row) => {
      row.sha256 = "fake";
    },
  ]) {
    const bad = structuredClone(value);
    mutate(bad.taskPage.task.runs[0].outputs[0]);
    assert.throws(() => decodeAppSnapshot(bad));
  }
  const duplicate = structuredClone(value);
  duplicate.taskPage.task.runs[0].outputs.push(structuredClone(runOutput));
  assert.throws(() => decodeAppSnapshot(duplicate));
  // The Host's bound: 64 presented or added, and 64 generated.
  const outputs = (length) =>
    Array.from({ length }, (_, i) => ({
      ...runOutput,
      id: (i + 1).toString(16).padStart(32, "0"),
    }));
  const full = structuredClone(value);
  full.taskPage.task.runs[0].outputs = outputs(128);
  assert.equal(
    decodeAppSnapshot(full).taskPage.task.runs[0].outputs.length,
    128,
  );
  const over = structuredClone(value);
  over.taskPage.task.runs[0].outputs = outputs(129);
  assert.throws(() => decodeAppSnapshot(over));
  const hidden = structuredClone(value);
  delete hidden.taskPage.task.runs[0].outputs[0].open;
  Object.assign(hidden.taskPage.task.runs[0].outputs[0], {
    displayPath: "",
    redacted: true,
    sizeBytes: "18446744073709551615",
    contentVersion: null,
  });
  assert.equal(
    decodeAppSnapshot(hidden).taskPage.task.runs[0].outputs[0].sizeBytes,
    "18446744073709551615",
  );
  const missing = structuredClone(value);
  delete missing.taskPage.task.runs[0].outputs;
  assert.throws(() => decodeAppSnapshot(missing));
});

test("an output says where the Host opens it, for a Run and for the conversation alike", () => {
  const value = structuredClone(fixture);
  const task = value.taskPage.task;
  const runId = task.runs[0].id;
  const set = (open) => {
    const row = structuredClone(runOutput);
    delete row.open;
    if (open !== undefined) row.open = open;
    task.runs[0].outputs = [row];
    task.conversationOutputs = [{ ...row, runId }];
  };
  for (const open of ["browser", "default_app", undefined]) {
    set(open);
    const decoded = decodeAppSnapshot(value).taskPage.task;
    for (const output of [
      decoded.runs[0].outputs[0],
      decoded.conversationOutputs[0],
    ]) {
      assert.equal(output.open, open);
      assert.equal(Object.hasOwn(output, "open"), open !== undefined);
    }
  }
  for (const open of ["office", "", true, null]) {
    set(open);
    assert.throws(() => decodeAppSnapshot(value));
    task.runs[0].outputs[0].open = "browser";
    assert.throws(() => decodeAppSnapshot(value));
  }
  // A hidden path has nothing to open.
  set("default_app");
  for (const row of [task.runs[0].outputs[0], task.conversationOutputs[0]])
    Object.assign(row, { displayPath: "", redacted: true });
  assert.throws(() => decodeAppSnapshot(value));
  for (const field of ["officeOutputsOpen", "browserOutputsOpen"]) {
    set("browser");
    const old = structuredClone(value);
    old.taskPage.task[field] = true;
    assert.throws(() => decodeAppSnapshot(old));
  }
});

test("the conversation lists each output once per path, whatever made it", () => {
  const value = structuredClone(fixture);
  const task = value.taskPage.task;
  const runId = task.runs[0].id;
  const generated = {
    ...structuredClone(runOutput),
    id: "02".repeat(16),
    runId,
    displayPath: "generated-images/sky.png",
    kind: "image",
  };
  const delivered = { ...structuredClone(runOutput), runId };
  const list = (...rows) => {
    const copy = structuredClone(value);
    copy.taskPage.task.conversationOutputs = rows;
    return copy;
  };
  const decoded = decodeAppSnapshot(list(generated, delivered)).taskPage.task;
  assert.deepEqual(decoded.conversationOutputs[0], generated);
  assert.deepEqual(decoded.conversationOutputs[1], delivered);
  // Media generated before every output was read: no bytes to check.
  const video = {
    ...generated,
    kind: "video",
    sizeBytes: null,
    contentVersion: null,
  };
  delete video.open;
  assert.deepEqual(
    decodeAppSnapshot(list(video)).taskPage.task.conversationOutputs,
    [video],
  );
  const hidden = { ...video, displayPath: "", redacted: true };
  assert.deepEqual(
    decodeAppSnapshot(list(hidden, { ...hidden, id: "03".repeat(16) })).taskPage
      .task.conversationOutputs.length,
    2,
  );
  for (const rows of [
    // Not the Host's kinds or fields, or not a Run of this Task.
    [{ ...generated, kind: "document" }],
    [{ ...generated, generated: "image" }],
    [{ ...generated, fileReferenceId: "file-3-1-4-1" }],
    [{ ...generated, kind: "file", sizeBytes: null, contentVersion: null }],
    [{ ...generated, contentVersion: null }],
    [{ ...hidden, contentVersion: generated.contentVersion }],
    [{ ...generated, runId: "999" }],
    [{ ...generated, displayPath: "../sky.png" }],
    [{ ...hidden, open: "default_app" }],
    [{ ...hidden, displayPath: "generated-images/sky.png" }],
    // One path, one entry; one identity, one entry.
    [generated, { ...generated, displayPath: "generated-images/other.png" }],
    [generated, { ...delivered, displayPath: generated.displayPath }],
  ])
    assert.throws(() => decodeAppSnapshot(list(...rows)), JSON.stringify(rows));
});
test("Product bounded Host search shares Native wire and rejects oversized or stale pages", () => {
  const page = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/search-page.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  const value = structuredClone(fixture);
  Object.assign(value.scope, {
    search: true,
    searchQuery: "inspect",
    searchCursor: null,
  });
  value.searchIndex = page;
  assert.equal(
    decodeAppSnapshot(value).searchIndex.results[0].detail,
    "inspect",
  );
  for (const mutate of [
    (v) => (v.searchIndex.results[0].detail = "界".repeat(171)),
    (v) =>
      (v.searchIndex.results = Array.from({ length: 51 }, (_, i) => ({
        ...page.results[0],
        part: String(i),
      }))),
    (v) => (v.searchIndex.stale = true),
    (v) => (v.searchIndex.results[0].kind = "raw_tool"),
    (v) => (v.searchIndex.results[0].part = "18446744073709551616"),
    (v) => (v.scope.searchQuery = "界".repeat(86)),
    (v) =>
      (v.scope.searchCursor = {
        revision: "0",
        securityEpoch: "1",
        task: "0",
        run: "0",
        part: "0",
        offset: "0",
      }),
  ]) {
    const bad = structuredClone(value);
    mutate(bad);
    assert.throws(() => decodeAppSnapshot(bad));
  }
  const cursor = {
    revision: "2",
    securityEpoch: "2",
    task: "0",
    run: "1",
    part: "0",
    offset: "65536",
  };
  const working = structuredClone(value);
  working.searchIndex = { stale: false, results: [], nextCursor: cursor };
  assert.equal(
    decodeAppSnapshot(working).searchIndex.nextCursor.offset,
    "65536",
  );
  working.scope.searchCursor = cursor;
  assert.throws(() => decodeAppSnapshot(working));
});
