import { decodeAppSnapshot as decodeScopedSnapshot } from "../frontend/src/contracts/decode-contracts.ts";
import { productViewFixture } from "./test-support/product-view-fixture.mjs";
import {
  decodedTaskFields,
  hostFixture,
} from "./test-support/host-fixture.mjs";
import {
  initialViewScope,
  modelErrorCategories,
  sharedStates,
} from "../frontend/src/contracts/contracts.ts";
import {
  decodeProductStateFixture as decodeAppSnapshot,
  decodeRunToolsFixture,
} from "./test-support/decode-product-state-fixture.mjs";
import {
  decodeDeleteInputResult,
  decodeStopInputResult,
  decodeExecutionRestartResult,
  decodeInsertInputResult,
  decodeInterruptInputResult,
  decodeSendInputResult,
  decodeWithdrawInputResult,
} from "../frontend/src/contracts/decode-contracts.ts";
import {
  decodeScheduledTasksPermissionPresentation,
  decodeScheduledTasksToolResult,
} from "../frontend/src/contracts/scheduled-tasks-tool.ts";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { runFileReferenceLinks } from "../frontend/src/stores/run-file-references.ts";

test("App revokes turn reader wake before stopping the platform relay", () => {
  const source = readFileSync(
    new URL("../src/app.zig", import.meta.url),
    "utf8",
  );
  const start = source.indexOf("fn stop(context: *anyopaque");
  const end = source.indexOf("fn closeAfterRunner", start);
  assert.ok(start >= 0 && end > start);
  const stop = source.slice(start, end);
  const revoke = stop.indexOf("control.revokeTurnStartWake()");
  const relayStop = stop.indexOf("defer self.platform.stop(native_runtime)");
  assert.ok(revoke >= 0 && relayStop > revoke);
  assert.ok(
    source.indexOf("initialized.finishTurnStartAfterLink()", end) > end,
  );
});

test("archiving and deleting a Task prune turn readers before another deadline", () => {
  const source = readFileSync(
    new URL("../src/product/control/runtime.zig", import.meta.url),
    "utf8",
  );
  const archive = source.slice(
    source.indexOf("pub fn setTaskArchived("),
    source.indexOf("pub fn markTaskCompletionSeen("),
  );
  const deletion = source.slice(
    source.indexOf("pub fn deleteTask("),
    source.indexOf("pub fn currentRevision("),
  );
  for (const action of [archive, deletion]) {
    assert.match(action, /self\.pruneTurnStartWaits\(\)/);
    assert.match(action, /self\.rearmTurnStartTimerNoFail\(\)/);
  }
});

import {
  assertDisconnected,
  decodeAccountCommandResult,
  decodeExecutionCommandResult,
  decodeProviderCreateResult,
  assertSignalAcknowledged,
  assertTaskArchived,
  assertTaskFlag,
  decodeHostSignalEvent,
  decodePingResponse,
  decodeHandoffSessions,
  decodeHandoffReceipt,
  assertHandoffSaved,
  decodeTaskCreateResult,
  decodeTaskProjectResult,
  decodeTaskPinnedResult,
  decodeProjectPinResult,
  decodeTaskCompactResult,
  decodeTaskModelSelectionResult,
  decodeTaskRestoreResult,
  decodeTaskRunResult,
  decodeTaskCompletionSeenResult,
  decodeSkillScope,
  decodeSkillDetailResult,
  decodeSkillExportResult,
  decodeSkillImportPreview,
  decodeSkillMutationResult,
  decodeMcpMutationResult,
  decodeMcpInstallation,
  decodeMcpCreateResult,
  decodeMcpRefreshResult,
  decodeFilePreview,
  decodeAttachmentChooseResult,
  decodeAttachmentReleaseResult,
  decodeAutomaticWorkspaceRootMutationResult,
} from "../frontend/src/contracts/decode-contracts.ts";

const fixture = JSON.parse(
  readFileSync(
    new URL(
      "../frontend/src/contracts/__fixtures__/app-snapshot.fixture",
      import.meta.url,
    ),
    "utf8",
  ),
);

test("a reply names the files the Host places in the Workspace, and no name that is not one of them", () => {
  const read = (name) =>
    JSON.parse(
      readFileSync(
        new URL(
          `../frontend/src/contracts/__fixtures__/${name}.fixture`,
          import.meta.url,
        ),
        "utf8",
      ),
    );
  const view = read("product-view");
  const run = view.taskPage.task.runs[0];
  run.fileReferences = read("run-file-links");
  const links = runFileReferenceLinks(
    decodeScopedSnapshot(view).taskPage.task.runs[0],
  );
  assert.deepEqual(
    Object.fromEntries([...links].map(([name, { path }]) => [name, path])),
    {
      "图表.md": "docs/图表.md",
      "./图表.md": "docs/图表.md",
      "100%25.md": "100%25.md",
      "./100%25.md": "100%25.md",
      "报告#2.md": "docs/报告#2.md",
      "docs/报告#2.md": "docs/报告#2.md",
      "./docs/报告#2.md": "docs/报告#2.md",
    },
  );
  // A file outside opens nothing, and still takes its name from one inside.
  run.fileReferences.links.push({
    id: "inside",
    title: "",
    displayPath: "docs/外部.md",
    path: "docs/外部.md",
  });
  const shared = runFileReferenceLinks(
    decodeScopedSnapshot(view).taskPage.task.runs[0],
  );
  assert.equal(shared.has("外部.md"), false);
  assert.equal(shared.get("docs/外部.md").path, "docs/外部.md");
  delete run.fileReferences.links[0].path;
  assert.throws(() => decodeScopedSnapshot(view), /missing \(1\): path/);
});

test("MCP installation operations are strict safe facts with terminal history", () => {
  const operation = {
    serverId: "mcp-01234567890123456789",
    taskId: "3",
    runId: "7",
    revision: "2",
    desiredGeneration: "9",
    displayName: "Installed MCP",
    phase: "ready",
    failure: null,
    authorizationFailure: null,
    targetOrigin: "https://target.example",
    command: null,
    canCancel: false,
    missingCredentials: [],
  };
  assert.deepEqual(
    decodeMcpInstallation({ operations: [operation], notice: null })
      .operations[0],
    operation,
  );
  for (const patch of [
    { request: "private" },
    { credentialRef: "private" },
    { endpoint: "private" },
    { revision: "0" },
    { phase: "proposal_submitted" },
    { failure: "timeout" },
  ]) {
    assert.throws(
      () =>
        decodeMcpInstallation({
          operations: [{ ...operation, ...patch }],
          notice: null,
        }),
      /Invalid Host contract/,
    );
  }
});

test("MCP authorization failure detail is bounded display text tied to its failure", () => {
  const authorizationFailure = {
    step: "token_exchange",
    reason: "oauth_error",
    httpStatus: 400,
    error: "invalid_grant",
    errorDescription: "Authorization code expired",
  };
  const operation = {
    serverId: "mcp-01234567890123456789",
    taskId: "3",
    runId: "7",
    revision: "2",
    desiredGeneration: "9",
    displayName: "Suno",
    phase: "failed",
    failure: "authorization_failed",
    authorizationFailure,
    targetOrigin: "https://api.suno.com",
    command: null,
    canCancel: false,
    missingCredentials: [],
  };
  assert.deepEqual(
    decodeMcpInstallation({ operations: [operation], notice: null })
      .operations[0],
    operation,
  );
  const withoutRemoteText = {
    ...authorizationFailure,
    httpStatus: null,
    error: null,
    errorDescription: null,
  };
  assert.deepEqual(
    decodeMcpInstallation({
      operations: [{ ...operation, authorizationFailure: withoutRemoteText }],
      notice: null,
    }).operations[0].authorizationFailure,
    withoutRemoteText,
  );
  for (const patch of [
    // Detail belongs to an authorization failure only.
    { failure: "timeout" },
    { phase: "connecting", failure: null },
    { authorizationFailure: { ...authorizationFailure, step: "consent" } },
    { authorizationFailure: { ...authorizationFailure, httpStatus: 42 } },
    { authorizationFailure: { ...authorizationFailure, error: "" } },
    {
      authorizationFailure: { ...authorizationFailure, error: "e".repeat(65) },
    },
    {
      authorizationFailure: {
        ...authorizationFailure,
        errorDescription: "line\nbreak",
      },
    },
    {
      // 129 two-byte characters exceed the 256-byte bound.
      authorizationFailure: {
        ...authorizationFailure,
        errorDescription: "é".repeat(129),
      },
    },
    { authorizationFailure: { ...authorizationFailure, extra: true } },
  ]) {
    assert.throws(
      () =>
        decodeMcpInstallation({
          operations: [{ ...operation, ...patch }],
          notice: null,
        }),
      /Invalid Host contract/,
    );
  }
});

const modelsUnavailableFixture = JSON.parse(
  readFileSync(
    new URL(
      "../frontend/src/contracts/__fixtures__/models-unavailable.fixture",
      import.meta.url,
    ),
    "utf8",
  ),
);

function clone(value) {
  return structuredClone(value);
}

test("a Task says that it stopped sharing only with true, and only when the Host does", () => {
  const decode = (told) => {
    const value = clone(productViewFixture(fixture));
    Object.assign(value.taskPage.task, told);
    return decodeScopedSnapshot(value).taskPage.task;
  };
  for (const name of ["sharingEnded", "sharingOutgrown", "savedHereOnly"]) {
    assert.equal(name in decode({}), false);
    assert.equal(decode({ [name]: true })[name], true);
    for (const wrong of [false, null, "true"])
      assert.throws(() => decode({ [name]: wrong }), new RegExp(name));
  }
});

test("nothing the Host tells of a shared conversation, or of one a Task left, is lost or taken on trust", () => {
  const { tasks, row, states } = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/shared-task.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  assert.deepEqual([...sharedStates].sort(), states.sort());
  const decode = (told, listed = {}) => {
    const value = clone(productViewFixture(fixture));
    Object.assign(value.taskPage.task, clone(told));
    Object.assign(value.taskIndex[0], listed);
    return decodeScopedSnapshot(value);
  };
  for (const [name, told] of Object.entries(tasks)) {
    const { task } = decode(told).taskPage;
    for (const field of Object.keys(told))
      assert.deepEqual(task[field], told[field], `${name}: ${field}`);
  }
  assert.deepEqual(decode({}, row).taskIndex[0].sharing, row.sharing);

  const large = tasks.tooLarge.sharing;
  const { canKeep, ...unsaid } = large;
  assert.equal(canKeep, true);
  assert.equal(tasks.tooLargeWithoutCheckpoint.sharing.canKeep, false);
  for (const sharing of [
    unsaid,
    { ...large, canKeep: null },
    { ...large, canKeep: "true" },
    // Only of one that nobody can open.
    { ...large, state: "free" },
  ])
    assert.throws(() => decode({ sharing }), /sharing/);
});

test("a Task tells where others wrote in its history, in order", () => {
  const view = productViewFixture(fixture);
  assert.equal(
    "sharedSegments" in decodeScopedSnapshot(view).taskPage.task,
    false,
  );
  const segments = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/shared-segments.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  const decode = (change = () => {}) => {
    const value = clone(productViewFixture(fixture));
    value.taskPage.task.sharedSegments = clone(segments);
    change(value.taskPage.task.sharedSegments);
    return decodeScopedSnapshot(value).taskPage.task.sharedSegments;
  };
  assert.deepEqual(decode(), segments);
  assert.equal(
    decode((value) => Object.assign(value, { state: "gone", version: null }))
      .state,
    "gone",
  );
  for (const change of [
    (value) => value.items.reverse(),
    (value) => (value.items[1].first = 3),
    (value) => (value.items[1].last = 7),
    (value) => (value.items = []),
    (value) => (value.items[0].kind = "someone"),
    (value) => (value.state = "later"),
  ])
    assert.throws(() => decode(change), /sharedSegments/);
});

test("Task index and detail require their Host action blockers", () => {
  const view = productViewFixture(fixture);
  const decoded = decodeScopedSnapshot(view);
  assert.equal(decoded.taskIndex[0].archiveBlocker, "busy");
  assert.equal(decoded.taskIndex[0].deleteBlocker, null);
  assert.equal(decoded.taskPage.task.compactBlocker, "busy");

  const missing = clone(view);
  delete missing.taskPage.task.compactBlocker;
  assert.throws(() => decodeScopedSnapshot(missing), /compactBlocker/);
  const unknown = clone(view);
  unknown.taskIndex[0].deleteBlocker = "worker_busy";
  assert.throws(() => decodeScopedSnapshot(unknown), /deleteBlocker/);
  const misplaced = clone(view);
  misplaced.taskPage.task.archiveBlocker = null;
  assert.throws(() => decodeScopedSnapshot(misplaced), /unexpected fields: 1/);
});

test("a turn-start question is a strict Task page fact", () => {
  const view = productViewFixture(fixture);
  const question = {
    state: "question",
    operationId: "input-1",
    revision: "1",
    projectUnreadable: true,
    referencesUnresolved: true,
    previousUnreturned: false,
    projectReason: "io_error",
    globalReason: null,
    skillSkipped: false,
  };
  view.taskPage.turnStart = question;
  assert.deepEqual(decodeScopedSnapshot(view).taskPage.turnStart, question);
  const missing = clone(view);
  delete missing.taskPage.turnStart.revision;
  assert.throws(() => decodeScopedSnapshot(missing), /revision/);
  const unknown = clone(view);
  unknown.taskPage.turnStart.projectReason = "network_disk";
  assert.throws(() => decodeScopedSnapshot(unknown), /projectReason/);
  const unnamed = clone(view);
  unnamed.taskPage.turnStart.operationId = null;
  assert.throws(
    () => decodeScopedSnapshot(unnamed),
    /turn-start message identity/,
  );
});

test("project entry removal is a strict fact independent of Task directory and Workspace authorization", () => {
  const value = clone(fixture);
  value.workspaces[0].projectEntry = false;
  const decoded = decodeAppSnapshot(value);
  assert.equal(decoded.workspaces[0].projectEntry, false);
  assert.equal(
    decoded.workspaces[0].authorization,
    fixture.workspaces[0].authorization,
  );
  assert.equal(decoded.tasks[0].workspaceId, fixture.tasks[0].workspaceId);
  for (const invalid of [undefined, null, "true", 1]) {
    value.workspaces[0].projectEntry = invalid;
    assert.throws(() => decodeAppSnapshot(value), /projectEntry/);
  }
});

test("Task and project pins are required Host facts and a project pin needs its entry", () => {
  const view = productViewFixture(fixture);
  view.taskIndex[0].pinned = true;
  view.workspaces[0].projectPinned = true;
  const decoded = decodeScopedSnapshot(view);
  assert.equal(decoded.taskIndex[0].pinned, true);
  assert.equal(decoded.workspaces[0].projectPinned, true);
  assert.equal(decoded.taskIndex[0].recentOrder, view.taskIndex[0].recentOrder);
  for (const invalid of [undefined, null, "true", 1]) {
    const task = clone(view);
    task.taskIndex[0].pinned = invalid;
    assert.throws(() => decodeScopedSnapshot(task), /pinned/);
    const project = clone(view);
    project.workspaces[0].projectPinned = invalid;
    assert.throws(() => decodeScopedSnapshot(project), /projectPinned/);
  }
  const misplaced = clone(view);
  misplaced.taskPage.task.pinned = true;
  assert.throws(() => decodeScopedSnapshot(misplaced), /unexpected fields: 1/);
  const removed = clone(view);
  removed.workspaces[0].projectEntry = false;
  assert.throws(
    () => decodeScopedSnapshot(removed),
    /only a project entry can be pinned/,
  );
  removed.workspaces[0].projectPinned = false;
  assert.equal(
    decodeScopedSnapshot(removed).workspaces[0].projectPinned,
    false,
  );
});

test("approval mode defaults and captured Task mode remain separate strict facts", () => {
  const value = clone(fixture);
  value.permissions.defaultMode = "auto_review";
  assert.equal(decodeAppSnapshot(value).tasks[0].approvalMode, "manual");
  value.tasks[0].approvalMode = "auto_review";
  assert.doesNotThrow(() => decodeAppSnapshot(value));
  for (const invalid of [0, "0", ["auto_review"], "auto"]) {
    const bad = clone(value);
    bad.tasks[0].approvalMode = invalid;
    assert.throws(() => decodeAppSnapshot(bad));
  }
  const wrongProfile = clone(value);
  wrongProfile.tasks[0].approvalMode = "full_access";
  assert.throws(() => decodeAppSnapshot(wrongProfile));
  const wrongDefault = clone(value);
  wrongDefault.permissions.defaultMode = "full_access";
  assert.throws(() => decodeAppSnapshot(wrongDefault));
});

test("manual review explanations are bounded request-only facts with typed failure causes", () => {
  const value = clone(fixture);
  const task = value.tasks[0];
  task.approvalMode = "auto_review";
  task.permissionReviewState = "needs_user";
  task.permissionReviewExplanation = {
    cause: "reviewer_concern",
    reason: "请确认安装来源。",
  };
  assert.doesNotThrow(() => decodeAppSnapshot(value));
  for (const cause of [
    "timeout",
    "call_failed",
    "capacity",
    "context_incomplete",
    "invalid_response",
    "input_changed",
    "state_changed",
    "unavailable",
    "sensitive_location",
    "unverifiable_target",
  ]) {
    task.permissionReviewExplanation = { cause, reason: null };
    assert.doesNotThrow(() => decodeAppSnapshot(value));
    task.permissionReviewExplanation.reason = "untrusted failure details";
    assert.throws(() => decodeAppSnapshot(value));
  }
  for (const reason of [" ", "bad\nreason", "字".repeat(171)]) {
    task.permissionReviewExplanation = { cause: "reviewer_concern", reason };
    assert.throws(() => decodeAppSnapshot(value));
  }
  task.permissionReviewExplanation = { cause: "timeout", reason: null };
  task.permissionReviewState = "reviewing";
  assert.throws(() => decodeAppSnapshot(value));
});

test("review audit only describes once-only reviewer decisions and keeps legal old reasons", () => {
  const value = clone(fixture);
  const record = {
    requestId: "8",
    runId: "7",
    order: "1",
    kind: "permission",
    state: "allowed_once",
    detail: "",
    itemCount: 0,
    detailTruncated: false,
    redacted: false,
    answeredBy: "reviewer",
    policyBasis: null,
    review: null,
    reviewReason: "Matches the user request",
    agentRequestId: "",
    permission: null,
  };
  value.tasks[0].uiHistory.push(record);
  assert.doesNotThrow(() => decodeAppSnapshot(value));
  record.reviewReason = "a".repeat(512);
  assert.doesNotThrow(() => decodeAppSnapshot(value));
  for (const reason of [null, " ", "a".repeat(513), "bad\nreason"]) {
    record.reviewReason = reason;
    assert.throws(() => decodeAppSnapshot(value));
  }
  record.reviewReason = "ok";
  for (const state of ["allowed_always", "denied_always", "cancelled"]) {
    record.state = state;
    assert.throws(() => decodeAppSnapshot(value));
  }
  record.state = "denied";
  assert.doesNotThrow(() => decodeAppSnapshot(value));
  record.answeredBy = "user";
  assert.throws(() => decodeAppSnapshot(value));
});

test("a policy answer is one allow or denial, with no reviewer reason or authority", () => {
  const value = clone(fixture);
  const record = {
    requestId: "8",
    runId: "7",
    order: "1",
    kind: "permission",
    state: "allowed_once",
    detail: "",
    itemCount: 0,
    detailTruncated: false,
    redacted: false,
    answeredBy: "policy",
    policyBasis: "grant",
    review: null,
    reviewReason: null,
    agentRequestId: "",
    permission: null,
  };
  value.tasks[0].uiHistory.push(record);
  assert.equal(
    decodeAppSnapshot(value).tasks[0].uiHistory.at(-1).answeredBy,
    "policy",
  );
  record.state = "denied";
  assert.doesNotThrow(() => decodeAppSnapshot(value));
  for (const state of ["allowed_always", "denied_session", "cancelled"]) {
    record.state = state;
    assert.throws(() => decodeAppSnapshot(value));
  }
  record.state = "denied";
  record.reviewReason = "Remembered";
  assert.throws(() => decodeAppSnapshot(value));
  record.reviewReason = null;
  record.reviewAuthority = { approvalRevision: "1", policyGeneration: "1" };
  assert.throws(() => decodeAppSnapshot(value));
});

const emptyAccountSummary = {
  operation: "idle",
  usageEligibility: "unknown",
  history: {
    availability: "unavailable",
    startDate: null,
    endDate: null,
    days: [],
    syncedAt: null,
    errorCode: "none",
    safeDiagnostic: "",
  },
  vipLevel: null,
};

test("Automatic Workspace root projection and mutation results are strict", () => {
  const candidate = clone(fixture);
  candidate.automaticWorkspaceRoot = {
    generation: "18446744073709551615",
    mode: "custom",
    canonicalRoot: "/tmp/custom-root",
    health: "path_unavailable",
    redacted: false,
    canChoose: true,
    canReset: true,
    canRetry: true,
  };
  assert.deepEqual(decodeAppSnapshot(candidate), candidate);

  const uncertain = clone(candidate);
  uncertain.automaticWorkspaceRoot = {
    ...uncertain.automaticWorkspaceRoot,
    mode: null,
    canonicalRoot: null,
    health: "outcome_unknown",
    canRetry: false,
  };
  assert.deepEqual(decodeAppSnapshot(uncertain), uncertain);

  const inactiveWriteFailure = clone(uncertain);
  inactiveWriteFailure.automaticWorkspaceRoot.health = "write_failed";
  assert.deepEqual(
    decodeAppSnapshot(inactiveWriteFailure),
    inactiveWriteFailure,
  );

  for (const mutate of [
    (value) => delete value.automaticWorkspaceRoot.canRetry,
    (value) => (value.automaticWorkspaceRoot.generation = "0"),
    (value) => (value.automaticWorkspaceRoot.health = "invented"),
    (value) => (value.automaticWorkspaceRoot.mode = "temporary"),
    (value) => (value.automaticWorkspaceRoot.path = "/tmp/leaked"),
    (value) => (value.automaticWorkspaceRoot.health = "ready"),
    (value) => (value.automaticWorkspaceRoot.mode = null),
    (value) => (value.automaticWorkspaceRoot.canonicalRoot = null),
  ]) {
    const invalid = clone(candidate);
    mutate(invalid);
    assert.throws(() => decodeAppSnapshot(invalid));
  }

  assert.deepEqual(
    decodeAutomaticWorkspaceRootMutationResult({ outcome: "applied" }),
    {
      outcome: "applied",
    },
  );
  assert.deepEqual(
    decodeAutomaticWorkspaceRootMutationResult({ outcome: "cancelled" }),
    {
      outcome: "cancelled",
    },
  );
  assert.throws(() =>
    decodeAutomaticWorkspaceRootMutationResult({
      outcome: "applied",
      path: "/tmp",
    }),
  );
  assert.throws(() =>
    decodeAutomaticWorkspaceRootMutationResult({ outcome: "unknown" }),
  );
});

function personalSkillView() {
  return {
    available: true,
    catalog: clone(fixture.tasks[0].skillCatalog),
    sourceDiscovery: null,
    management: { ...fixture.skillManagement, assets: [] },
  };
}
function decodePersonal(value) {
  return decodeSkillScope(value, { kind: "personal" }, "management");
}

test("Skill recovery state matches the Host fixture and enforces Retry authority", () => {
  const asset = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/skill-recovery-required.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  const candidate = personalSkillView();
  candidate.management.assets = [asset];
  assert.deepEqual(decodePersonal(candidate), candidate);
  candidate.management.availability = "ready";
  asset.canRetry = true;
  assert.deepEqual(decodePersonal(candidate), candidate);
  for (const mutate of [
    (value) => (value.management.availability = "write_failed"),
    (value) => (value.management.assets[0].managementState = "ready"),
    (value) => (value.management.assets[0].managementState = "invented_phase"),
    (value) => (value.management.assets[0].installId = null),
    (value) => (value.management.assets[0].canReimport = true),
  ]) {
    const invalid = clone(candidate);
    mutate(invalid);
    assert.throws(() => decodePersonal(invalid));
  }
});

test("Built-in Skill provenance does not grant file management", () => {
  const candidate = personalSkillView();
  candidate.management.assets = [
    JSON.parse(
      readFileSync(
        new URL(
          "../frontend/src/contracts/__fixtures__/skill-builtin.fixture",
          import.meta.url,
        ),
        "utf8",
      ),
    ),
  ];
  assert.deepEqual(decodePersonal(candidate), candidate);
  for (const forbidden of [
    "canExport",
    "canReimport",
    "canUninstall",
    "canRetry",
  ]) {
    const invalid = clone(candidate);
    invalid.management.assets[0][forbidden] = true;
    assert.throws(
      () => decodePersonal(invalid),
      /built-in skills cannot expose file management/,
    );
  }
});

test("External uninstall requires a current personal .agents Skill", () => {
  const candidate = personalSkillView();
  candidate.management.availability = "ready";
  candidate.management.assets = [
    JSON.parse(
      readFileSync(
        new URL(
          "../src/product/skill/external_personal.fixture",
          import.meta.url,
        ),
        "utf8",
      ),
    ),
  ];
  assert.deepEqual(decodePersonal(candidate), candidate);
  for (const overrides of [
    { origin: null },
    { origin: { ecosystem: "agents", scope: "project" } },
    { skillId: null },
  ]) {
    const invalid = clone(candidate);
    Object.assign(invalid.management.assets[0], overrides);
    assert.throws(() => decodePersonal(invalid), /external uninstall requires/);
  }
  // Any other ecosystem is not part of the contract, whatever the asset allows.
  for (const canUninstall of [true, false]) {
    const invalid = clone(candidate);
    Object.assign(invalid.management.assets[0], {
      origin: { ecosystem: "claude", scope: "personal" },
      canUninstall,
    });
    assert.throws(
      () => decodePersonal(invalid),
      /origin\.ecosystem.*unexpected value for enum/,
    );
  }
});

test("Skill reads validate source checks and inventory against the requested scope", () => {
  const project = { kind: "project", workspaceId: "1", workspaceEpoch: "1" };
  const view = personalSkillView();
  view.sourceDiscovery = [
    { sourceId: "agents.user.default", state: "checked", reason: null },
    {
      sourceId: "agents.workspace.default",
      state: "error",
      reason: "unsupported_entry",
    },
  ];
  const decodeProject = (value) =>
    decodeSkillScope(value, project, "management");
  assert.deepEqual(decodeProject(view), view);
  assert.throws(() => decodePersonal(view));
  for (const mutate of [
    (next) => {
      next.sourceDiscovery[0].state = "disabled";
    },
    (next) => {
      next.sourceDiscovery[1].reason = null;
    },
    (next) => {
      next.management.assets.push(
        JSON.parse(
          readFileSync(
            new URL(
              "../frontend/src/contracts/__fixtures__/skill-builtin.fixture",
              import.meta.url,
            ),
          ),
        ),
      );
    },
  ]) {
    const next = clone(view);
    mutate(next);
    assert.throws(() => decodeProject(next));
  }
  assert.throws(() => decodeSkillScope(view, project, "composer"));
  for (const mutate of [
    (next) => {
      next.skillCatalog = view.catalog;
    },
    (next) => {
      next.workspaces[0].skillSourceDiscovery = view.sourceDiscovery;
    },
    (next) => {
      next.workspaces[0].skillCatalog = view.catalog;
    },
    (next) => {
      next.skillManagement.assets = [];
    },
    (next) => {
      next.tasks[0].skillCatalog.sourceDiscovery = [];
    },
  ]) {
    const next = clone(fixture);
    mutate(next);
    assert.throws(() => decodeAppSnapshot(next));
  }
});

test("An unreadable Skill scope decodes as unavailable and carries no view", () => {
  const project = { kind: "project", workspaceId: "1", workspaceEpoch: "1" };
  const unavailable = {
    available: false,
    catalog: null,
    sourceDiscovery: null,
    management: null,
  };
  for (const scope of [project, { kind: "personal" }])
    for (const reader of ["composer", "management"])
      assert.deepEqual(
        decodeSkillScope(clone(unavailable), scope, reader),
        unavailable,
      );
  const view = personalSkillView();
  for (const [field, value] of [
    ["catalog", view.catalog],
    ["sourceDiscovery", []],
    ["management", view.management],
  ])
    assert.throws(
      () => decodePersonal({ ...unavailable, [field]: value }),
      /an unavailable scope carries no view/,
    );
  const { available: _available, ...withoutAvailability } = view;
  for (const invalid of [
    withoutAvailability,
    { ...view, available: "true" },
    { ...unavailable, available: true },
  ])
    assert.throws(() => decodePersonal(invalid));
});

test("Run elapsed time is nullable, bounded, and frozen for terminal history", () => {
  for (const value of [null, "0", "134000"]) {
    const candidate = clone(fixture);
    const run = candidate.tasks[0].runs[0];
    run.phase = "running";
    run.activity = { kind: "thinking" };
    run.terminal = null;
    run.elapsedMs = value;
    assert.deepEqual(decodeAppSnapshot(candidate), candidate);
  }
  for (const value of [undefined, "-1", "01", "18446744073709551616", 1200]) {
    const candidate = clone(fixture);
    candidate.tasks[0].runs[0].elapsedMs = value;
    assert.throws(() => decodeAppSnapshot(candidate));
  }
  const candidate = clone(fixture);
  const task = candidate.tasks[0];
  task.currentRunId = "0";
  task.currentRunPhase = null;
  task.activeOperation = null;
  const run = candidate.tasks[0].runs[0];
  run.phase = "completed";
  run.activity = null;
  run.output.provisional = "";
  run.terminal = terminal("completed");
  run.elapsedMs = "1200";
  assert.deepEqual(decodeAppSnapshot(candidate), candidate);
});

test("Run finished time is terminal-only, bounded, and lossless", () => {
  const candidate = clone(fixture);
  const task = candidate.tasks[0];
  const run = task.runs[0];
  task.currentRunId = "0";
  task.currentRunPhase = null;
  task.activeOperation = null;
  run.phase = "failed";
  run.activity = null;
  run.output.provisional = "";
  run.terminal = terminal("failed", "timeout");
  run.elapsedMs = null;
  run.finishedAtUnixMs = "1789436313000";
  assert.deepEqual(decodeAppSnapshot(candidate), candidate);

  for (const value of ["0", "01", "8640000000000001", -1, undefined]) {
    const invalid = clone(candidate);
    invalid.tasks[0].runs[0].finishedAtUnixMs = value;
    assert.throws(() => decodeAppSnapshot(invalid));
  }
  const active = clone(fixture);
  active.tasks[0].runs[0].finishedAtUnixMs = "1789436313000";
  assert.throws(
    () => decodeAppSnapshot(active),
    /active Run cannot expose a finished time/,
  );
});

test("Run submitted time is nullable, bounded, and valid before completion", () => {
  const candidate = clone(fixture);
  candidate.tasks[0].runs[0].submittedAtUnixMs = "1789436300000";
  assert.deepEqual(decodeAppSnapshot(candidate), candidate);

  for (const value of ["0", "01", "8640000000000001", -1, undefined]) {
    const invalid = clone(candidate);
    invalid.tasks[0].runs[0].submittedAtUnixMs = value;
    assert.throws(() => decodeAppSnapshot(invalid));
  }
});

test("Run instructions say what each file contributed, and nothing they cannot have", () => {
  const use = (state, truncated = false, reason = null) => ({
    state,
    truncated,
    reason,
  });
  const valid = [
    null,
    { global: use("applied", true), project: null },
    {
      global: use("unavailable"),
      project: {
        path: "/repo/AGENTS.md",
        ...use("unreadable", false, "not_utf8"),
      },
    },
    {
      global: use("update_failed", true),
      project: { path: null, ...use("rejected") },
    },
    { global: use("unreadable", false, "invalid_path"), project: null },
    {
      global: use("not_installed", true),
      project: { path: "/repo/AGENTS.md", ...use("update_failed") },
    },
  ];
  for (const instructions of valid) {
    const candidate = clone(fixture);
    candidate.tasks[0].runs[0].instructions = instructions;
    assert.deepEqual(decodeAppSnapshot(candidate), candidate);
  }
  const invalid = [
    undefined,
    { global: use("applied") },
    { global: use("applied"), project: null, extra: true },
    // A reason exactly when the file could not be read.
    { global: use("unreadable"), project: null },
    { global: use("absent", false, "io_error"), project: null },
    { global: use("unreadable", false, "missing"), project: null },
    // Only a file that was read can have been cut.
    { global: use("absent", true), project: null },
    {
      global: use("applied"),
      project: { path: "/repo/AGENTS.md", ...use("empty", true) },
    },
    // A working directory always has a project path to look at.
    {
      global: use("applied"),
      project: { path: "/repo/AGENTS.md", ...use("unavailable") },
    },
    { global: use("applied"), project: use("applied") },
    { global: use("retired"), project: null },
  ];
  for (const instructions of invalid) {
    const candidate = clone(fixture);
    candidate.tasks[0].runs[0].instructions = instructions;
    assert.throws(() => decodeAppSnapshot(candidate));
  }
});

function terminal(outcome, cause = null, diagnosticDisposition = "absent") {
  return {
    outcome,
    cause,
    diagnosticDisposition,
    recordingIncomplete: false,
    feedback: { guidance: "none", reason: null },
    environmentFault: null,
    modelError: null,
    executionLoss: null,
  };
}

// The fixture's Task with its one Run ended in `phase` with `ended`.
function endedFixture(phase, ended) {
  const value = clone(fixture);
  const task = value.tasks[0];
  Object.assign(task, {
    activeOperation: null,
    currentRunId: "0",
    currentRunPhase: null,
  });
  Object.assign(task.runs[0], { phase, activity: null, terminal: ended });
  return value;
}

test("process groups require consistent counts and results, their last step and sampled thinking duration", () => {
  const view = productViewFixture(fixture);
  const lastTool = {
    order: "21",
    kind: "edit",
    target: "x.md",
    connectorNamespace: null,
    state: "failed",
  };
  const group = {
    afterOutputCount: 0,
    firstOrder: "1",
    lastOrder: "21",
    tools: { read: 17, write: 1, edit: 2 },
    completed: { read: 9, write: 1, edit: 1 },
    changedFiles: [
      { kind: "write", path: "page.html" },
      { kind: "edit", path: "style.css" },
    ],
    lastTool,
    failed: 1,
    thinking: 1,
    thinkingElapsedMs: "5000",
    unfinished: 0,
    runningCount: 0,
    running: null,
  };
  const process = view.taskPage.task.runs[0].process;
  process.segments = [group];
  assert.deepEqual(
    decodeScopedSnapshot(view).taskPage.task.runs[0].process.segments,
    [group],
  );
  // However many calls there are between two texts, they are one group.
  for (const read of [18, 57]) {
    const lastOrder = String(read + 4);
    const long = {
      ...group,
      lastOrder,
      tools: { read, write: 1, edit: 2 },
      lastTool: { ...lastTool, order: lastOrder },
    };
    process.segments = [long];
    assert.deepEqual(
      decodeScopedSnapshot(view).taskPage.task.runs[0].process.segments,
      [long],
    );
  }
  // Too many changed files to name: only their number is known.
  process.segments = [
    { ...group, completed: { read: 9, write: 1, edit: 2 }, changedFiles: [] },
  ];
  assert.doesNotThrow(() => decodeScopedSnapshot(view));
  for (const change of [
    { lastTool: null },
    { lastTool: { ...lastTool, kind: "bash" } },
    { lastTool: { ...lastTool, order: "22" } },
    { lastTool: { ...lastTool, state: "unfinished" } },
    // A last step that failed is one of the failures.
    { failed: 0 },
    // More successes than calls, of one kind or in all.
    { completed: { read: 9, write: 2, edit: 1 }, changedFiles: [] },
    { completed: { read: 9, bash: 1 }, changedFiles: [] },
    { completed: { read: 17, write: 1, edit: 2 }, changedFiles: [] },
    { completed: { read: 0 }, changedFiles: [] },
    // Changed files are named together or not at all.
    { changedFiles: [group.changedFiles[0]] },
    { changedFiles: [...group.changedFiles, group.changedFiles[1]] },
    { changedFiles: [{ kind: "read", path: "page.html" }] },
    { changedFiles: [{ kind: "write", path: "" }, group.changedFiles[1]] },
    { thinkingElapsedMs: 5000 },
    { thinking: 0 },
    { failed: 21 },
    { unfinished: 21 },
    {
      tools: {},
      completed: {},
      changedFiles: [],
      lastTool: null,
      failed: 0,
      thinking: 0,
      thinkingElapsedMs: "0",
    },
  ]) {
    process.segments = [{ ...group, ...change }];
    assert.throws(() => decodeScopedSnapshot(view));
  }
});

test("Task navigation requires a known signal consistent with the frozen page", () => {
  const value = productViewFixture(fixture);
  assert.equal(decodeScopedSnapshot(value).taskPage.task.signal, "attention");
  const task = value.taskPage.task;
  delete task.signal;
  assert.throws(() => decodeScopedSnapshot(value), /expected keys/);
  task.signal = "future";
  assert.throws(() => decodeScopedSnapshot(value), /signal/);
  task.signal = null;
  assert.throws(
    () => decodeScopedSnapshot(value),
    /Task header disagrees with index/,
  );
});

test("Run feedback cannot disagree between a visible Run and its manifest", () => {
  const value = clone(fixture);
  const task = value.tasks[0];
  Object.assign(task, {
    signal: null,
    activeOperation: null,
    currentRunId: "0",
    currentRunPhase: null,
  });
  Object.assign(task.runs[0], {
    phase: "stopped",
    activity: null,
    terminal: {
      ...terminal("stopped", "tool_failure"),
      feedback: { guidance: "review_changes", reason: null },
    },
  });
  const view = productViewFixture(value);
  assert.doesNotThrow(() => decodeScopedSnapshot(view));
  const manifestRun = view.taskPage.runManifest[0];
  manifestRun.terminal = {
    ...manifestRun.terminal,
    feedback: { guidance: "wait", reason: null },
  };
  assert.throws(() => decodeScopedSnapshot(view), /manifest/);
});

test("model error details accept the Host fixture and reject malformed or authority-expanding shapes", () => {
  const detail = JSON.parse(
    readFileSync(
      new URL("../src/product/control/model_error.fixture", import.meta.url),
      "utf8",
    ),
  );
  const value = clone(fixture);
  const task = value.tasks[0];
  task.activeOperation = null;
  task.currentRunId = "0";
  task.currentRunPhase = null;
  const run = task.runs[0];
  run.phase = "failed";
  run.activity = null;
  run.terminal = {
    ...terminal("failed", "provider_failure"),
    environmentFault: null,
    modelError: detail,
    feedback: { guidance: "account_settings", reason: null },
  };
  assert.deepEqual(
    decodeAppSnapshot(value).tasks[0].runs[0].terminal.modelError,
    detail,
  );
  // AgentCore did not send this turn's message, so no service answered.
  const unsent = { ...detail, attempts: "0", httpStatus: null };
  run.terminal.modelError = unsent;
  assert.deepEqual(
    decodeAppSnapshot(value).tasks[0].runs[0].terminal.modelError,
    unsent,
  );
  for (const patch of [
    { agentRunId: "0" },
    { agentRunId: "01" },
    { category: "future" },
    { message: "é".repeat(513) },
    { code: "x".repeat(129) },
    { attempts: "0" },
    { attempts: "4294967296" },
    { retryAfterMs: "18446744073709551616" },
    { httpStatus: -1 },
    { retry: "yes" },
    { hostRedacted: "true" },
    { recovery: "account_settings" },
    { extra: true },
  ]) {
    run.terminal.modelError = { ...detail, ...patch };
    assert.throws(() => decodeAppSnapshot(value), /modelError/);
  }
  // Nothing was sent, so nobody answered.
  const answered = run.terminal;
  run.terminal = {
    ...run.terminal,
    modelError: {
      ...detail,
      category: "context_window",
      code: "message_exceeds_context_window",
      httpStatus: null,
      attempts: "0",
    },
    feedback: { guidance: "review_context", reason: null },
  };
  assert.equal(
    decodeAppSnapshot(value).tasks[0].runs[0].terminal.modelError.attempts,
    "0",
  );
  assert.equal(
    "refusedInput" in decodeAppSnapshot(value).tasks[0].runs[0],
    false,
  );
  for (const refusedInput of [
    {
      kind: "message_too_long",
      returned: true,
      replacedTurnGone: false,
      goBackTo: null,
    },
    {
      kind: "earlier_message_too_long",
      returned: false,
      replacedTurnGone: true,
      goBackTo: "7",
    },
  ]) {
    run.refusedInput = refusedInput;
    assert.deepEqual(
      decodeAppSnapshot(value).tasks[0].runs[0].refusedInput,
      refusedInput,
    );
  }
  for (const refusedInput of [
    null,
    { kind: "message_too_long", returned: true },
    {
      kind: "too_long",
      returned: true,
      replacedTurnGone: false,
      goBackTo: null,
    },
    {
      kind: "message_too_long",
      returned: true,
      replacedTurnGone: false,
      goBackTo: "7",
    },
    {
      kind: "earlier_message_too_long",
      returned: true,
      replacedTurnGone: false,
      goBackTo: "0",
    },
  ]) {
    run.refusedInput = refusedInput;
    assert.throws(() => decodeAppSnapshot(value), /refusedInput/);
  }
  delete run.refusedInput;
  run.terminal = answered;
  run.terminal.modelError = { ...detail, source: "custom_provider" };
  assert.throws(() => decodeAppSnapshot(value), /Metask/);
  run.terminal = {
    ...terminal("failed", "agent_failure"),
    environmentFault: null,
    modelError: detail,
    feedback: { guidance: "none", reason: null },
  };
  assert.doesNotThrow(() => decodeAppSnapshot(value));
  run.terminal.feedback.guidance = "account_settings";
  assert.throws(() => decodeAppSnapshot(value), /primary model error/);
  for (const feedback of [
    { guidance: "unknown", reason: null },
    // Retired: the Renderer no longer prepares a Run's input again.
    { guidance: "prepare_retry", reason: null },
    { guidance: "none", reason: null, offerInputPreparation: false },
    { guidance: "none", reason: "future" },
    { guidance: "none" },
  ]) {
    run.terminal.feedback = feedback;
    assert.throws(() => decodeAppSnapshot(value), /feedback/);
  }
  delete run.terminal.feedback;
  assert.throws(() => decodeAppSnapshot(value), /expected keys/);
  run.terminal = terminal("failed", "provider_failure");
  delete run.terminal.modelError;
  assert.throws(() => decodeAppSnapshot(value), /expected keys/);
});

test("budget feedback and measured input refusals decode only with the matching evidence", () => {
  const value = clone(fixture);
  const task = value.tasks[0];
  Object.assign(task, {
    activeOperation: null,
    currentRunId: "0",
    currentRunPhase: null,
  });
  const run = task.runs[0];
  Object.assign(run, {
    phase: "failed",
    activity: null,
    terminal: terminal("failed", "admission_budget_unknown"),
  });
  run.terminal.feedback = {
    guidance: "compact_conversation",
    reason: null,
    retryUnsent: true,
  };
  assert.doesNotThrow(() => decodeAppSnapshot(value));
  run.terminal.feedback.guidance = "none";
  assert.throws(() => decodeAppSnapshot(value), /budget guidance/);
  run.terminal.feedback.guidance = "compact_conversation";
  run.terminal.cause = "max_turns";
  assert.throws(() => decodeAppSnapshot(value), /budget-refused/);

  const response = {
    taskId: "3",
    operationId: "budget",
    outcome: "rejected",
    reason: "combined_input_too_large",
    inputSize: { measured: "8388609", limit: "8388608" },
  };
  assert.deepEqual(
    decodeSendInputResult(response, "3").inputSize,
    response.inputSize,
  );
  assert.throws(
    () =>
      decodeSendInputResult({ ...response, reason: "capacity_reached" }, "3"),
    /Unexpected input size/,
  );
  assert.throws(
    () =>
      decodeSendInputResult(
        { ...response, inputSize: { measured: "8", limit: "8" } },
        "3",
      ),
    /exceed/,
  );
});

test("settings guidance names only the page that can fix the model error's source and category", () => {
  const detail = JSON.parse(
    readFileSync(
      new URL("../src/product/control/model_error.fixture", import.meta.url),
      "utf8",
    ),
  );
  const value = clone(fixture);
  const task = value.tasks[0];
  task.activeOperation = null;
  task.currentRunId = "0";
  task.currentRunPhase = null;
  const run = task.runs[0];
  run.phase = "failed";
  run.activity = null;
  const decodedGuidance = (source, category, guidance) => {
    run.terminal = {
      ...terminal("failed", "provider_failure"),
      environmentFault: null,
      modelError: { ...detail, source, category },
      feedback: { guidance, reason: null },
    };
    return decodeAppSnapshot(value).tasks[0].runs[0].terminal.feedback.guidance;
  };
  const sources = ["metask", "custom_provider", null];
  // What Product produces passes.
  assert.equal(
    decodedGuidance("custom_provider", "authentication", "model_settings"),
    "model_settings",
  );
  for (const category of ["authentication", "payment_required"])
    assert.equal(
      decodedGuidance("metask", category, "account_settings"),
      "account_settings",
    );
  for (const source of sources)
    for (const category of modelErrorCategories)
      assert.equal(decodedGuidance(source, category, "none"), "none");
  // Models settings fix only a Custom Provider credential.
  for (const source of ["metask", null])
    assert.throws(
      () => decodedGuidance(source, "authentication", "model_settings"),
      /model guidance requires a Custom Provider authentication error/,
    );
  for (const category of modelErrorCategories.filter(
    (category) => category !== "authentication",
  ))
    for (const source of sources)
      assert.throws(
        () => decodedGuidance(source, category, "model_settings"),
        /model guidance requires a Custom Provider authentication error/,
      );
  // Account settings fix only a Metask login or payment failure.
  for (const source of ["custom_provider", null])
    for (const category of modelErrorCategories)
      assert.throws(
        () => decodedGuidance(source, category, "account_settings"),
        /account guidance requires a Metask authentication or payment error/,
      );
  for (const category of modelErrorCategories.filter(
    (category) =>
      category !== "authentication" && category !== "payment_required",
  ))
    assert.throws(
      () => decodedGuidance("metask", category, "account_settings"),
      /account guidance requires a Metask authentication or payment error/,
    );
});

test("network guidance and collapseDetails stay permissive across model error categories and require structural preconditions", () => {
  const detail = JSON.parse(
    readFileSync(
      new URL("../src/product/control/model_error.fixture", import.meta.url),
      "utf8",
    ),
  );
  const value = clone(fixture);
  const task = value.tasks[0];
  task.activeOperation = null;
  task.currentRunId = "0";
  task.currentRunPhase = null;
  const run = task.runs[0];
  run.phase = "failed";
  run.activity = null;

  const decodeWith = (modelError, feedback, cause = "provider_failure") => {
    run.terminal = {
      ...terminal("failed", cause),
      environmentFault: null,
      modelError,
      feedback,
    };
    return decodeAppSnapshot(value).tasks[0].runs[0].terminal.feedback;
  };

  // Host-decided network guidance + collapseDetails pass for connection and
  // also for other categories/sources if Product expands them in the future.
  for (const source of ["metask", "custom_provider", null]) {
    for (const category of [
      "connection",
      "timeout",
      "stream_interrupted",
      "server_error",
    ]) {
      for (const guidance of ["check_network", "check_network_and_endpoint"]) {
        assert.deepEqual(
          decodeWith(
            { ...detail, source, category },
            { guidance, reason: null, collapseDetails: true },
          ),
          { guidance, reason: null, collapseDetails: true },
        );
      }
    }
  }
  // Host may omit collapseDetails even on connection (renderer never guesses).
  assert.deepEqual(
    decodeWith(
      { ...detail, source: "metask", category: "connection" },
      { guidance: "none", reason: null },
    ),
    { guidance: "none", reason: null },
  );

  // collapseDetails must be literal true and requires a model error to display;
  // it does not enforce Product's policy around first-party reasons.
  assert.deepEqual(
    decodeWith(
      { ...detail, source: "metask", category: "payment_required" },
      {
        guidance: "recharge",
        reason: "metask_insufficient_balance",
        collapseDetails: true,
      },
    ),
    {
      guidance: "recharge",
      reason: "metask_insufficient_balance",
      collapseDetails: true,
    },
  );
  for (const bad of [false, "true", 1, null]) {
    assert.throws(
      () =>
        decodeWith(
          { ...detail, source: "metask", category: "connection" },
          { guidance: "none", reason: null, collapseDetails: bad },
        ),
      /collapseDetails/,
    );
  }
  assert.throws(
    () =>
      decodeWith(null, {
        guidance: "none",
        reason: null,
        collapseDetails: true,
      }),
    /collapseDetails/,
  );
  assert.throws(
    () =>
      decodeWith(
        { ...detail, source: "metask", category: "connection" },
        { guidance: "none", reason: null, collapseDetails: true },
        "agent_failure",
      ),
    /collapseDetails/,
  );

  // Scoped snapshot decodes collapseDetails identically in body, history page, and manifest.
  const collapsed = {
    ...terminal("failed", "provider_failure"),
    environmentFault: null,
    modelError: {
      ...detail,
      source: "custom_provider",
      category: "connection",
    },
    feedback: {
      guidance: "check_network_and_endpoint",
      reason: null,
      collapseDetails: true,
    },
  };
  const scoped = endedFixture("failed", collapsed);
  scoped.tasks[0].runs.unshift({
    ...clone(scoped.tasks[0].runs[0]),
    id: "6",
    terminal: collapsed,
  });
  const decoded = decodeScopedSnapshot(
    productViewFixture(scoped, {
      ...initialViewScope,
      taskId: scoped.tasks[0].id,
      runLimit: 1,
      beforeRunId: scoped.tasks[0].runs[1].id,
    }),
  );
  assert.deepEqual(
    [
      ...decoded.historyPage.runs,
      ...decoded.taskPage.task.runs,
      ...decoded.taskPage.runManifest,
    ].map((entry) => entry.terminal.feedback),
    Array.from({ length: 4 }, () => collapsed.feedback),
  );
});

test("Metask balance reason accepts the Host fixture and stays bound to a primary Metask model error", () => {
  const sample = JSON.parse(
    readFileSync(
      new URL(
        "../src/product/control/model_error_metask_balance.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  const value = clone(fixture);
  const task = value.tasks[0];
  task.activeOperation = null;
  task.currentRunId = "0";
  task.currentRunPhase = null;
  const run = task.runs[0];
  run.phase = "failed";
  run.activity = null;
  run.terminal = {
    ...terminal("failed", "provider_failure"),
    environmentFault: null,
    modelError: sample.modelError,
    feedback: sample.feedback,
  };
  assert.deepEqual(
    decodeAppSnapshot(value).tasks[0].runs[0].terminal,
    run.terminal,
  );
  for (const source of ["custom_provider", null]) {
    run.terminal.modelError = { ...sample.modelError, source };
    assert.throws(() => decodeAppSnapshot(value), /provider reason/);
  }
  run.terminal.modelError = null;
  assert.throws(() => decodeAppSnapshot(value), /provider reason/);
  run.terminal.modelError = sample.modelError;
  run.terminal.cause = "agent_failure";
  assert.throws(() => decodeAppSnapshot(value), /provider reason/);
  run.terminal.cause = "provider_failure";
  for (const feedback of [
    { ...sample.feedback, reason: null },
    { ...sample.feedback, guidance: "account_settings" },
    { ...sample.feedback, guidance: "prepare_retry" },
    { ...sample.feedback, reason: "future" },
  ]) {
    run.terminal.feedback = feedback;
    assert.throws(() => decodeAppSnapshot(value), /feedback/);
  }
  run.terminal.feedback = { ...sample.feedback, offerInputPreparation: true };
  assert.throws(() => decodeAppSnapshot(value), /expected keys/);
});

test("each first-party reason decodes only with the guidance the Host gives it, in body, history page and manifest", () => {
  const sample = JSON.parse(
    readFileSync(
      new URL(
        "../src/product/control/model_error_metask_balance.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  const suspended = {
    ...sample.modelError,
    category: "permission",
    message: "account suspended",
    code: "account_suspended",
    type: "account_suspended",
    httpStatus: 403,
  };
  const level = {
    ...suspended,
    message: "VIP 3 or above",
    code: "vip_level_required",
    type: "permission_error",
  };
  const busy = {
    ...sample.modelError,
    category: "rate_limited",
    message: "too many requests at once",
    code: "concurrency_limited",
    type: "rate_limit_error",
    httpStatus: 429,
    retry: "retryable",
  };
  const ended = (modelError, guidance, reason) => ({
    ...terminal("failed", "provider_failure"),
    modelError,
    feedback: { guidance, reason },
  });
  const plain = ended(sample.modelError, "none", null);
  // One Run per page: the older Run is on the history page, the newer one
  // is the Task's visible Run, and the manifest names both.
  const view = (older, newer) => {
    const value = endedFixture("failed", newer);
    const task = value.tasks[0];
    const run = task.runs[0];
    task.runs.unshift({ ...clone(run), id: "6", terminal: older });
    return productViewFixture(value, {
      ...initialViewScope,
      taskId: task.id,
      runLimit: 1,
      beforeRunId: run.id,
    });
  };
  // What Product produces passes, and reads the same in all three.
  for (const facts of [
    ended(suspended, "none", "metask_account_suspended"),
    ended(sample.modelError, "recharge", "metask_insufficient_balance"),
    ended(level, "membership", "metask_vip_level_required"),
    ended(busy, "none", "metask_concurrency_limited"),
    plain,
  ]) {
    const decoded = decodeScopedSnapshot(view(facts, facts));
    assert.deepEqual(
      [
        ...decoded.historyPage.runs,
        ...decoded.taskPage.task.runs,
        ...decoded.taskPage.runManifest,
      ].map((run) => run.terminal),
      [facts, facts, facts, facts],
    );
  }
  for (const [modelError, guidance, reason] of [
    [sample.modelError, "recharge", null],
    [sample.modelError, "none", "metask_insufficient_balance"],
    [sample.modelError, "account_settings", "metask_insufficient_balance"],
    [sample.modelError, "wait", "metask_insufficient_balance"],
    [suspended, "recharge", "metask_account_suspended"],
    [suspended, "wait", "metask_account_suspended"],
    [suspended, "review_context", "metask_account_suspended"],
    [level, "membership", null],
    [level, "none", "metask_vip_level_required"],
    [level, "recharge", "metask_vip_level_required"],
    [busy, "wait", "metask_concurrency_limited"],
    [busy, "membership", "metask_concurrency_limited"],
  ]) {
    const facts = ended(modelError, guidance, reason);
    for (const wire of [view(facts, plain), view(plain, facts)])
      assert.throws(
        () => decodeScopedSnapshot(wire),
        /feedback: guidance must match its provider reason/,
        `${guidance} with ${reason}`,
      );
  }
  // The manifest alone meets the same rule: its Run is on neither page.
  const manifestOnly = (facts) => {
    const wire = view(facts, plain);
    wire.scope.beforeRunId = null;
    wire.historyPage = null;
    return wire;
  };
  assert.doesNotThrow(() =>
    decodeScopedSnapshot(
      manifestOnly(ended(suspended, "none", "metask_account_suspended")),
    ),
  );
  assert.throws(
    () =>
      decodeScopedSnapshot(
        manifestOnly(ended(suspended, "recharge", "metask_account_suspended")),
      ),
    /runManifest.*feedback: guidance must match its provider reason/,
  );
});

test("typed Bash presentation rejects contradictory or malformed detail", () => {
  const candidate = clone(fixture);
  const tool = {
    afterOutputCount: 0,
    id: "bash-detail",
    order: "1",
    name: "Bash",
    bash: {
      command: "pwd",
      description: "Inspect workspace",
      result: {
        exitCode: 0,
        stdout: "",
        stderr: "",
        stdoutIncomplete: false,
        stderrIncomplete: false,
      },
    },
    presentation: null,
    errorDetail: null,
    mcpToolName: null,
    connectorNamespace: null,
    approvalRequestId: null,
    input: "{}",
    progress: "",
    content: "raw",
    state: "completed",
    isError: false,
    elapsedMs: "1",
    inputTruncated: false,
    progressTruncated: false,
    contentTruncated: false,
    redacted: false,
    fileRefs: [],
  };
  candidate.tasks[0].runs[0].tools = [tool];
  assert.deepEqual(decodeAppSnapshot(candidate), candidate);
  for (const mutate of [
    (t) => delete t.bash,
    (t) => (t.name = "Read"),
    (t) => (t.inputTruncated = true),
    (t) => (t.contentTruncated = true),
    (t) => (t.state = "running"),
    (t) => (t.bash.command = null),
    (t) => (t.bash.result.exitCode = 2147483648),
    (t) => (t.bash.result.stdoutIncomplete = "false"),
    (t) => (t.bash.extra = true),
  ]) {
    const invalid = clone(candidate);
    mutate(invalid.tasks[0].runs[0].tools[0]);
    assert.throws(() => decodeAppSnapshot(invalid));
  }
});

test("ManageScheduledTasks presentations carry the Host's preview and result text", () => {
  const plan = {
    id: "7",
    title: "AI news",
    instruction: "Summarize the news.",
    schedule: { kind: "weekly", time: "09:00", weekdays: [1, 3] },
    timezone: "Asia/Shanghai",
    nextRun: "2026-12-17T09:00+08:00",
    model: "DeepSeek V3",
    approvalMode: "auto_review",
  };
  const update = decodeScheduledTasksPermissionPresentation(
    {
      kind: "scheduled_tasks",
      action: "update",
      task: plan,
      after: {
        schedule: { kind: "daily", time: "10:00" },
        timezone: "Asia/Shanghai",
        nextRun: "2026-12-17T10:00+08:00",
      },
    },
    "pendingUi.presentation",
    "host",
    "ManageScheduledTasks",
  );
  assert.equal(update.action, "update");
  assert.deepEqual(update.task.schedule.weekdays, [1, 3]);
  assert.equal(update.after.schedule.time, "10:00");
  assert.equal(update.after.title, null);
  const refusal = decodeScheduledTasksPermissionPresentation(
    { kind: "scheduled_tasks", action: "update", refusal: "too_wide" },
    "pendingUi.presentation",
    "host",
    "ManageScheduledTasks",
  );
  assert.equal(refusal.refusal, "too_wide");
  // Only the Host's own tool carries the preview.
  assert.throws(() =>
    decodeScheduledTasksPermissionPresentation(
      { kind: "scheduled_tasks", action: "list" },
      "pendingUi.presentation",
      "mcp",
      "ManageScheduledTasks",
    ),
  );
  assert.throws(() =>
    decodeScheduledTasksPermissionPresentation(
      {
        kind: "scheduled_tasks",
        action: "create",
        task: { ...plan, extra: 1 },
      },
      "pendingUi.presentation",
      "host",
      "ManageScheduledTasks",
    ),
  );

  const item = {
    id: "7",
    revision: "3",
    title: "AI news",
    instruction: "Summarize the news.",
    schedule: { kind: "daily", time: "10:00" },
    timezone: "Asia/Shanghai",
    nextRun: "2026-12-17T10:00+08:00",
    state: "active",
    approvalMode: "auto_review",
    model: "DeepSeek V3",
    editableHere: true,
  };
  const updated = decodeScheduledTasksToolResult(
    JSON.stringify({
      status: "updated",
      changed: ["schedule"],
      before: {
        schedule: { kind: "daily", time: "09:00" },
        timezone: "Asia/Shanghai",
      },
      task: item,
      message: "Updated.",
    }),
    "result",
  );
  assert.equal(updated.status, "updated");
  assert.deepEqual(updated.changed, ["schedule"]);
  assert.equal(updated.beforeSchedule.time, "09:00");
  assert.equal(updated.task.nextRun, "2026-12-17T10:00+08:00");
  assert.deepEqual(
    decodeScheduledTasksToolResult(
      '{"status":"refused","reason":"needs_attention","attention":"signed_out","message":"m"}',
      "result",
    ),
    { status: "refused", reason: "needs_attention", message: "m" },
  );
  // Text that is not the Host's result shape shows no card.
  assert.equal(
    decodeScheduledTasksToolResult("Permission denied", "result"),
    null,
  );

  const candidate = clone(fixture);
  const tool = {
    afterOutputCount: null,
    id: "tool-1",
    order: "1",
    name: "ManageScheduledTasks",
    bash: null,
    presentation: {
      kind: "scheduled_tasks",
      action: "create",
      paused: null,
      result: JSON.stringify({
        status: "created",
        task: item,
        message: "Created.",
      }),
    },
    errorDetail: null,
    mcpToolName: null,
    connectorNamespace: null,
    approvalRequestId: null,
    input: "{}",
    progress: "",
    content: "result",
    state: "completed",
    isError: false,
    elapsedMs: "1",
    inputTruncated: false,
    progressTruncated: false,
    contentTruncated: false,
    redacted: false,
    fileRefs: [],
  };
  candidate.tasks[0].runs[0].tools = [tool];
  const decoded = decodeAppSnapshot(candidate).tasks[0].runs[0].tools[0];
  assert.equal(decoded.presentation.result.status, "created");
  assert.equal(decoded.presentation.result.task.title, "AI news");
  const running = clone(fixture);
  running.tasks[0].runs[0].tools = [{ ...tool, state: "running" }];
  assert.throws(() => decodeAppSnapshot(running));
  const misnamed = clone(fixture);
  misnamed.tasks[0].runs[0].tools = [{ ...tool, name: "ManageMcp" }];
  assert.throws(() => decodeAppSnapshot(misnamed));
});

test("typed built-in Tool presentations remain identity-bound and terminal-safe", () => {
  const presentations = [
    [
      "Read",
      { kind: "read", target: "/workspace/main.ts", offset: "1", limit: "20" },
    ],
    ["Write", { kind: "write", target: "/workspace/main.ts" }],
    ["Edit", { kind: "edit", target: "/workspace/main.ts" }],
    ["Skill", { kind: "skill", target: "frontend-design" }],
    ["Glob", { kind: "glob", pattern: "**/*.ts", scope: "/workspace" }],
    [
      "Grep",
      {
        kind: "grep",
        pattern: "TODO",
        scope: "/workspace",
        include: "*.ts",
      },
    ],
    [
      "BashOutput",
      {
        kind: "bash_output",
        jobId: "job-1",
        result: {
          status: "exited",
          stdout: "done",
          stderr: "",
          stdoutIncomplete: false,
          stderrIncomplete: false,
        },
      },
    ],
    ["KillShell", { kind: "kill_shell", jobId: "job-1" }],
    ["WebSearch", { kind: "web_search", query: "release notes" }],
    [
      "WebFetch",
      {
        kind: "web_fetch",
        url: "https://example.com",
        prompt: null,
        result: {
          url: "https://example.com",
          bytes: "12",
          content: "hello world",
        },
      },
    ],
  ];
  for (const [name, presentation] of presentations) {
    const candidate = clone(fixture);
    candidate.tasks[0].runs[0].tools = [
      {
        afterOutputCount: null,
        id: "tool-1",
        order: "1",
        name,
        bash: null,
        presentation,
        errorDetail: null,
        mcpToolName: null,
        connectorNamespace: null,
        approvalRequestId: null,
        input: "{}",
        progress: "",
        content: "result",
        state: "completed",
        isError: false,
        elapsedMs: "1",
        inputTruncated: false,
        progressTruncated: false,
        contentTruncated: false,
        redacted: false,
        fileRefs: [],
      },
    ];
    assert.deepEqual(decodeAppSnapshot(candidate), candidate);
  }

  const mismatch = clone(fixture);
  mismatch.tasks[0].runs[0].tools = [
    {
      afterOutputCount: null,
      id: "tool-1",
      order: "1",
      name: "Read",
      bash: null,
      presentation: { kind: "web_search", query: "wrong identity" },
      errorDetail: null,
      mcpToolName: null,
      connectorNamespace: null,
      approvalRequestId: null,
      input: "{}",
      progress: "",
      content: "",
      state: "completed",
      isError: false,
      elapsedMs: "1",
      inputTruncated: false,
      progressTruncated: false,
      contentTruncated: false,
      redacted: false,
      fileRefs: [],
    },
  ];
  assert.throws(
    () => decodeAppSnapshot(mismatch),
    /presentation does not match tool identity/,
  );

  const invalidError = clone(mismatch);
  invalidError.tasks[0].runs[0].tools[0].presentation = null;
  invalidError.tasks[0].runs[0].tools[0].errorDetail = "failed";
  assert.throws(
    () => decodeAppSnapshot(invalidError),
    /error detail requires a failed tool/,
  );
});

test("the canonical App fixture decodes without normalization", () => {
  assert.deepEqual(decodeAppSnapshot(fixture), fixture);

  const inconsistentPersistence = clone(fixture);
  inconsistentPersistence.capabilities.taskHistoryPersistence = true;
  assert.throws(
    () => decodeAppSnapshot(inconsistentPersistence),
    /availability and health must agree/,
  );

  const recoverableWithoutFileCapability = clone(fixture);
  recoverableWithoutFileCapability.capabilities.taskHistoryPersistenceHealth =
    "read_failed";
  assert.deepEqual(
    decodeAppSnapshot(recoverableWithoutFileCapability),
    recoverableWithoutFileCapability,
  );

  const impossibleRecovery = clone(fixture);
  impossibleRecovery.capabilities.taskHistoryRecoveryAvailable = true;
  assert.throws(
    () => decodeAppSnapshot(impossibleRecovery),
    /recovery requires recoverable persistence health/,
  );
});

test("retained Task history count is a strict wire integer", () => {
  const retained = clone(fixture);
  retained.capabilities.retainedTaskHistoryCount = "3";
  assert.deepEqual(decodeAppSnapshot(retained), retained);

  const invalidCount = clone(fixture);
  invalidCount.capabilities.retainedTaskHistoryCount = 3;
  assert.throws(() => decodeAppSnapshot(invalidCount));
});

test("read-only Tasks expose one unavailable continuation state", () => {
  const readOnly = clone(fixture);
  const task = readOnly.tasks[0];
  task.activeOperation = null;
  task.currentRunId = "0";
  task.currentRunPhase = null;
  task.runs[0].phase = "interrupted";
  task.runs[0].activity = null;
  task.runs[0].terminal = terminal("interrupted", "app_shutdown");
  task.binding.availability = "unavailable";
  task.binding.unavailableReason = "runtime_detached";
  task.continuationAvailable = false;
  task.continuationUnavailableReason = "history_read_only";
  task.continuationRecoveryAvailable = false;
  assert.deepEqual(decodeAppSnapshot(readOnly), readOnly);
});

test("completion receipt is a strict latest terminal completed Run identity", () => {
  const completed = clone(fixture);
  const task = completed.tasks[0];
  task.activeOperation = null;
  task.currentRunId = "0";
  task.currentRunPhase = null;
  task.runs[0].phase = "completed";
  task.runs[0].activity = null;
  task.runs[0].terminal = terminal("completed");
  task.unreadCompletionRunId = task.runs[0].id;
  assert.deepEqual(decodeAppSnapshot(completed), completed);

  for (const mutate of [
    (candidate) => (candidate.tasks[0].unreadCompletionRunId = "99"),
    (candidate) => (candidate.tasks[0].runs[0].terminal = terminal("failed")),
    (candidate) => (candidate.tasks[0].archived = true),
    (candidate) => delete candidate.tasks[0].unreadCompletionRunId,
  ]) {
    const invalid = clone(completed);
    mutate(invalid);
    assert.throws(() => decodeAppSnapshot(invalid));
  }

  assert.deepEqual(
    decodeTaskCompletionSeenResult(
      { taskId: "3", runId: "7", marked: false },
      "3",
      "7",
    ),
    { taskId: "3", runId: "7", marked: false },
  );
  assert.throws(() =>
    decodeTaskCompletionSeenResult(
      { taskId: "3", runId: "8", marked: true },
      "3",
      "7",
    ),
  );
});

test("Task MCP authority is an exact immutable creation-time fact", () => {
  for (const authority of [
    { kind: "ready", selection: "selected" },
    { kind: "ready", selection: "none" },
    { kind: "unavailable", selection: null },
  ]) {
    const candidate = clone(fixture);
    candidate.tasks[0].mcpAuthority = authority;
    assert.deepEqual(decodeAppSnapshot(candidate), candidate);
  }

  const mixed = clone(fixture);
  mixed.tasks[0].mcpAuthority = {
    kind: "unavailable",
    selection: "selected",
  };
  assert.throws(() => decodeAppSnapshot(mixed), /cannot have a selection/);
});

test("durable Metask intent remains decodable when the current catalog is unavailable", () => {
  const catalogUnavailable = clone(fixture);
  catalogUnavailable.models = modelsUnavailableFixture;
  catalogUnavailable.account = {
    state: "signed_out",
    actions: {
      cancel: false,
      retry: false,
      login: false,
      logout: false,
      clear: false,
    },
    unreachable: false,
    attempt: null,
    accountId: "",
    displayName: "",
    emailHint: "",
    phoneHint: "",
    errorCode: "none",
    safeDiagnostic: "",
    summary: emptyAccountSummary,
    avatarRevision: null,
  };
  catalogUnavailable.newTaskAdmission = {
    available: true,
    reason: "none",
    metask: "none",
  };

  assert.deepEqual(
    decodeAppSnapshot(catalogUnavailable).models,
    modelsUnavailableFixture,
  );
});

test("Account publishes no concurrency allowance, wallet or usage totals", () => {
  for (const mutate of [
    (value) => (value.account.concurrencyLimit = null),
    (value) => (value.account.summary.wallet = {}),
    (value) => (value.account.summary.usage = {}),
  ]) {
    const invalid = clone(fixture);
    mutate(invalid);
    assert.throws(() => decodeAppSnapshot(invalid), /expected keys/);
  }
});

test("the VIP level is a whole number the Host learned, or not known, and only a signed-in account's", () => {
  for (const vipLevel of [null, 0, 1, 5, 99]) {
    const candidate = clone(fixture);
    candidate.account.summary.vipLevel = vipLevel;
    assert.deepEqual(decodeAppSnapshot(candidate), candidate);
  }
  for (const vipLevel of [undefined, -1, 1.5, 100, "1", true, {}]) {
    const candidate = clone(fixture);
    if (vipLevel === undefined) delete candidate.account.summary.vipLevel;
    else candidate.account.summary.vipLevel = vipLevel;
    assert.throws(() => decodeAppSnapshot(candidate), /summary/);
  }
  const checking = clone(fixture);
  Object.assign(checking.account, {
    state: "checking",
    accountId: "",
    displayName: "",
    emailHint: "",
    phoneHint: "",
  });
  assert.doesNotThrow(() => decodeAppSnapshot(checking));
  checking.account.summary.vipLevel = 0;
  assert.throws(
    () => decodeAppSnapshot(checking),
    /a non-authenticated Account must hide its summary/,
  );
});

test("a catalog model's VIP lock names the level that opens it, or none", () => {
  for (const vipLock of [
    null,
    { minLevel: null },
    { minLevel: 1 },
    { minLevel: 5 },
  ]) {
    const candidate = clone(fixture);
    candidate.models.providers[0].models[0].vipLock = vipLock;
    assert.deepEqual(decodeAppSnapshot(candidate), candidate);
  }
  for (const vipLock of [
    undefined,
    true,
    {},
    { minLevel: 0 },
    { minLevel: 100 },
    { minLevel: "3" },
    { minLevel: 3, locked: true },
  ]) {
    const candidate = clone(fixture);
    const model = candidate.models.providers[0].models[0];
    if (vipLock === undefined) delete model.vipLock;
    else model.vipLock = vipLock;
    assert.throws(() => decodeAppSnapshot(candidate));
  }
});

test("Models health that cannot be trusted crosses the strict snapshot decoder", () => {
  for (const health of ["read_failed", "outcome_unknown"]) {
    const untrusted = clone(fixture);
    untrusted.models.availability = "unavailable";
    untrusted.models.persistenceHealth = health;
    untrusted.models.errorCode = "persistence_unavailable";
    untrusted.newTaskAdmission = {
      available: true,
      reason: "none",
      metask: "none",
    };
    assert.deepEqual(decodeAppSnapshot(untrusted), untrusted);
  }
  const suspended = clone(fixture);
  suspended.models.providers[0].errorCode = "account_suspended";
  assert.deepEqual(decodeAppSnapshot(suspended), suspended);
});

test("attachment results enforce opaque grants and atomic typed outcomes", () => {
  const ready = {
    status: "ready",
    attachments: [
      {
        token: "a".repeat(48),
        kind: "image",
        format: "webp",
        displayName: "reference.webp",
        sizeBytes: "2048",
      },
      {
        token: "b".repeat(48),
        kind: "file",
        displayName: "spec.pdf",
        sizeBytes: "4096",
      },
    ],
  };
  assert.deepEqual(decodeAttachmentChooseResult(ready), ready);
  assert.deepEqual(decodeAttachmentChooseResult({ status: "cancelled" }), {
    status: "cancelled",
  });
  assert.deepEqual(
    decodeAttachmentChooseResult({
      status: "rejected",
      reason: "file_too_large",
    }),
    { status: "rejected", reason: "file_too_large" },
  );
  assert.throws(
    () =>
      decodeAttachmentChooseResult({
        ...ready,
        attachments: [{ ...ready.attachments[0], token: "physical/path.png" }],
      }),
    /invalid attachment token/,
  );
  assert.throws(
    () =>
      decodeAttachmentChooseResult({
        ...ready,
        attachments: [{ ...ready.attachments[1], kind: "pdf" }],
      }),
    /attachments\[0\].kind: unexpected value for enum/,
  );
  assert.throws(
    () =>
      decodeAttachmentChooseResult({
        ...ready,
        attachments: [{ ...ready.attachments[1], format: "pdf" }],
      }),
    /expected keys/,
  );
  assert.deepEqual(decodeAttachmentReleaseResult({ released: true }), {
    released: true,
  });
});

test("a multimodal message's selected Skill decodes from the independent Host fixture", () => {
  const snapshot = clone(fixture);
  snapshot.tasks[0].runs[0].input = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/multimodal-skill-input.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  assert.deepEqual(decodeAppSnapshot(snapshot), snapshot);
  assert.equal(snapshot.tasks[0].runs[0].input.skill.invocationName, "xlsx");

  // The Skill key is required, holds exactly its four facts, and never
  // carries the Skill's arguments: the text is the user's message.
  const missing = clone(snapshot);
  delete missing.tasks[0].runs[0].input.skill;
  assert.throws(() => decodeAppSnapshot(missing), /expected keys/);
  const extended = clone(snapshot);
  extended.tasks[0].runs[0].input.skill.argumentValues = ["x"];
  assert.throws(() => decodeAppSnapshot(extended), /expected keys/);
  const nameless = clone(snapshot);
  nameless.tasks[0].runs[0].input.skill.invocationName = "";
  assert.throws(() => decodeAppSnapshot(nameless), /invocationName/);
});

test("what a message quotes decodes from the independent Host fixture, beside its words", () => {
  const snapshot = clone(fixture);
  const input = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/quoted-input.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  snapshot.tasks[0].runs[0].input = input;
  assert.deepEqual(decodeAppSnapshot(snapshot), snapshot);
  assert.deepEqual(
    input.quotes.map((quote) => quote.source),
    ["assistant", "user", "inbox"],
  );
  // The key is there only for something quoted, and each quote is exact.
  for (const quotes of [
    [],
    null,
    [{ source: "tool", text: "a" }],
    [{ source: "user", text: " " }],
    [{ source: "user", text: "a", runId: "1" }],
  ]) {
    const invalid = clone(snapshot);
    invalid.tasks[0].runs[0].input.quotes = quotes;
    assert.throws(() => decodeAppSnapshot(invalid));
  }
});

test("multimodal Run history keeps only ordered safe attachment metadata", () => {
  const snapshot = clone(fixture);
  snapshot.tasks[0].runs[0].input = {
    kind: "multimodal",
    text: "Compare these",
    attachments: [
      {
        kind: "image",
        format: "png",
        displayName: "diagram.png",
        sizeBytes: "128",
        media: true,
        redacted: false,
      },
      {
        kind: "image",
        format: "webp",
        displayName: "brief.webp",
        sizeBytes: "256",
        media: false,
        redacted: false,
      },
    ],
    skill: null,
    redacted: false,
  };
  assert.deepEqual(decodeAppSnapshot(snapshot), snapshot);

  const leaked = clone(snapshot);
  leaked.tasks[0].runs[0].input.attachments[0].path = "/tmp/diagram.png";
  assert.throws(() => decodeAppSnapshot(leaked), /expected keys/);

  // Whether a chip has media to ask for is a required fact, and it is a fact
  // about an image: a file attachment never carries it, and neither carries
  // the identity itself.
  const unstated = clone(snapshot);
  delete unstated.tasks[0].runs[0].input.attachments[0].media;
  assert.throws(() => decodeAppSnapshot(unstated), /expected keys/);
  const identity = clone(snapshot);
  identity.tasks[0].runs[0].input.attachments[0].media = {
    originalName: "0".repeat(32),
  };
  assert.throws(
    () => decodeAppSnapshot(identity),
    /attachments\[0\].media: expected boolean/,
  );

  const retiredPdf = clone(snapshot);
  retiredPdf.tasks[0].runs[0].input.attachments[1].kind = "pdf";
  retiredPdf.tasks[0].runs[0].input.attachments[1].format = "pdf";
  assert.throws(
    () => decodeAppSnapshot(retiredPdf),
    /attachments\[1\].kind: unexpected value for enum/,
  );
});

test("App snapshot hard cut rejects retired provider fields", () => {
  const retiredApiKey = clone(fixture);
  retiredApiKey.models.providers[0].apiKeys = [];
  assert.throws(() => decodeAppSnapshot(retiredApiKey), /expected keys/);

  const retiredBinding = clone(fixture);
  retiredBinding.tasks[0].binding.provider = "anthropic";
  delete retiredBinding.tasks[0].binding.protocol;
  assert.throws(() => decodeAppSnapshot(retiredBinding), /expected keys/);

  const retiredExecutionRoot = clone(fixture);
  retiredExecutionRoot.execution = {
    state: "ready",
    defaultSource: "metask",
    activeSource: "metask",
    activeGeneration: "1",
    taskCreationAvailable: true,
    errorCode: "none",
  };
  delete retiredExecutionRoot.newTaskAdmission;
  assert.throws(() => decodeAppSnapshot(retiredExecutionRoot), /expected keys/);
});

test("model metadata preserves nullable declarations and exact positive u64 limits", () => {
  for (const declaration of [null, true, false]) {
    const candidate = clone(fixture);
    const metadata = candidate.models.providers[0].models[0].metadata;
    for (const [key, value] of Object.entries(metadata.capabilities)) {
      if (value !== null && typeof value === "object") {
        for (const child of Object.keys(value)) value[child] = declaration;
      } else {
        metadata.capabilities[key] = declaration;
      }
    }
    metadata.maxInputTokens =
      declaration === null ? null : "18446744073709551615";
    metadata.maxOutputTokens = declaration === null ? null : "1";
    assert.deepEqual(decodeAppSnapshot(candidate), candidate);
  }
});

test("a catalog model's reasoning effort is Host's offered efforts and its choice, or nothing", () => {
  for (const reasoningEffort of [
    null,
    { efforts: ["low", "high"], selected: "low" },
    { efforts: ["low", "high", "max"], selected: "max" },
    { efforts: ["minimal", "medium", "xhigh"], selected: "medium" },
  ]) {
    const candidate = clone(fixture);
    candidate.models.providers[0].models[0].reasoningEffort = reasoningEffort;
    assert.deepEqual(decodeAppSnapshot(candidate), candidate);
  }
  for (const reasoningEffort of [
    undefined,
    { efforts: ["high"], selected: "high" },
    { efforts: ["low", "low"], selected: "low" },
    { efforts: ["none", "high"], selected: "high" },
    { efforts: ["low", "turbo"], selected: "low" },
    { efforts: ["low", "high"], selected: "max" },
    { efforts: ["low", "high"], selected: null },
    { efforts: ["low", "high"] },
    { efforts: ["low", "high"], selected: "high", default: "high" },
  ]) {
    const candidate = clone(fixture);
    const model = candidate.models.providers[0].models[0];
    if (reasoningEffort === undefined) delete model.reasoningEffort;
    else model.reasoningEffort = reasoningEffort;
    assert.throws(() => decodeAppSnapshot(candidate));
  }
});

test("a Task shows the effort of its next Run, or none", () => {
  for (const reasoningEffort of [null, "minimal", "medium", "max"]) {
    const candidate = clone(fixture);
    candidate.tasks[0].reasoningEffort = reasoningEffort;
    assert.deepEqual(decodeAppSnapshot(candidate), candidate);
  }
  for (const reasoningEffort of [undefined, "none", "unset", "", 1]) {
    const candidate = clone(fixture);
    if (reasoningEffort === undefined)
      delete candidate.tasks[0].reasoningEffort;
    else candidate.tasks[0].reasoningEffort = reasoningEffort;
    assert.throws(() => decodeAppSnapshot(candidate));
  }
});

test("model metadata rejects missing fields, coercion and overflowing limits", () => {
  const changes = [
    (model) => {
      delete model.metadata;
    },
    (model) => {
      model.metadata = null;
    },
    (model) => {
      model.metadata.unexpected = true;
    },
    (model) => {
      model.metadata.capabilities.unexpected = true;
    },
  ];
  for (const field of ["maxInputTokens", "maxOutputTokens"]) {
    for (const value of [
      undefined,
      1024,
      "0",
      "-1",
      "01",
      "1.5",
      "1e3",
      "18446744073709551616",
    ]) {
      changes.push((model) => {
        model.metadata[field] = value;
      });
    }
  }
  const caps = fixture.models.providers[0].models[0].metadata.capabilities;
  for (const [key, value] of Object.entries(caps)) {
    for (const invalid of [undefined, null, true, []]) {
      if (value !== null && typeof value === "object") {
        changes.push((model) => {
          model.metadata.capabilities[key] = invalid;
        });
      }
    }
    const paths =
      value !== null && typeof value === "object"
        ? Object.keys(value).map((child) => [key, child])
        : [[key]];
    for (const path of paths) {
      for (const invalid of [undefined, "true", 0, {}]) {
        changes.push((model) => {
          let target = model.metadata.capabilities;
          for (const segment of path.slice(0, -1)) target = target[segment];
          target[path.at(-1)] = invalid;
        });
      }
    }
  }
  for (const change of changes) {
    const candidate = clone(fixture);
    change(candidate.models.providers[0].models[0]);
    assert.throws(() => decodeAppSnapshot(candidate), /metadata/);
  }
});

test("file references expose only preview identity and presentation", () => {
  const referenced = clone(fixture);
  referenced.tasks[0].runs[0].tools = [
    {
      afterOutputCount: null,
      id: "tool-1",
      order: "1",
      name: "Read",
      bash: null,
      presentation: null,
      errorDetail: null,
      mcpToolName: null,
      connectorNamespace: null,
      approvalRequestId: null,
      input: "{}",
      progress: "",
      content: "ok",
      state: "completed",
      isError: false,
      elapsedMs: "1",
      inputTruncated: false,
      progressTruncated: false,
      contentTruncated: false,
      redacted: false,
      fileRefs: [
        {
          id: "file-3-1-1-1",
          title: "main.zig",
          displayPath: "src/main.zig",
        },
      ],
    },
  ];
  assert.deepEqual(decodeAppSnapshot(referenced), referenced);

  const legacyShape = clone(referenced);
  legacyShape.tasks[0].runs[0].tools[0].fileRefs[0].kind = "read";
  assert.throws(() => decodeAppSnapshot(legacyShape), /expected keys/);
});

test("file preview response is exact and non-ready states cannot carry bytes", () => {
  assert.deepEqual(
    decodeFilePreview({
      state: "ready",
      content: "const answer = 42;",
      truncated: true,
      redacted: false,
    }),
    {
      state: "ready",
      content: "const answer = 42;",
      truncated: true,
      redacted: false,
    },
  );
  assert.deepEqual(
    decodeFilePreview({
      state: "changing",
      content: "",
      truncated: false,
      redacted: false,
    }),
    {
      state: "changing",
      content: "",
      truncated: false,
      redacted: false,
    },
  );
  assert.throws(
    () =>
      decodeFilePreview({
        state: "restricted",
        content: "leaked",
        truncated: false,
        redacted: false,
      }),
    /non-ready preview must not publish content/,
  );
  assert.throws(
    () =>
      decodeFilePreview({
        state: "ready",
        content: "ok",
        truncated: false,
        redacted: false,
        path: "src/main.zig",
      }),
    /expected keys/,
  );
});

test("resource-limited Run terminal crosses the Host to Renderer contract", () => {
  const resourceLimited = clone(fixture);
  const task = resourceLimited.tasks[0];
  task.activeOperation = null;
  task.currentRunId = "0";
  task.currentRunPhase = null;
  task.runs[0].phase = "stopped";
  task.runs[0].activity = null;
  task.runs[0].terminal = terminal("stopped", "resource_limit");

  assert.deepEqual(decodeAppSnapshot(resourceLimited), resourceLimited);
});

test("typed Agent failures cross the Host to Renderer contract", () => {
  for (const cause of [
    "agent_failure",
    "provider_failure",
    "tool_failure",
    "image_input_unsupported",
    "event_payload_too_large",
    "queue_capacity_failure",
  ]) {
    const agentFailure = clone(fixture);
    const task = agentFailure.tasks[0];
    task.activeOperation = null;
    task.currentRunId = "0";
    task.currentRunPhase = null;
    task.runs[0].phase = "failed";
    task.runs[0].activity = null;
    task.runs[0].terminal = terminal("failed", cause);

    assert.deepEqual(decodeAppSnapshot(agentFailure), agentFailure);
  }
});

test("recording integrity is explicit and independent from successful completion", () => {
  const value = clone(fixture);
  const task = value.tasks[0];
  task.activeOperation = null;
  task.currentRunId = "0";
  task.currentRunPhase = null;
  const run = task.runs[0];
  run.phase = "completed";
  run.activity = null;
  run.terminal = { ...terminal("completed"), recordingIncomplete: true };
  assert.equal(
    decodeAppSnapshot(value).tasks[0].runs[0].terminal.outcome,
    "completed",
  );
  for (const invalid of [null, "true", 1]) {
    run.terminal.recordingIncomplete = invalid;
    assert.throws(() => decodeAppSnapshot(value));
  }
  delete run.terminal.recordingIncomplete;
  assert.throws(() => decodeAppSnapshot(value));
});

test("event size and queue capacity retain distinct Host fixture causes", () => {
  const cases = JSON.parse(
    readFileSync(
      new URL("../src/product/control/event_failure.fixture", import.meta.url),
      "utf8",
    ),
  );
  for (const expected of cases) {
    const value = clone(fixture);
    const task = value.tasks[0];
    task.activeOperation = null;
    task.currentRunId = "0";
    task.currentRunPhase = null;
    task.runs[0].phase = "failed";
    task.runs[0].activity = null;
    task.runs[0].terminal = expected;
    assert.deepEqual(
      decodeAppSnapshot(value).tasks[0].runs[0].terminal,
      expected,
    );
  }
});

test("a terminal that shows no environment fault accepts the Host fixture", () => {
  // An ignored fault without a tool or a code, and a fault hidden for a
  // credential: neither names a fault, and the guidance follows that.
  const cases = JSON.parse(
    readFileSync(
      new URL(
        "../src/product/control/environment_fault_unshown.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  assert.equal(cases.length, 2);
  for (const expected of cases) {
    const value = clone(fixture);
    const task = value.tasks[0];
    task.activeOperation = null;
    task.currentRunId = "0";
    task.currentRunPhase = null;
    task.runs[0].phase = expected.outcome;
    task.runs[0].activity = null;
    task.runs[0].terminal = expected;
    assert.deepEqual(
      decodeAppSnapshot(value).tasks[0].runs[0].terminal,
      expected,
    );
  }
});

test("a terminal whose fault sits at the bounds history accepts decodes from the Host fixture", () => {
  // The longest tool and code a Run keeps, and an empty code: Task's
  // acceptance, history validation and this decoder hold the same bounds.
  const cases = JSON.parse(
    readFileSync(
      new URL(
        "../src/product/control/environment_fault_bounds.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  assert.equal(cases.length, 2);
  for (const expected of cases) {
    assert.equal(
      new TextEncoder().encode(expected.environmentFault.tool).length,
      64,
    );
    const value = clone(fixture);
    const task = value.tasks[0];
    task.activeOperation = null;
    task.currentRunId = "0";
    task.currentRunPhase = null;
    task.runs[0].phase = expected.outcome;
    task.runs[0].activity = null;
    task.runs[0].terminal = expected;
    assert.deepEqual(
      decodeAppSnapshot(value).tasks[0].runs[0].terminal,
      expected,
    );
  }
});

test("an environment-breaker terminal names its fault and matching guidance", () => {
  const base = clone(fixture);
  const task = base.tasks[0];
  task.activeOperation = null;
  task.currentRunId = "0";
  task.currentRunPhase = null;
  task.runs[0].phase = "failed";
  task.runs[0].activity = null;
  const terminal = (fault, guidance, cause = "environment_unavailable") => {
    const value = clone(base);
    value.tasks[0].runs[0].terminal = {
      outcome: "failed",
      cause,
      diagnosticDisposition: "absent",
      modelError: null,
      environmentFault: fault,
      recordingIncomplete: false,
      feedback: { guidance, reason: null },
      executionLoss: null,
    };
    return value;
  };
  const connector = {
    kind: "connector",
    connectorNamespace: "metateam",
    tool: "mcp__metateam__0123456789abcdef",
    code: "instance_unavailable",
  };
  const folder = {
    kind: "working_directory",
    connectorNamespace: null,
    tool: "Bash",
    code: "working_dir_unavailable",
  };
  for (const [fault, guidance] of [
    [connector, "review_connector"],
    [folder, "review_workspace"],
    [{ ...folder, kind: "command_start", code: "spawn_failed" }, "none"],
    [null, "none"],
  ]) {
    const value = terminal(fault, guidance);
    assert.deepEqual(
      decodeAppSnapshot(value).tasks[0].runs[0].terminal,
      value.tasks[0].runs[0].terminal,
    );
  }
  for (const value of [
    // A fault belongs to the breaker's cause.
    terminal(folder, "review_workspace", "tool_failure"),
    // Guidance follows the fault.
    terminal(connector, "none"),
    terminal(null, "review_connector"),
    terminal(folder, "review_connector"),
    // Only a connector names a connector.
    terminal({ ...connector, connectorNamespace: null }, "review_connector"),
    terminal({ ...folder, connectorNamespace: "files" }, "review_workspace"),
    // Bounded as the Agent bounds them.
    terminal({ ...folder, tool: "" }, "review_workspace"),
    terminal({ ...folder, code: "x".repeat(65) }, "review_workspace"),
  ])
    assert.throws(() => decodeAppSnapshot(value));
  const missing = terminal(null, "none");
  delete missing.tasks[0].runs[0].terminal.environmentFault;
  assert.throws(() => decodeAppSnapshot(missing), /expected keys/);
});

test("Run feedback is guidance and reason only: the retired input preparation is rejected", () => {
  const value = endedFixture("failed", terminal("failed", "agent_failure"));
  const run = value.tasks[0].runs[0];
  assert.deepEqual(
    decodeAppSnapshot(value).tasks[0].runs[0].terminal.feedback,
    { guidance: "none", reason: null },
  );
  for (const offerInputPreparation of [true, false]) {
    run.terminal.feedback = {
      guidance: "none",
      reason: null,
      offerInputPreparation,
    };
    assert.throws(
      () => decodeAppSnapshot(value),
      /feedback: expected keys mismatch; missing \(0\): none; unexpected fields: 1/,
    );
  }
  run.terminal.feedback = { guidance: "prepare_retry", reason: null };
  assert.throws(
    () => decodeAppSnapshot(value),
    /feedback\.guidance: unexpected value for enum/,
  );
});

test("an execution loss is recorded only for the turn a lost execution process took", () => {
  const ended = (outcome, cause, executionLoss) =>
    endedFixture(outcome, { ...terminal(outcome, cause), executionLoss });
  for (const loss of [null, "resource_exhaustion", "unexpected"])
    assert.equal(
      decodeAppSnapshot(ended("interrupted", "session_close", loss)).tasks[0]
        .runs[0].terminal.executionLoss,
      loss,
    );
  for (const value of [
    ended("interrupted", "app_shutdown", "unexpected"),
    ended("failed", "agent_failure", "resource_exhaustion"),
    ended("cancelled", "user_cancel", "unexpected"),
    ended("completed", null, "resource_exhaustion"),
  ])
    assert.throws(
      () => decodeAppSnapshot(value),
      /an execution loss belongs to a turn its process took/,
    );
  assert.throws(
    () => decodeAppSnapshot(ended("interrupted", "session_close", "crashed")),
    /executionLoss: unexpected value for enum/,
  );
  const missing = ended("interrupted", "session_close", null);
  delete missing.tasks[0].runs[0].terminal.executionLoss;
  assert.throws(
    () => decodeAppSnapshot(missing),
    /terminal: expected keys mismatch; missing \(1\): executionLoss/,
  );
});

test("the Renderer allows an execution loss exactly where the Host's history and restore do", () => {
  // The same table the Host's restore is tested against
  // (src/product/task/persistence.zig), and the rule its store's triggers
  // hold: a loss belongs to a turn that ended interrupted because its
  // Session closed.
  const cases = JSON.parse(
    readFileSync(
      new URL(
        "../src/product/task/execution_loss_terminals.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  assert.ok(cases.length >= 8);
  for (const { phase, outcome, cause, executionLoss, legal } of cases) {
    const value = endedFixture(phase, {
      ...terminal(outcome, cause),
      executionLoss,
    });
    if (legal)
      assert.equal(
        decodeAppSnapshot(value).tasks[0].runs[0].terminal.executionLoss,
        executionLoss,
      );
    else assert.throws(() => decodeAppSnapshot(value));
  }
});

test("a retry's Run says only that it is one, and its manifest excerpt is empty", () => {
  const value = endedFixture("failed", terminal("failed", "agent_failure"));
  const run = value.tasks[0].runs[0];
  run.input = { kind: "retry" };
  assert.deepEqual(decodeAppSnapshot(value).tasks[0].runs[0].input, {
    kind: "retry",
  });
  for (const extra of [{ text: "" }, { redacted: false }]) {
    run.input = { kind: "retry", ...extra };
    assert.throws(() => decodeAppSnapshot(value), /input: expected keys/);
  }
  const view = productViewFixture(fixture);
  view.taskPage.runManifest[0].excerpt = "";
  assert.equal(decodeAppSnapshot(view).taskPage.runManifest[0].excerpt, "");
});

test("a goal is what the Host tells of it, and its rounds are Runs without a message", () => {
  const goals = hostFixture("task-goal");
  const value = endedFixture("failed", terminal("failed", "agent_failure"));
  const task = value.tasks[0];
  assert.equal("goal" in decodeAppSnapshot(value).tasks[0], false);
  for (const goal of goals) {
    task.goal = goal;
    assert.deepEqual(decodeAppSnapshot(value).tasks[0].goal, goal);
  }
  for (const wrong of [
    null,
    { ...goals[0], state: "no_action" },
    { ...goals[0], runId: "1" },
    { ...goals[0], elapsedMs: "-1" },
    // What is asked of the user is said, and nothing else has a reason.
    { ...goals[0], reason: "x" },
    { ...goals[0], state: "ask" },
  ]) {
    task.goal = wrong;
    assert.throws(() => decodeAppSnapshot(value));
  }
  delete task.goal;
  task.runs[0].input = { kind: "goal" };
  assert.deepEqual(decodeAppSnapshot(value).tasks[0].runs[0].input, {
    kind: "goal",
  });
  task.runs[0].input = { kind: "goal", text: "" };
  assert.throws(() => decodeAppSnapshot(value), /input: expected keys/);
  // One that waits is nobody's message, and is never told.
  task.runs[0].input = { kind: "retry" };
  task.inputSubmissions = hostFixture("messages-returned").slice(0, 1);
  decodeAppSnapshot(value);
  task.inputSubmissions[0].input = { kind: "goal" };
  assert.throws(() => decodeAppSnapshot(value), /unexpected goal round/);
});

test("a Run's recovery is the Host's offer to retry or continue, or why a lost turn cannot be, and only for an ended turn", () => {
  const value = endedFixture("interrupted", {
    ...terminal("interrupted", "session_close"),
    executionLoss: "unexpected",
  });
  const run = value.tasks[0].runs[0];
  for (const recovery of [
    null,
    { action: "retry", blocker: null },
    { action: "continue", blocker: null },
    { action: null, blocker: "insertion_unknown" },
    { action: null, blocker: "request_unavailable" },
    { action: null, blocker: "record_unavailable" },
  ]) {
    run.recovery = recovery;
    assert.deepEqual(
      decodeAppSnapshot(value).tasks[0].runs[0].recovery,
      recovery,
    );
  }
  // A Run that simply ended carries its recovery the same way.
  const failed = endedFixture("failed", terminal("failed", "agent_failure"));
  failed.tasks[0].runs[0].recovery = { action: "continue", blocker: null };
  assert.deepEqual(decodeAppSnapshot(failed).tasks[0].runs[0].recovery, {
    action: "continue",
    blocker: null,
  });
  for (const [recovery, pattern] of [
    // An offered recovery has nothing blocking it.
    [
      { action: "continue", blocker: "insertion_unknown" },
      /recovery\.blocker: an offered recovery has no blocker/,
    ],
    [
      { action: "retry", blocker: "insertion_unknown" },
      /recovery\.blocker: an offered recovery has no blocker/,
    ],
    [{ action: null, blocker: null }, /recovery\.blocker/],
    [{ action: null, blocker: "future" }, /recovery\.blocker/],
    [{ action: "resume", blocker: null }, /recovery\.action/],
    [{ action: "continue" }, /recovery: expected keys/],
    [
      { action: "continue", blocker: null, text: "go on" },
      /recovery: expected keys/,
    ],
    ["continue", /recovery: expected object/],
  ]) {
    run.recovery = recovery;
    assert.throws(() => decodeAppSnapshot(value), pattern);
  }
  delete run.recovery;
  assert.throws(
    () => decodeAppSnapshot(value),
    /expected keys mismatch; missing \(1\): recovery/,
  );
  // The running fixture Run has not ended, so nothing can be offered for it.
  for (const recovery of [
    { action: "continue", blocker: null },
    { action: null, blocker: "record_unavailable" },
  ]) {
    const running = clone(fixture);
    running.tasks[0].runs[0].recovery = recovery;
    assert.throws(
      () => decodeAppSnapshot(running),
      /recovery: only an ended turn offers a recovery/,
    );
  }
});

test("a Run says whether the model has lost it for good, and only one the Conversation left out with no recovery can be", () => {
  const value = endedFixture("interrupted", {
    ...terminal("interrupted", "session_close"),
    executionLoss: "unexpected",
  });
  const run = value.tasks[0].runs[0];
  for (const conversationCoverage of ["included", "excluded"]) {
    run.conversationCoverage = conversationCoverage;
    run.forgotten = false;
    assert.equal(decodeAppSnapshot(value).tasks[0].runs[0].forgotten, false);
  }
  run.forgotten = true;
  assert.equal(decodeAppSnapshot(value).tasks[0].runs[0].forgotten, true);
  const refused =
    /forgotten: only an excluded turn with no recovery is forgotten/;
  for (const recovery of [
    { action: "continue", blocker: null },
    { action: null, blocker: "record_unavailable" },
  ]) {
    run.recovery = recovery;
    assert.throws(() => decodeAppSnapshot(value), refused);
  }
  run.recovery = null;
  run.conversationCoverage = "included";
  assert.throws(() => decodeAppSnapshot(value), refused);
  run.forgotten = "true";
  assert.throws(() => decodeAppSnapshot(value), /forgotten: expected boolean/);
  delete run.forgotten;
  assert.throws(
    () => decodeAppSnapshot(value),
    /expected keys mismatch; missing \(1\): forgotten/,
  );
});

test("a Run says how it left the shared conversation, and nothing when it did not", () => {
  const value = endedFixture("completed", terminal("completed"));
  const run = value.tasks[0].runs[0];
  assert.equal(
    "leftConversation" in decodeAppSnapshot(value).tasks[0].runs[0],
    false,
  );
  for (const conversationCoverage of ["included", "excluded"])
    for (const leftConversation of ["rewound", "not_saved"]) {
      Object.assign(run, { conversationCoverage, leftConversation });
      assert.equal(
        decodeAppSnapshot(value).tasks[0].runs[0].leftConversation,
        leftConversation,
      );
    }
  for (const leftConversation of [null, "saved", true]) {
    run.leftConversation = leftConversation;
    assert.throws(() => decodeAppSnapshot(value), /leftConversation/);
  }
});

test("a Run says how many files still come and how many will not, and nothing when there are none", () => {
  const value = endedFixture("stopped", terminal("stopped"));
  const run = value.tasks[0].runs[0];
  assert.equal("mediaJobs" in decodeAppSnapshot(value).tasks[0].runs[0], false);
  // As the Host writes it (src/product/control/runtime.zig, "media fetch").
  const mediaJobs = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/media-jobs.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  run.mediaJobs = mediaJobs;
  assert.deepEqual(
    decodeAppSnapshot(value).tasks[0].runs[0].mediaJobs,
    mediaJobs,
  );
  for (const invalid of [
    null,
    { video: mediaJobs.video },
    { ...mediaJobs, audio: { ...mediaJobs.audio, making: -1 } },
    { ...mediaJobs, audio: { ...mediaJobs.audio, id: "vid_1" } },
    { ...mediaJobs, audio: { making: 0, lost: 0 } },
  ]) {
    run.mediaJobs = invalid;
    assert.throws(() => decodeAppSnapshot(value), /mediaJobs/);
  }
  // A call may leave its file to the Host while the turn works on.
  const working = clone(fixture);
  working.tasks[0].runs[0].mediaJobs = mediaJobs;
  assert.deepEqual(
    decodeAppSnapshot(working).tasks[0].runs[0].mediaJobs,
    mediaJobs,
  );
});

test("the snapshot context says what starting the execution process meets now", () => {
  for (const availability of ["available", "held", "deferred", "paused"])
    for (const restartAvailable of availability === "available"
      ? [false]
      : [false, true]) {
      const value = clone(fixture);
      value.execution = { availability, restartAvailable };
      assert.deepEqual(decodeAppSnapshot(value).execution, value.execution);
    }
  for (const refusal of ["shared_folder_moved", "shared_folder_unusable"]) {
    const value = clone(fixture);
    value.execution = {
      availability: "paused",
      restartAvailable: true,
      refusal,
    };
    assert.deepEqual(decodeAppSnapshot(value).execution, value.execution);
  }
  for (const [execution, pattern] of [
    // Nothing holds starts back, so there is nothing to restart.
    [
      { availability: "available", restartAvailable: true },
      /execution: nothing holds starts back/,
    ],
    [
      { availability: "stopped", restartAvailable: false },
      /execution\.availability: unexpected value for enum/,
    ],
    [
      { availability: "paused", restartAvailable: "yes" },
      /execution\.restartAvailable: expected boolean/,
    ],
    [{ availability: "paused" }, /execution: expected keys/],
    // Only a refusal pauses starts for a reason, and only a known one.
    [
      {
        availability: "held",
        restartAvailable: true,
        refusal: "shared_folder_moved",
      },
      /execution: a refusal pauses starts/,
    ],
    [
      { availability: "paused", restartAvailable: true, refusal: null },
      /execution\.refusal/,
    ],
    [
      { availability: "paused", restartAvailable: true, reason: "lost" },
      /execution: expected keys/,
    ],
    [null, /execution: expected object/],
  ]) {
    const value = clone(fixture);
    value.execution = execution;
    assert.throws(() => decodeAppSnapshot(value), pattern);
  }
  const view = productViewFixture(fixture);
  delete view.context.execution;
  assert.throws(
    () => decodeScopedSnapshot(view),
    /\$\.context: expected keys mismatch; missing \(1\): execution/,
  );
});

test("a message stopped before it started may keep its copy for one resend, as a failed one may", () => {
  const value = clone(fixture);
  const task = value.tasks[0];
  const submission = (operationId) => ({
    operationId,
    receivedAtUnixMs: "1792390000000",
    presentationOrder: null,
    anchorRunId: task.runs[0].id,
    afterOutputCount: 0,
  });
  task.inputSubmissions = [
    {
      submission: submission("stopped"),
      input: { kind: "text", text: "later", redacted: false },
      state: "cancelled",
      reason: null,
      queue: null,
      retryAvailable: true,
    },
    {
      submission: submission("failed"),
      input: { kind: "text", text: "refused", redacted: false },
      state: "failed",
      reason: "previous_run_ended",
      queue: null,
      retryAvailable: true,
    },
  ];
  assert.deepEqual(decodeAppSnapshot(value), value);
  // Without its copy, a stopped message can still be deleted, not resent.
  const withoutCopy = clone(value);
  delete withoutCopy.tasks[0].inputSubmissions[0].retryAvailable;
  assert.deepEqual(decodeAppSnapshot(withoutCopy), withoutCopy);
  for (const change of [
    (input) => (input.retryAvailable = false),
    (input) => (input.state = "interrupted"),
    (input) => {
      input.state = "waiting";
      input.queue = {
        phase: "queued",
        insertBlocker: null,
        insertNotice: null,
      };
    },
  ]) {
    const invalid = clone(value);
    change(invalid.tasks[0].inputSubmissions[0]);
    assert.throws(
      () => decodeAppSnapshot(invalid),
      /Retry requires a failed or stopped input/,
    );
  }
});

test("Task model intent is a source-qualified durable fact independent of installed and default models", () => {
  const snapshot = clone(fixture);
  snapshot.tasks[0].modelIntent = {
    modelRef: { sourceId: "another-provider", modelId: "next-model" },
    selectionRevision: "9",
    state: "committed",
  };
  assert.deepEqual(decodeAppSnapshot(snapshot), snapshot);
  assert.notEqual(
    snapshot.tasks[0].modelIntent.modelRef.modelId,
    snapshot.tasks[0].binding.model,
  );
  // A legacy record must not inherit a source from today's global catalog.
  snapshot.tasks[0].modelIntent = null;
  assert.equal(decodeAppSnapshot(snapshot).tasks[0].modelIntent, null);
});

test("Task model intent rejects missing or extended wire shapes and invalid revisions", () => {
  const valid = {
    modelRef: { sourceId: "provider", modelId: "model" },
    selectionRevision: "1",
    state: "committed",
  };
  const missing = clone(fixture);
  delete missing.tasks[0].modelIntent;
  assert.throws(() => decodeAppSnapshot(missing), /modelIntent/);
  for (const invalid of [
    {},
    { ...valid, modelRef: null },
    { ...valid, modelRef: { sourceId: "provider" } },
    { ...valid, modelRef: { sourceId: "", modelId: "model" } },
    { ...valid, modelRef: { ...valid.modelRef, apiKey: "forbidden" } },
    { ...valid, credential: "forbidden" },
    ...["0", "01", "-1", "18446744073709551616", 1, null].map(
      (selectionRevision) => ({ ...valid, selectionRevision }),
    ),
  ]) {
    const bad = clone(fixture);
    bad.tasks[0].modelIntent = invalid;
    assert.throws(() => decodeAppSnapshot(bad), /modelIntent/);
  }
});

test("Task model selection availability is a strict Host-owned projection", () => {
  for (const availability of [
    "available",
    "catalog_loading",
    "catalog_unavailable",
    "task_unavailable",
  ]) {
    const snapshot = clone(fixture);
    snapshot.tasks[0].modelSelectionAvailability = availability;
    assert.deepEqual(decodeAppSnapshot(snapshot), snapshot);
  }

  for (const retired of [
    "execution_replacing",
    "runtime_detached",
    "unsupported_source",
    "authority_changed",
  ]) {
    const snapshot = clone(fixture);
    snapshot.tasks[0].modelSelectionAvailability = retired;
    assert.throws(
      () => decodeAppSnapshot(snapshot),
      /modelSelectionAvailability/,
    );
  }

  const missing = clone(fixture);
  delete missing.tasks[0].modelSelectionAvailability;
  assert.throws(() => decodeAppSnapshot(missing), /modelSelectionAvailability/);

  const unknown = clone(fixture);
  unknown.tasks[0].modelSelectionAvailability = "provider_failed";
  assert.throws(() => decodeAppSnapshot(unknown), /modelSelectionAvailability/);
});

test("Automatic Workspace current catalog uses the Host authority without project controls", () => {
  const automatic = clone(fixture);
  automatic.workspaces[0].kind = "automatic";
  automatic.workspaces[0].projectEntry = false;
  automatic.tasks[0].projectId = null;
  automatic.workspaces[0].recentOrder = "0";
  assert.deepEqual(decodeAppSnapshot(automatic), automatic);
  automatic.workspaces[0].recentOrder = "1";
  assert.throws(() => decodeAppSnapshot(automatic), /Task-owned/);
});

test("automatic Workspace projection is one-to-one and capability-gated", () => {
  const automatic = clone(fixture);
  automatic.capabilities.automaticWorkspaces = true;
  automatic.workspaces.push({
    ...clone(fixture.workspaces[0]),
    id: "9",
    kind: "automatic",
    projectEntry: false,
    displayName: "Automatic workspace",
    canonicalRoot: "/data/workspaces/0000000000000009",
    recentOrder: "0",
    signals: { running: 0, attention: 0, failedOrInterrupted: 0 },
  });
  automatic.tasks.push({
    ...clone(fixture.tasks[0]),
    id: "4",
    recentOrder: "2",
    workspaceId: "9",
  });
  assert.deepEqual(decodeAppSnapshot(automatic), automatic);

  const missingOwner = clone(automatic);
  missingOwner.tasks.pop();
  assert.throws(() => decodeAppSnapshot(missingOwner), /exactly one Task/);

  const unavailable = clone(automatic);
  unavailable.capabilities.automaticWorkspaces = false;
  assert.deepEqual(decodeAppSnapshot(unavailable), unavailable);
});

test("Skill catalogs and typed Skill history decode without exposing loader internals", () => {
  const withSkill = clone(fixture);
  const catalog = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/skill-catalog-ready.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  withSkill.tasks[0].skillCatalog = clone(catalog);
  withSkill.tasks[0].runs[0].input = {
    kind: "skill",
    skillId: "builtin.review",
    catalogRevision: "catalog-revision",
    invocationName: "review",
    displayName: "Review",
    argumentValues: ["src/main.zig", "correctness"],
    redacted: false,
  };
  assert.deepEqual(decodeAppSnapshot(withSkill), withSkill);
  assert.equal(JSON.stringify(withSkill).includes("skillBody"), false);
  assert.equal(JSON.stringify(withSkill).includes("sourcePath"), false);

  const staleProjection = clone(withSkill);
  staleProjection.tasks[0].skillCatalog.availability = "unavailable";
  assert.throws(
    () => decodeAppSnapshot(staleProjection),
    /availability and revision must agree/,
  );

  const duplicateIdentity = clone(withSkill);
  duplicateIdentity.tasks[0].skillCatalog.skills.push(
    clone(duplicateIdentity.tasks[0].skillCatalog.skills[0]),
  );
  assert.throws(
    () => decodeAppSnapshot(duplicateIdentity),
    /identities must be unique/,
  );
});

test("Host Schedule projection fixture keeps the current Renderer contract", () => {
  const scheduled = clone(fixture);
  Object.assign(scheduled.capabilities, {
    scheduledTasks: true,
    scheduledTaskPersistence: true,
    scheduledTaskPersistenceHealth: "ready",
    backgroundScheduleWake: true,
  });
  scheduled.scheduledTasks = JSON.parse(
    readFileSync(
      new URL(
        "../src/product/schedule/renderer_projection.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  const decoded = decodeAppSnapshot(scheduled);
  assert.deepEqual(decoded.scheduledTasks, scheduled.scheduledTasks);
  assert.deepEqual(
    decoded.scheduledTasks.map((task) => task.id),
    ["1", "2", "3", "4", "5"],
  );
  assert.deepEqual(
    decoded.scheduledTasks.map((task) => task.recurrence.kind),
    ["calendar", "once", "calendar", "interval", "calendar"],
  );
});

test("Scheduled Task projection decodes recurrence and occurrence without secrets", () => {
  const scheduled = clone(fixture);
  scheduled.capabilities.scheduledTasks = true;
  scheduled.capabilities.scheduledTaskPersistence = true;
  scheduled.capabilities.scheduledTaskPersistenceHealth = "ready";
  scheduled.capabilities.backgroundScheduleWake = true;
  scheduled.tasks[0].runs[0].permissionInteraction = "noninteractive";
  scheduled.scheduledTasks = [
    {
      id: "8",
      epoch: "2",
      title: "Daily summary",
      titleRedacted: false,
      approvalMode: "manual",
      enabled: true,
      health: "ready",
      failureReason: null,
      admission: "runnable",
      binding: {
        status: "bound",
        modelRef: { sourceId: "metask", modelId: "fixture-model" },
        sourceGeneration: "1",
        protocol: "openai_chat_completions",
        reasoningEffort: null,
      },
      input: {
        kind: "text",
        text: "Summarize src",
        redacted: false,
      },
      recurrence: {
        kind: "interval",
        startAtUnixSeconds: "1800000000",
        everySeconds: "3600",
      },
      nextRunAtUnixSeconds: "1800003600",
      occurrences: [
        {
          plannedAtUnixSeconds: "1800000000",
          triggeredAtUnixSeconds: "1800000001",
          source: "timer",
          result: "submitted",
          taskId: "3",
          reason: null,
          taskOutcome: null,
          taskCause: null,
          unapprovedSteps: false,
          awaitingApproval: false,
        },
      ],
    },
  ];
  assert.deepEqual(decodeAppSnapshot(scheduled), scheduled);
  for (const reasoningEffort of ["low", "max"]) {
    const kept = clone(scheduled);
    kept.scheduledTasks[0].binding.reasoningEffort = reasoningEffort;
    assert.deepEqual(decodeAppSnapshot(kept), kept);
  }
  for (const reasoningEffort of [undefined, "none", "unset", 1]) {
    const unknown = clone(scheduled);
    if (reasoningEffort === undefined)
      delete unknown.scheduledTasks[0].binding.reasoningEffort;
    else unknown.scheduledTasks[0].binding.reasoningEffort = reasoningEffort;
    assert.throws(() => decodeAppSnapshot(unknown), /reasoningEffort/);
  }

  const blockerHistory = clone(scheduled);
  blockerHistory.scheduledTasks[0].occurrences = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/scheduled-occurrences.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  assert.deepEqual(decodeAppSnapshot(blockerHistory), blockerHistory);
  const invalidBlocker = clone(blockerHistory);
  invalidBlocker.scheduledTasks[0].occurrences[1].reason = "capacity_reached";
  assert.throws(() => decodeAppSnapshot(invalidBlocker), /blocker Task/);

  const retiredRevision = clone(scheduled);
  retiredRevision.scheduledTasks[0].binding.selectionRevision = "3";
  assert.throws(() => decodeAppSnapshot(retiredRevision));

  const retiredMigrationShape = clone(scheduled);
  retiredMigrationShape.scheduledTasks[0].enabled = false;
  retiredMigrationShape.scheduledTasks[0].health = "needs_attention";
  retiredMigrationShape.scheduledTasks[0].failureReason =
    "binding_migration_required";
  retiredMigrationShape.scheduledTasks[0].binding = {
    status: "migration_required",
    legacyExecution: {
      generation: "19",
      protocol: "anthropic_messages",
      model: "legacy-model",
    },
  };
  retiredMigrationShape.scheduledTasks[0].nextRunAtUnixSeconds = null;
  assert.throws(
    () => decodeAppSnapshot(retiredMigrationShape),
    /expected keys|unexpected enum value/,
  );

  for (const mode of ["auto_review", "full_access"]) {
    const updatedDefinitionMode = clone(scheduled);
    updatedDefinitionMode.scheduledTasks[0].approvalMode = mode;
    assert.deepEqual(
      decodeAppSnapshot(updatedDefinitionMode),
      updatedDefinitionMode,
    );
  }
  // The stored profile names are not modes, and the old field is gone.
  const storedProfileName = clone(scheduled);
  storedProfileName.scheduledTasks[0].approvalMode = "approval_required";
  assert.throws(() => decodeAppSnapshot(storedProfileName));
  const retiredProfileField = clone(scheduled);
  delete retiredProfileField.scheduledTasks[0].approvalMode;
  retiredProfileField.scheduledTasks[0].permissionProfile = "approval_required";
  assert.throws(() => decodeAppSnapshot(retiredProfileField), /expected keys/);

  // A run waiting on the user, and one that finished with a step nobody
  // approved; neither fact without the state it belongs to.
  const awaiting = clone(scheduled);
  awaiting.scheduledTasks[0].occurrences[0].awaitingApproval = true;
  assert.deepEqual(decodeAppSnapshot(awaiting), awaiting);
  awaiting.scheduledTasks[0].occurrences[0].taskOutcome = "completed";
  assert.throws(() => decodeAppSnapshot(awaiting), /running Task/);
  const unapproved = clone(scheduled);
  unapproved.scheduledTasks[0].occurrences[0].unapprovedSteps = true;
  assert.throws(() => decodeAppSnapshot(unapproved), /unapproved steps/);
  unapproved.scheduledTasks[0].occurrences[0].taskOutcome = "completed";
  assert.deepEqual(decodeAppSnapshot(unapproved), unapproved);

  const permissionRequired = clone(scheduled);
  permissionRequired.scheduledTasks[0].enabled = false;
  permissionRequired.scheduledTasks[0].health = "needs_attention";
  permissionRequired.scheduledTasks[0].failureReason = "permission_required";
  permissionRequired.scheduledTasks[0].nextRunAtUnixSeconds = null;
  permissionRequired.scheduledTasks[0].occurrences[0].reason =
    "permission_required";
  permissionRequired.scheduledTasks[0].occurrences[0].taskOutcome = "stopped";
  assert.deepEqual(decodeAppSnapshot(permissionRequired), permissionRequired);

  const unavailableTask = clone(scheduled);
  unavailableTask.scheduledTasks[0].occurrences[0].taskOutcome = "unavailable";
  assert.deepEqual(decodeAppSnapshot(unavailableTask), unavailableTask);
  unavailableTask.scheduledTasks[0].occurrences[0].taskCause = "tool_failure";
  assert.throws(() => decodeAppSnapshot(unavailableTask));

  const failedWithCause = clone(scheduled);
  failedWithCause.scheduledTasks[0].occurrences[0].taskOutcome = "failed";
  failedWithCause.scheduledTasks[0].occurrences[0].taskCause =
    "environment_unavailable";
  assert.deepEqual(decodeAppSnapshot(failedWithCause), failedWithCause);
  failedWithCause.scheduledTasks[0].occurrences[0].taskCause = "connector_gone";
  assert.throws(() => decodeAppSnapshot(failedWithCause));
  const causeWithoutOutcome = clone(scheduled);
  causeWithoutOutcome.scheduledTasks[0].occurrences[0].taskCause =
    "tool_failure";
  assert.throws(() => decodeAppSnapshot(causeWithoutOutcome));

  const rejectedAfterTaskCreation = clone(scheduled);
  rejectedAfterTaskCreation.scheduledTasks[0].occurrences[0] = {
    ...rejectedAfterTaskCreation.scheduledTasks[0].occurrences[0],
    result: "rejected",
    reason: "capacity_reached",
  };
  assert.deepEqual(
    decodeAppSnapshot(rejectedAfterTaskCreation),
    rejectedAfterTaskCreation,
  );

  const rejectedWithoutReason = clone(rejectedAfterTaskCreation);
  rejectedWithoutReason.scheduledTasks[0].occurrences[0].reason = null;
  assert.throws(
    () => decodeAppSnapshot(rejectedWithoutReason),
    /rejected occurrence requires a reason/,
  );

  const configuredWorkspace = clone(scheduled);
  configuredWorkspace.scheduledTasks[0].target = { kind: "default" };
  assert.throws(() => decodeAppSnapshot(configuredWorkspace), /expected keys/);

  const textTarget = clone(scheduled);
  textTarget.scheduledTasks[0].input = {
    kind: "text",
    text: "Summarize current work",
    redacted: false,
  };
  assert.deepEqual(decodeAppSnapshot(textTarget), textTarget);

  const configuredSkill = clone(scheduled);
  configuredSkill.scheduledTasks[0].input = {
    kind: "skill",
    skillId: "builtin.summary",
    catalogRevision: "catalog-4",
    argumentValues: ["src"],
    redacted: false,
  };
  assert.throws(
    () => decodeAppSnapshot(configuredSkill),
    /unexpected scheduled Task input kind/,
  );

  const invalid = clone(scheduled);
  invalid.scheduledTasks[0].recurrence.cron = "* * * * *";
  assert.throws(() => decodeAppSnapshot(invalid), /expected keys/);
});

test("MCP management is capability-gated and identity checked", () => {
  const withMcp = clone(fixture);
  withMcp.capabilities.mcpManagement = true;
  withMcp.capabilities.mcpConnectionApproval = true;
  withMcp.capabilities.mcpSecretCapture = true;
  withMcp.capabilities.mcpSecretMaxBytes = 4096;
  withMcp.capabilities.mcpOAuth = true;
  withMcp.mcp = {
    availability: "degraded",
    managementHealth: "ready",
    operation: "idle",
    configurationApply: "idle",
    retainedMemberCount: 0,
    applyFailureCount: 0,
    runtimeUncertain: false,
    runtimeTimeoutLimitMs: 120000,
    closeWarning: null,
    authorizationOperation: { kind: "idle" },
    desiredGeneration: "1",
    runtimeAlignment: "current",
    redacted: false,
    servers: [
      {
        id: "github-binding",
        displayName: "GitHub",
        namespace: "github",
        transport: "streamable_http",
        authMode: "oauth",
        negotiation: "automatic",
        timeoutMs: 30_000,
        taskReferenceCount: 0,
        applyStatus: "current",
        connection: {
          kind: "streamable_http",
          endpoint: "https://github.example/mcp",
          headers: [],
          registrationKind: "automatic",
          clientId: null,
          tokenEndpointAuthMethod: null,
          clientSecretStatus: "not_required",
        },
        approvalStatus: "approved",
        authorizationStatus: "ready",
        canAuthorize: false,
        desiredEnabled: true,
        runtimeStatus: "ready",
        connectionRecovery: null,
        newTaskAccess: "available",
        diagnostic: null,
        connectionTest: {
          status: "untested",
          toolCount: 0,
          issueCount: 0,
          diagnostic: null,
          httpStatus: null,
        },
        authorizationFailure: null,
        tools: [
          {
            name: "search_repositories",
            discovered: true,
            desiredAllowed: true,
            availableToNewTasks: true,
          },
        ],
      },
      {
        id: "notion-binding",
        displayName: "Notion",
        namespace: "notion",
        transport: "streamable_http",
        authMode: "oauth",
        negotiation: "automatic",
        timeoutMs: 30_000,
        taskReferenceCount: 0,
        applyStatus: "current",
        connection: {
          kind: "streamable_http",
          endpoint: "https://notion.example/mcp",
          headers: [],
          registrationKind: "automatic",
          clientId: null,
          tokenEndpointAuthMethod: null,
          clientSecretStatus: "not_required",
        },
        approvalStatus: "approved",
        authorizationStatus: "reauth_required",
        canAuthorize: true,
        desiredEnabled: true,
        runtimeStatus: "needs_authentication",
        connectionRecovery: null,
        newTaskAccess: "unavailable",
        diagnostic: "credential_unavailable",
        connectionTest: {
          status: "untested",
          toolCount: 0,
          issueCount: 0,
          diagnostic: null,
          httpStatus: null,
        },
        authorizationFailure: null,
        tools: [],
      },
    ],
  };
  assert.deepEqual(decodeAppSnapshot(withMcp), withMcp);
  // Every reason code Product writes decodes: the Zig MCP tests check that
  // Product writes exactly the codes of this shared fixture. A sentence, as
  // Product wrote before PR 5, never does.
  const diagnostics = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/mcp-diagnostics.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  assert.ok(diagnostics.length >= 19);
  for (const diagnostic of diagnostics) {
    const coded = clone(withMcp);
    coded.mcp.servers[1].diagnostic = diagnostic;
    assert.deepEqual(decodeAppSnapshot(coded), coded);
  }
  const sentence = clone(withMcp);
  sentence.mcp.servers[1].diagnostic = "Server is unavailable";
  assert.throws(() => decodeAppSnapshot(sentence), /diagnostic/);

  // A connection test's result: a failure names its cause with a row's
  // reason code, and the failing HTTP status when one was observed; no
  // other result carries either.
  for (const connectionTest of [
    {
      status: "failed",
      toolCount: 0,
      issueCount: 0,
      diagnostic: "server_unavailable",
      httpStatus: 503,
    },
    {
      status: "failed",
      toolCount: 0,
      issueCount: 0,
      diagnostic: "process_stdio_closed",
      httpStatus: null,
    },
    {
      status: "connected",
      toolCount: 1,
      issueCount: 1,
      diagnostic: null,
      httpStatus: null,
    },
    {
      status: "unavailable",
      toolCount: 0,
      issueCount: 0,
      diagnostic: null,
      httpStatus: null,
    },
  ]) {
    const tested = clone(withMcp);
    tested.mcp.servers[0].connectionTest = connectionTest;
    assert.deepEqual(decodeAppSnapshot(tested), tested);
  }
  for (const [connectionTest, field] of [
    [{ status: "failed", diagnostic: null, httpStatus: null }, /diagnostic/],
    [{ status: "connected", diagnostic: "server_unavailable" }, /diagnostic/],
    [{ status: "unavailable", httpStatus: 503 }, /httpStatus/],
    [
      { status: "failed", diagnostic: "server_unavailable", httpStatus: 700 },
      /httpStatus/,
    ],
    [{ status: "failed", diagnostic: "Server is unavailable" }, /diagnostic/],
  ]) {
    const invalid = clone(withMcp);
    Object.assign(invalid.mcp.servers[0].connectionTest, connectionTest);
    assert.throws(() => decodeAppSnapshot(invalid), field);
  }
  const countOnly = clone(withMcp);
  delete countOnly.mcp.servers[0].connectionTest.diagnostic;
  assert.throws(() => decodeAppSnapshot(countOnly), /connectionTest/);

  for (const limit of [
    undefined,
    null,
    "4096",
    -1,
    0,
    1.5,
    NaN,
    Infinity,
    Number.MAX_SAFE_INTEGER + 1,
  ]) {
    const invalidLimit = clone(withMcp);
    invalidLimit.capabilities.mcpSecretMaxBytes = limit;
    assert.throws(() => decodeAppSnapshot(invalidLimit), /mcpSecretMaxBytes/);
  }
  const unavailableWithLimit = clone(fixture);
  unavailableWithLimit.capabilities.mcpSecretMaxBytes = 4096;
  assert.throws(
    () => decodeAppSnapshot(unavailableWithLimit),
    /mcpSecretMaxBytes/,
  );

  const hiddenCatalog = clone(withMcp);
  hiddenCatalog.capabilities.mcpManagement = false;
  assert.throws(
    () => decodeAppSnapshot(hiddenCatalog),
    /MCP secret byte limit must be positive when management is enabled and zero otherwise/,
  );

  const duplicateServer = clone(withMcp);
  duplicateServer.mcp.servers.push(clone(duplicateServer.mcp.servers[0]));
  assert.throws(
    () => decodeAppSnapshot(duplicateServer),
    /server identities must be unique/,
  );

  const duplicateTool = clone(withMcp);
  duplicateTool.mcp.servers[0].tools.push(
    clone(duplicateTool.mcp.servers[0].tools[0]),
  );
  assert.throws(
    () => decodeAppSnapshot(duplicateTool),
    /tool names must be unique/,
  );

  const falselyReady = clone(withMcp);
  falselyReady.mcp.availability = "ready";
  assert.throws(
    () => decodeAppSnapshot(falselyReady),
    /cannot contain attention states/,
  );

  const unavailableLeak = clone(withMcp);
  unavailableLeak.capabilities.mcpManagement = false;
  unavailableLeak.mcp.availability = "unavailable";
  assert.throws(
    () => decodeAppSnapshot(unavailableLeak),
    /MCP secret byte limit must be positive when management is enabled and zero otherwise/,
  );

  for (const key of ["retainedMemberCount", "applyFailureCount"]) {
    for (const value of [-1, 0.5, Number.MAX_SAFE_INTEGER + 1]) {
      const invalid = clone(withMcp);
      invalid.mcp[key] = value;
      assert.throws(() => decodeAppSnapshot(invalid), new RegExp(key));
    }
  }
  const retained = clone(withMcp);
  const disabled = retained.mcp.servers[0];
  Object.assign(disabled, {
    desiredEnabled: false,
    runtimeStatus: "disabled",
    connectionRecovery: null,
    newTaskAccess: "not_allowed",
    taskReferenceCount: 2,
  });
  disabled.tools.forEach((tool) => {
    tool.availableToNewTasks = false;
  });
  assert.throws(() => decodeAppSnapshot(retained), /retained members/);
  retained.mcp.retainedMemberCount = 1;
  assert.deepEqual(decodeAppSnapshot(retained), retained);
  retained.mcp.retainedMemberCount = 2; // Deleted retained members have no Desired row.
  assert.deepEqual(decodeAppSnapshot(retained), retained);
  const failed = clone(withMcp);
  Object.assign(failed.mcp.servers[0], {
    applyStatus: "rejected",
    runtimeStatus: "not_loaded",
    connectionRecovery: null,
    newTaskAccess: "unavailable",
    tools: [],
  });
  assert.throws(() => decodeAppSnapshot(failed), /failure count/);
  failed.mcp.applyFailureCount = 1;
  assert.deepEqual(decodeAppSnapshot(failed), failed);
  failed.mcp.servers[0].applyStatus = "capacity";
  assert.deepEqual(decodeAppSnapshot(failed), failed);
  failed.mcp.applyFailureCount = 0;
  assert.throws(() => decodeAppSnapshot(failed), /failure count/);
  const disconnected = clone(withMcp);
  disconnected.mcp.availability = "degraded";
  Object.assign(disconnected.mcp.servers[0], {
    runtimeStatus: "disconnected",
    connectionRecovery: "reconnecting",
  });
  assert.deepEqual(decodeAppSnapshot(disconnected), disconnected);
  disconnected.mcp.servers[0].connectionRecovery = "stopped";
  assert.deepEqual(decodeAppSnapshot(disconnected), disconnected);
  // Reconnection belongs to a disconnected server only, and is never ready.
  disconnected.mcp.servers[0].connectionRecovery = null;
  assert.throws(() => decodeAppSnapshot(disconnected), /reconnection/);
  disconnected.mcp.servers[0].connectionRecovery = "reconnecting";
  disconnected.mcp.servers[0].runtimeStatus = "unreachable";
  assert.throws(() => decodeAppSnapshot(disconnected), /reconnection/);
  disconnected.mcp.servers[0].runtimeStatus = "disconnected";
  disconnected.mcp.availability = "ready";
  assert.throws(() => decodeAppSnapshot(disconnected), /attention/);
  const recoveryProjections = JSON.parse(
    readFileSync(
      new URL(
        "../src/product/mcp/testdata/oauth-recovery-view.json",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  for (const projection of Object.values(recoveryProjections)) {
    const recovering = clone(withMcp);
    const server = recovering.mcp.servers[1];
    Object.assign(server, projection, {
      runtimeStatus: "not_loaded",
      connectionRecovery: null,
      newTaskAccess: "unavailable",
      tools: [],
    });
    recovering.mcp.applyFailureCount = ["rejected", "failed"].includes(
      projection.applyStatus,
    )
      ? 1
      : 0;
    assert.deepEqual(decodeAppSnapshot(recovering), recovering);
    delete server.canAuthorize;
    assert.throws(() => decodeAppSnapshot(recovering), /canAuthorize/);
    server.canAuthorize = "yes";
    assert.throws(() => decodeAppSnapshot(recovering), /canAuthorize/);
  }
  const applying = clone(withMcp);
  applying.mcp.configurationApply = "applying";
  for (const server of applying.mcp.servers) server.applyStatus = "applying";
  assert.throws(() => decodeAppSnapshot(applying), /single-member/);
  const unknownRuntime = clone(withMcp);
  unknownRuntime.mcp.runtimeUncertain = true;
  unknownRuntime.mcp.runtimeAlignment = "unknown";
  unknownRuntime.mcp.availability = "unavailable";
  assert.throws(
    () => decodeAppSnapshot(unknownRuntime),
    /unknown Runtime takeover/,
  );
  for (const server of unknownRuntime.mcp.servers)
    Object.assign(server, {
      applyStatus: "unknown",
      runtimeStatus: "not_loaded",
      connectionRecovery: null,
      newTaskAccess: "unavailable",
      tools: [],
    });
  assert.deepEqual(decodeAppSnapshot(unknownRuntime), unknownRuntime);

  const unknownDesired = clone(withMcp);
  unknownDesired.mcp.managementHealth = "outcome_unknown";
  unknownDesired.mcp.desiredGeneration = null;
  assert.throws(
    () => decodeAppSnapshot(unknownDesired),
    /unknown desired state must hide alignment and servers/,
  );
});

test("Host untrusted MCP projections pass the strict snapshot decoder", () => {
  const projections = JSON.parse(
    readFileSync(
      new URL(
        "../src/product/mcp/testdata/untrusted-view.json",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  for (const projection of Object.values(projections)) {
    const snapshot = clone(fixture);
    snapshot.capabilities.mcpManagement = true;
    snapshot.capabilities.mcpSecretMaxBytes = 4096;
    snapshot.mcp = projection;
    assert.deepEqual(decodeAppSnapshot(snapshot).mcp, projection);
  }
});

test("MCP create receipts require committed identity and reject invented identity", () => {
  const rejected = JSON.parse(
    readFileSync(
      new URL(
        "../src/bridge/testdata/mcp-create-rejected.json",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  assert.deepEqual(decodeMcpCreateResult(rejected), {
    outcome: "rejected",
    desiredGeneration: null,
    serverId: null,
  });
  assert.deepEqual(
    decodeMcpCreateResult({
      outcome: "saved",
      desiredGeneration: "12",
      serverId: "created-1",
    }),
    { outcome: "saved", desiredGeneration: "12", serverId: "created-1" },
  );
  for (const value of [
    { outcome: "saved", desiredGeneration: "12", serverId: null },
    { outcome: "rejected", desiredGeneration: "12", serverId: "invented" },
    { outcome: "indeterminate", desiredGeneration: null, serverId: "invented" },
    { outcome: "saved", desiredGeneration: "12" },
  ])
    assert.throws(() => decodeMcpCreateResult(value));
});

test("MCP command results preserve persistence certainty and refresh admission", () => {
  assert.deepEqual(
    decodeMcpMutationResult({ outcome: "saved", desiredGeneration: "12" }),
    { outcome: "saved", desiredGeneration: "12" },
  );
  assert.deepEqual(
    decodeMcpMutationResult({
      outcome: "indeterminate",
      desiredGeneration: null,
    }),
    { outcome: "indeterminate", desiredGeneration: null },
  );
  assert.throws(
    () =>
      decodeMcpMutationResult({
        outcome: "indeterminate",
        desiredGeneration: "12",
      }),
    /cannot claim generation/,
  );
  assert.deepEqual(decodeMcpRefreshResult({ outcome: "started" }), {
    outcome: "started",
  });
  assert.throws(
    () => decodeMcpRefreshResult({ outcome: "started", generation: "1" }),
    /expected keys/,
  );
});

test("Account command acknowledgements preserve state-machine and attempt identity", () => {
  assert.deepEqual(
    decodeAccountCommandResult({
      accepted: false,
      errorCode: "refresh_schedule_failed",
      attemptId: null,
    }),
    {
      accepted: false,
      errorCode: "refresh_schedule_failed",
      attemptId: null,
    },
  );
  assert.deepEqual(
    decodeAccountCommandResult({
      accepted: true,
      errorCode: "none",
      attemptId: "41",
    }),
    { accepted: true, errorCode: "none", attemptId: "41" },
  );
  assert.deepEqual(
    decodeAccountCommandResult({
      accepted: false,
      errorCode: "invalid_state",
      attemptId: null,
    }),
    { accepted: false, errorCode: "invalid_state", attemptId: null },
  );
  assert.throws(
    () =>
      decodeAccountCommandResult({
        accepted: true,
        errorCode: "invalid_state",
        attemptId: null,
      }),
    /must agree/,
  );
  assert.throws(
    () =>
      decodeAccountCommandResult({
        accepted: false,
        errorCode: "invalid_state",
        attemptId: "41",
      }),
    /cannot expose an attempt/,
  );
});

test("Execution command acknowledgements stay outside the Account error domain", () => {
  assert.deepEqual(
    decodeExecutionCommandResult({
      accepted: false,
      errorCode: "custom_provider_persistence_unavailable",
      attemptId: null,
    }),
    {
      accepted: false,
      errorCode: "custom_provider_persistence_unavailable",
      attemptId: null,
    },
  );
  assert.throws(
    () =>
      decodeAccountCommandResult({
        accepted: false,
        errorCode: "custom_provider_persistence_unavailable",
        attemptId: null,
      }),
    /unexpected value/,
  );
  assert.throws(
    () =>
      decodeExecutionCommandResult({
        accepted: false,
        errorCode: "custom_provider_invalid",
        attemptId: "41",
      }),
    /expected null/,
  );
});

test("a provider create's receipt names the committed source only when accepted, and always its epoch", () => {
  const wire = readFileSync(
    new URL("../src/bridge/provider_create.fixture", import.meta.url),
    "utf8",
  );
  const accepted = JSON.parse(wire);
  assert.deepEqual(decodeProviderCreateResult(accepted), {
    accepted: true,
    errorCode: "none",
    attemptId: null,
    provider: {
      id: "custom-provider-0123456789abcdef0123456789abcdef",
      providerRevision: "7",
      sourceGeneration: "11",
      catalogGeneration: "13",
    },
    securityEpoch: "2",
  });
  const refused = {
    accepted: false,
    errorCode: "credential_store_write_failed",
    attemptId: null,
    provider: null,
    securityEpoch: "3",
  };
  assert.deepEqual(decodeProviderCreateResult(refused), refused);
  const rejects = (value, pattern) =>
    assert.throws(() => decodeProviderCreateResult(value), pattern);
  // Accepted names its source; refused names none.
  rejects({ ...accepted, provider: null }, /expected object/);
  rejects(
    { ...refused, provider: accepted.provider },
    /a refused create names no source/,
  );
  // Every key, always: the epoch too, refused or not.
  const { provider: _provider, ...withoutProvider } = accepted;
  rejects(withoutProvider, /expected keys mismatch/);
  const { securityEpoch: _epoch, ...withoutEpoch } = refused;
  rejects(withoutEpoch, /expected keys mismatch/);
  rejects({ ...accepted, extra: true }, /expected keys mismatch/);
  rejects(
    { ...accepted, provider: { ...accepted.provider, displayName: "x" } },
    /expected keys mismatch/,
  );
  // The epoch and the generations are positive u64 wire integers, as in a snapshot.
  rejects({ ...accepted, securityEpoch: "0" }, /positive/);
  rejects({ ...refused, securityEpoch: 3 }, /expected string/);
  for (const key of [
    "providerRevision",
    "sourceGeneration",
    "catalogGeneration",
  ])
    rejects(
      { ...accepted, provider: { ...accepted.provider, [key]: "0" } },
      /positive/,
    );
  rejects(
    { ...accepted, provider: { ...accepted.provider, id: "" } },
    /invalid source identity/,
  );
  rejects(
    { ...accepted, provider: { ...accepted.provider, id: "x".repeat(129) } },
    /invalid source identity/,
  );
  // The Execution result's own rules still hold.
  rejects({ ...accepted, errorCode: "custom_provider_invalid" }, /must agree/);
  rejects({ ...refused, attemptId: "4" }, /expected null/);
});

test("Task metadata mutation acknowledgements are identity-checked and exact", () => {
  assert.deepEqual(
    decodeTaskCreateResult({
      accepted: true,
      taskId: "3",
      bindingEpoch: "7",
      projectId: null,
      mcpAuthority: { kind: "ready", selection: "none" },
      reason: null,
    }),
    {
      accepted: true,
      taskId: "3",
      bindingEpoch: "7",
      projectId: null,
      mcpAuthority: { kind: "ready", selection: "none" },
      reason: null,
    },
  );
  // The first message of a shared Task opens its Session: until then nothing
  // is known of its MCP servers.
  const unopened = {
    accepted: true,
    taskId: "3",
    bindingEpoch: "7",
    projectId: null,
    mcpAuthority: null,
    reason: null,
  };
  assert.deepEqual(decodeTaskCreateResult(unopened), unopened);
  for (const field of ["taskId", "bindingEpoch"])
    assert.throws(() => decodeTaskCreateResult({ ...unopened, [field]: null }));
  assert.throws(() =>
    decodeTaskCreateResult({ ...unopened, reason: "catalog_loading" }),
  );
  assert.throws(
    () =>
      decodeTaskCreateResult({
        accepted: true,
        taskId: "3",
        bindingEpoch: "7",
        projectId: null,
        mcpAuthority: { kind: "unavailable", selection: "none" },
        reason: null,
      }),
    /cannot have a selection/,
  );
  assert.throws(
    () =>
      decodeTaskCreateResult({
        accepted: false,
        taskId: null,
        bindingEpoch: null,
        projectId: null,
        mcpAuthority: { kind: "unavailable", selection: null },
        reason: "catalog_loading",
      }),
    /cannot expose identities/,
  );
  assert.throws(() => decodeTaskCreateResult({ taskId: "3" }), /expected keys/);
  assert.deepEqual(
    decodeTaskRunResult(
      {
        accepted: false,
        taskId: "3",
        runId: null,
        reason: "binding_changed",
      },
      "3",
    ),
    {
      accepted: false,
      taskId: "3",
      runId: null,
      reason: "binding_changed",
    },
  );
  const choiceReason = (reason) =>
    decodeTaskModelSelectionResult(
      { accepted: false, taskId: "3", selectionRevision: null, reason },
      "3",
    ).reason;
  const changed = "model_selection_changed";
  assert.equal(choiceReason(changed), changed);
  assert.throws(() => choiceReason("stale_catalog"), /unexpected value/);
  assert.deepEqual(
    decodeTaskCompactResult(
      {
        accepted: true,
        taskId: "3",
        operationId: "11",
        reason: null,
      },
      "3",
    ),
    {
      accepted: true,
      taskId: "3",
      operationId: "11",
      reason: null,
    },
  );
  assert.deepEqual(
    decodeTaskRestoreResult(
      {
        accepted: true,
        taskId: "3",
        attemptId: "12",
        reason: null,
      },
      "3",
    ),
    {
      accepted: true,
      taskId: "3",
      attemptId: "12",
      reason: null,
    },
  );
  assert.deepEqual(
    decodeTaskRestoreResult(
      {
        accepted: false,
        taskId: "3",
        attemptId: null,
        reason: "recovery_unavailable",
      },
      "3",
    ),
    {
      accepted: false,
      taskId: "3",
      attemptId: null,
      reason: "recovery_unavailable",
    },
  );
  assert.throws(
    () =>
      decodeTaskRestoreResult(
        {
          accepted: true,
          taskId: "3",
          attemptId: null,
          reason: null,
        },
        "3",
      ),
    /expected string/,
  );
  assert.doesNotThrow(() =>
    assertTaskFlag({ taskId: "3", renamed: true }, "3", "renamed"),
  );
  assert.doesNotThrow(() =>
    assertTaskFlag({ taskId: "3", deleting: true }, "3", "deleting"),
  );
  assert.doesNotThrow(() =>
    assertTaskArchived({ taskId: "3", archived: false }, "3", false),
  );
  assert.throws(
    () => assertTaskFlag({ taskId: "4", renamed: true }, "3", "renamed"),
    /response mismatch/,
  );
  assert.throws(
    () =>
      assertTaskArchived(
        { taskId: "3", archived: true, compatibility: true },
        "3",
        true,
      ),
    /expected keys/,
  );
});

test("new Task admission rejects retired execution fields and inconsistent generic gates", () => {
  for (const field of [
    "activeProtocol",
    "activeModelRef",
    "activeExecutionGeneration",
    "activeSelectionRevision",
    "state",
  ]) {
    const snapshot = clone(fixture);
    snapshot.newTaskAdmission[field] = null;
    assert.throws(() => decodeAppSnapshot(snapshot), /expected keys/);
  }
  for (const gate of [
    { available: true, reason: "workspace_unavailable", metask: "none" },
    { available: false, reason: "none", metask: "none" },
    { available: false, reason: "invalid_candidate", metask: "none" },
    { available: true, reason: "none", metask: "expired" },
    { available: true, reason: "none" },
  ]) {
    const snapshot = clone(fixture);
    snapshot.newTaskAdmission = gate;
    assert.throws(() => decodeAppSnapshot(snapshot));
  }
  const snapshot = clone(fixture);
  snapshot.newTaskAdmission = {
    available: false,
    reason: "shutting_down",
    metask: "none",
  };
  assert.deepEqual(decodeAppSnapshot(snapshot), snapshot);
  for (const metask of ["recovering", "unreachable"]) {
    snapshot.newTaskAdmission = { available: true, reason: "none", metask };
    assert.deepEqual(decodeAppSnapshot(snapshot), snapshot);
  }
});

test("Custom Provider readiness survives an isolated failed retest", () => {
  const snapshot = clone(fixture);
  snapshot.account = {
    state: "signed_out",
    actions: {
      cancel: false,
      retry: false,
      login: false,
      logout: false,
      clear: false,
    },
    unreachable: false,
    attempt: null,
    accountId: "",
    displayName: "",
    emailHint: "",
    phoneHint: "",
    errorCode: "none",
    safeDiagnostic: "",
    summary: emptyAccountSummary,
    avatarRevision: null,
  };
  const customMetadata = clone(snapshot.models.providers[0].models[0].metadata);
  snapshot.models = {
    ...snapshot.models,
    availability: "ready",
    providers: [],
    defaultSelection: { sourceId: "provider-1", modelId: "gpt-5" },
    defaultSelectionDisplayName: null,
    builtinProviderPresets: [],
    customProviders: [
      {
        id: "provider-1",
        builtinProviderId: null,
        displayName: "OpenAI",
        protocol: "openai_chat_completions",
        normalizedBaseUrl: "https://api.openai.com/v1/chat/completions",
        state: "ready",
        credentialStatus: "ready",
        enabled: true,
        providerRevision: "1",
        sourceGeneration: "2",
        catalogGeneration: "3",
        models: [
          {
            id: "gpt-5",
            displayName: "GPT-5",
            metadata: customMetadata,
            metadataProvenance: "user_declared",
            testStatus: "failed",
            ready: true,
          },
        ],
      },
    ],
  };
  snapshot.newTaskAdmission = {
    available: true,
    reason: "none",
    metask: "none",
  };
  assert.doesNotThrow(() => decodeAppSnapshot(snapshot));

  const neverVerified = clone(snapshot);
  neverVerified.models.customProviders[0].models[0].ready = false;
  assert.throws(
    () => decodeAppSnapshot(neverVerified),
    /ready provider must be verified/,
  );

  const impossibleConnected = clone(snapshot);
  impossibleConnected.models.customProviders[0].state = "configuring";
  assert.throws(
    () => decodeAppSnapshot(impossibleConnected),
    /only a ready provider can retain model readiness/,
  );
});

test("Conversation recovery projection is one coherent continuation state", () => {
  const recoverable = clone(fixture);
  const task = recoverable.tasks[0];
  task.activeOperation = null;
  task.currentRunId = "0";
  task.currentRunPhase = null;
  task.runs[0].phase = "interrupted";
  task.runs[0].activity = null;
  task.runs[0].terminal = terminal("interrupted", "app_shutdown");
  task.binding.availability = "unavailable";
  task.binding.unavailableReason = "runtime_detached";
  task.continuationAvailable = false;
  task.continuationUnavailableReason = "session_recovery_required";
  task.continuationRecoveryAvailable = true;
  assert.deepEqual(decodeAppSnapshot(recoverable), recoverable);

  // The size kept with its checkpoint is known before a Session is restored;
  // what Core warned of ended with the Session it warned in.
  const measured = clone(recoverable);
  measured.tasks[0].context.usage = {
    usedTokens: "90000",
    windowTokens: "200000",
  };
  assert.deepEqual(decodeAppSnapshot(measured), measured);
  measured.tasks[0].context.pressure = {
    sourceRunId: "7",
    currentTokens: "90000",
    warningThreshold: "80000",
    autoCompactThreshold: "95000",
    blockingLimit: "99000",
    severity: "warning",
  };
  assert.throws(
    () => decodeAppSnapshot(measured),
    /detached Task cannot expose Conversation context observations/,
  );

  const restoring = clone(recoverable);
  restoring.tasks[0].activeOperation = { kind: "restore", id: "12" };
  restoring.tasks[0].continuationUnavailableReason =
    "session_recovery_in_progress";
  restoring.tasks[0].continuationRecoveryAvailable = false;
  assert.deepEqual(decodeAppSnapshot(restoring), restoring);

  const rebindRequired = clone(recoverable);
  rebindRequired.tasks[0].continuationUnavailableReason =
    "execution_rebind_required";
  rebindRequired.tasks[0].continuationRecoveryAvailable = false;
  assert.deepEqual(decodeAppSnapshot(rebindRequired), rebindRequired);

  const retiredReason = clone(rebindRequired);
  retiredReason.tasks[0].continuationUnavailableReason = "execution_mismatch";
  assert.throws(
    () => decodeAppSnapshot(retiredReason),
    /continuationUnavailableReason: unexpected value for enum/,
  );

  const missingOperation = clone(restoring);
  missingOperation.tasks[0].activeOperation = null;
  assert.throws(
    () => decodeAppSnapshot(missingOperation),
    /requires an active recovery operation/,
  );

  const contradictory = clone(recoverable);
  contradictory.tasks[0].continuationAvailable = true;
  contradictory.tasks[0].continuationUnavailableReason = null;
  contradictory.tasks[0].binding.availability = "available";
  contradictory.tasks[0].binding.unavailableReason = null;
  assert.throws(
    () => decodeAppSnapshot(contradictory),
    /recovery availability must describe an eligible detached Task/,
  );
});

test("Task deletion exposes one product-level progress and retry fact", () => {
  const deleting = clone(fixture);
  deleting.tasks[0].archived = true;
  deleting.tasks[0].lifecycle = "closing";
  deleting.tasks[0].deletionStatus = "deleting";
  deleting.tasks[0].activeOperation = null;
  deleting.tasks[0].currentRunId = "0";
  deleting.tasks[0].currentRunPhase = null;
  deleting.tasks[0].runs[0].phase = "completed";
  deleting.tasks[0].runs[0].activity = null;
  deleting.tasks[0].runs[0].terminal = terminal("completed");
  deleting.tasks[0].continuationAvailable = false;
  deleting.tasks[0].continuationUnavailableReason = "closing";
  assert.deepEqual(decodeAppSnapshot(deleting), deleting);

  const retryable = clone(deleting);
  retryable.tasks[0].deletionStatus = "failed";
  assert.deepEqual(decodeAppSnapshot(retryable), retryable);

  const unarchived = clone(retryable);
  unarchived.tasks[0].archived = false;
  assert.deepEqual(decodeAppSnapshot(unarchived), unarchived);
  unarchived.tasks[0].deletionStatus = "deleting";
  assert.deepEqual(decodeAppSnapshot(unarchived), unarchived);
  unarchived.tasks[0].lifecycle = "open";
  assert.throws(() => decodeAppSnapshot(unarchived), /invalid deletion facts/);
});

test("Compact projection is append-only and mutually exclusive with Run work", () => {
  const accepted = decodeTaskCompactResult(
    {
      accepted: true,
      taskId: "3",
      operationId: "11",
      reason: null,
    },
    "3",
  );
  assert.equal(accepted.operationId, "11");

  const compacted = clone(fixture);
  const task = compacted.tasks[0];
  task.activeOperation = null;
  task.currentRunId = "0";
  task.currentRunPhase = null;
  task.runs[0].phase = "completed";
  task.runs[0].activity = null;
  task.runs[0].terminal = terminal("completed");
  task.compacts.push({
    operationId: "11",
    afterRunId: "7",
    conversationCoverage: "included",
    phase: "compacted",
    cause: null,
    beforeContextTokens: "100",
    afterContextTokens: "40",
    usage: { input: "5", output: "2", cacheRead: "0", cacheCreation: "0" },
  });
  assert.deepEqual(decodeAppSnapshot(compacted), compacted);

  const active = clone(compacted);
  active.tasks[0].compacts[0].phase = "compacting";
  active.tasks[0].compacts[0].beforeContextTokens = "0";
  active.tasks[0].compacts[0].afterContextTokens = "0";
  active.tasks[0].activeOperation = { kind: "compact", id: "11" };
  assert.deepEqual(decodeAppSnapshot(active), active);

  const queueFailure = clone(compacted);
  queueFailure.tasks[0].compacts[0].phase = "failed";
  queueFailure.tasks[0].compacts[0].cause = "resource_limit";
  queueFailure.tasks[0].compacts[0].beforeContextTokens = "0";
  queueFailure.tasks[0].compacts[0].afterContextTokens = "0";
  queueFailure.tasks[0].compacts[0].usage = {
    input: "0",
    output: "0",
    cacheRead: "0",
    cacheCreation: "0",
  };
  assert.deepEqual(decodeAppSnapshot(queueFailure), queueFailure);

  const archivedActive = clone(active);
  archivedActive.tasks[0].archived = true;
  assert.throws(
    () => decodeAppSnapshot(archivedActive),
    /archived Task cannot have an active Compact/,
  );

  const closingActive = clone(active);
  closingActive.tasks[0].lifecycle = "closing";
  closingActive.tasks[0].continuationAvailable = false;
  closingActive.tasks[0].continuationUnavailableReason = "closing";
  closingActive.tasks[0].compacts[0].phase = "stopping";
  assert.deepEqual(decodeAppSnapshot(closingActive), closingActive);

  const simultaneous = clone(active);
  simultaneous.tasks[0].runs.push({
    ...clone(simultaneous.tasks[0].runs[0]),
    id: "8",
    phase: "running",
    activity: { kind: "waiting_model" },
    terminal: null,
  });
  simultaneous.tasks[0].currentRunId = "8";
  simultaneous.tasks[0].currentRunPhase = "running";
  assert.throws(
    () => decodeAppSnapshot(simultaneous),
    /inconsistent active Run/,
  );

  const invalidCause = clone(compacted);
  invalidCause.tasks[0].compacts[0].cause = "agent_failure";
  assert.throws(
    () => decodeAppSnapshot(invalidCause),
    /phase and cause must describe the same terminal state/,
  );
});

test("Agent output activity and Conversation context are strict typed facts", () => {
  const observed = clone(fixture);
  observed.tasks[0].runs[0].activity = {
    kind: "retrying_provider",
    attempt: "2",
    max: "3",
    delayMs: "250",
  };
  // What the Host's own serializer writes, held to this file by its test.
  const context = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/conversation-context.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  assert.equal(context.usage.windowTokens, "128");
  assert.equal(context.pressure.severity, "warning");
  observed.tasks[0].context = context;
  observed.tasks[0].runs[0].contextCompacted = true;
  assert.deepEqual(decodeAppSnapshot(observed), observed);
  for (const contextCompacted of [undefined, null, 1]) {
    const invalid = clone(observed);
    invalid.tasks[0].runs[0].contextCompacted = contextCompacted;
    assert.throws(() => decodeAppSnapshot(invalid), /contextCompacted/);
  }

  for (const [usage, expected] of [
    [{ ...context.usage, windowTokens: "0" }, /windowTokens/],
    [{ ...context.usage, usedTokens: 90 }, /usedTokens/],
    [{ ...context.usage, usedTokens: "-1" }, /usedTokens/],
    [{ ...context.usage, percent: "70" }, /expected keys/],
    [undefined, /expected keys/],
  ]) {
    const invalid = clone(observed);
    invalid.tasks[0].context.usage = usage;
    if (usage === undefined) delete invalid.tasks[0].context.usage;
    assert.throws(() => decodeAppSnapshot(invalid), expected);
  }
  // Core counts what it would send, which may be more than the window holds.
  const over = clone(observed);
  over.tasks[0].context.usage.usedTokens = "140";
  assert.deepEqual(decodeAppSnapshot(over), over);

  const legacyOutput = clone(fixture);
  legacyOutput.tasks[0].runs[0].assistant = "legacy";
  assert.throws(() => decodeAppSnapshot(legacyOutput), /expected keys/);

  const flattenedCommentary = clone(fixture);
  flattenedCommentary.tasks[0].runs[0].output.commentary = "legacy";
  assert.throws(() => decodeAppSnapshot(flattenedCommentary), /expected array/);

  const excessiveCommentary = clone(fixture);
  excessiveCommentary.tasks[0].runs[0].output.commentary = Array.from(
    { length: 257 },
    () => "update",
  );
  assert.throws(
    () => decodeAppSnapshot(excessiveCommentary),
    /too many commentary segments/,
  );

  const unclassifiedResponse = clone(fixture);
  unclassifiedResponse.tasks[0].runs[0].output.response = "answer";
  assert.throws(
    () => decodeAppSnapshot(unclassifiedResponse),
    /unclassified output cannot publish a response/,
  );

  const classifiedProvisional = clone(fixture);
  classifiedProvisional.tasks[0].runs[0].output.responseKind = "partial";
  classifiedProvisional.tasks[0].runs[0].output.provisional = "retry";
  assert.throws(
    () => decodeAppSnapshot(classifiedProvisional),
    /classified response cannot retain provisional output/,
  );

  const partialRetry = clone(observed);
  partialRetry.tasks[0].runs[0].activity.delayMs = null;
  assert.throws(
    () => decodeAppSnapshot(partialRetry),
    /retry details must be either complete or absent/,
  );

  const impossiblePressure = clone(observed);
  impossiblePressure.tasks[0].context.pressure.severity = "critical";
  assert.throws(
    () => decodeAppSnapshot(impossiblePressure),
    /context severity disagrees with pressure/,
  );

  const foreignContext = clone(observed);
  foreignContext.tasks[0].context.pressure.sourceRunId = "99";
  assert.throws(
    () => decodeAppSnapshot(foreignContext),
    /must reference projected Run history/,
  );
});

test("App decoding rejects extra fields and invalid wire values", () => {
  const extraField = clone(fixture);
  extraField.compatibility = true;
  assert.throws(() => decodeAppSnapshot(extraField), /expected keys/);

  const enabledPermissionProfiles = clone(fixture);
  enabledPermissionProfiles.capabilities.permissionProfiles = true;
  enabledPermissionProfiles.permissions.availableProfiles = [
    "approval_required",
    "full_access",
  ];
  assert.doesNotThrow(() => decodeAppSnapshot(enabledPermissionProfiles));

  const hiddenPermissionLeak = clone(fixture);
  hiddenPermissionLeak.permissions.availableProfiles = ["approval_required"];
  assert.throws(
    () => decodeAppSnapshot(hiddenPermissionLeak),
    /profile capability and available profiles must agree/,
  );

  const switchedDuringRun = clone(fixture);
  switchedDuringRun.tasks[0].runs[0].permissionProfile = "full_access";
  assert.doesNotThrow(() => decodeAppSnapshot(switchedDuringRun));

  const invalidPermissionInteraction = clone(fixture);
  invalidPermissionInteraction.tasks[0].runs[0].permissionInteraction =
    "background";
  assert.throws(
    () => decodeAppSnapshot(invalidPermissionInteraction),
    /unexpected value/,
  );

  const invalidId = clone(fixture);
  invalidId.tasks[0].currentRunId = "07";
  assert.throws(() => decodeAppSnapshot(invalidId), /wire integer/);

  const invalidState = clone(fixture);
  invalidState.tasks[0].lifecycle = "recovering";
  assert.throws(() => decodeAppSnapshot(invalidState), /unexpected value/);

  const secretField = clone(fixture);
  secretField.account.apiKey = "must-never-cross-Bridge";
  assert.throws(() => decodeAppSnapshot(secretField), /expected keys/);

  const legacyRunInput = clone(fixture);
  legacyRunInput.tasks[0].runs[0].user = "inspect";
  delete legacyRunInput.tasks[0].runs[0].input;
  assert.throws(() => decodeAppSnapshot(legacyRunInput), /expected keys/);

  const retiredRunTerminalFields = clone(fixture);
  retiredRunTerminalFields.tasks[0].runs[0].outcome = null;
  retiredRunTerminalFields.tasks[0].runs[0].cause = null;
  assert.throws(
    () => decodeAppSnapshot(retiredRunTerminalFields),
    /expected keys/,
  );

  const retiredTaskTerminalSummary = clone(fixture);
  retiredTaskTerminalSummary.tasks[0].lastRunOutcome = null;
  retiredTaskTerminalSummary.tasks[0].cause = null;
  assert.throws(
    () => decodeAppSnapshot(retiredTaskTerminalSummary),
    /expected keys/,
  );

  const missingRunExecution = clone(fixture);
  delete missingRunExecution.tasks[0].runs[0].execution;
  assert.throws(() => decodeAppSnapshot(missingRunExecution), /expected keys/);

  const invalidExecutionGeneration = clone(fixture);
  invalidExecutionGeneration.tasks[0].runs[0].execution.generation = "0";
  assert.throws(
    () => decodeAppSnapshot(invalidExecutionGeneration),
    /positive wire integer/,
  );

  const invalidDiagnosticDisposition = clone(fixture);
  invalidDiagnosticDisposition.tasks[0].runs[0].phase = "failed";
  invalidDiagnosticDisposition.tasks[0].runs[0].activity = null;
  invalidDiagnosticDisposition.tasks[0].runs[0].terminal = terminal(
    "failed",
    "provider_failure",
    "raw",
  );
  assert.throws(
    () => decodeAppSnapshot(invalidDiagnosticDisposition),
    /unexpected value/,
  );

  const missingTerminal = clone(fixture);
  missingTerminal.tasks[0].runs[0].phase = "failed";
  missingTerminal.tasks[0].runs[0].activity = null;
  missingTerminal.tasks[0].runs[0].terminal = null;
  assert.throws(
    () => decodeAppSnapshot(missingTerminal),
    /failed Run phase and outcome must agree/,
  );

  const legacyAccountGeneration = clone(fixture);
  legacyAccountGeneration.account.metaskExecutionGeneration = "0";
  assert.throws(
    () => decodeAppSnapshot(legacyAccountGeneration),
    /expected keys/,
  );

  const readyAccountWithoutInstalledExecution = clone(fixture);
  readyAccountWithoutInstalledExecution.newTaskAdmission = {
    available: true,
    reason: "none",
    metask: "none",
  };
  assert.doesNotThrow(() =>
    decodeAppSnapshot(readyAccountWithoutInstalledExecution),
  );

  const retiredKeySelection = clone(fixture);
  retiredKeySelection.models.providers[0].selectedApiKeyId = "missing-key";
  assert.throws(() => decodeAppSnapshot(retiredKeySelection), /expected keys/);

  const modelOutsideCatalog = clone(fixture);
  modelOutsideCatalog.models.defaultSelection.modelId = "missing-model";
  assert.equal(
    decodeAppSnapshot(modelOutsideCatalog).models.defaultSelection.modelId,
    "missing-model",
  );

  const mismatchedCancellation = clone(fixture);
  mismatchedCancellation.account.actions.cancel = true;
  assert.throws(
    () => decodeAppSnapshot(mismatchedCancellation),
    /cancellation requires active authorization/,
  );

  // One Account using all it may publish, then one breach of each rule.
  const unreachableRetry = clone(fixture);
  Object.assign(unreachableRetry.account, {
    actions: { ...fixture.account.actions, retry: true, logout: true },
    unreachable: true,
    errorCode: "metask_service_unavailable",
    attempt: {
      id: "7",
      action: "retry_refresh",
      outcome: "failed",
      errorCode: "metask_service_unavailable",
      safeDiagnostic: "connect timed out",
    },
  });
  assert.deepEqual(
    decodeAppSnapshot(unreachableRetry).account,
    unreachableRetry.account,
  );
  const signedOutView = {
    ...fixture.account,
    state: "signed_out",
    accountId: "",
    displayName: "",
    emailHint: "",
    phoneHint: "",
    summary: emptyAccountSummary,
  };
  const failed = unreachableRetry.account.attempt;
  for (const [account, rule] of [
    [
      { actions: { ...fixture.account.actions, retry: true } },
      /only a failure may be retried/,
    ],
    [
      { actions: { ...fixture.account.actions, login: true } },
      /only a login that is not verified may sign in again/,
    ],
    [
      { actions: { ...fixture.account.actions, clear: true } },
      /only a signed-out Account clears what was left/,
    ],
    [
      { ...signedOutView, actions: { ...signedOutView.actions, logout: true } },
      /a signed-out Account cannot sign out/,
    ],
    [
      { ...signedOutView, unreachable: true },
      /only a held or verified login waits to reach Metask/,
    ],
    [
      { attempt: { ...failed, outcome: null } },
      /an attempt underway has no result yet/,
    ],
    [
      { attempt: { ...failed, errorCode: "none", safeDiagnostic: "" } },
      /a failed attempt names its failure/,
    ],
    [
      { attempt: { ...failed, outcome: "succeeded" } },
      /a successful attempt has no error/,
    ],
    [
      { attempt: { ...failed, outcome: "succeeded", errorCode: "none" } },
      /safe diagnostic requires an Account error/,
    ],
  ]) {
    const snapshot = clone(fixture);
    Object.assign(snapshot.account, account);
    assert.throws(() => decodeAppSnapshot(snapshot), rule);
  }

  const authenticatedWithoutDisplayName = clone(fixture);
  authenticatedWithoutDisplayName.account.displayName = "";
  authenticatedWithoutDisplayName.account.emailHint = "";
  authenticatedWithoutDisplayName.account.phoneHint = "138****8000";
  assert.doesNotThrow(() => decodeAppSnapshot(authenticatedWithoutDisplayName));

  const diagnosticWithoutError = clone(fixture);
  diagnosticWithoutError.account.safeDiagnostic = "must have an error code";
  assert.throws(
    () => decodeAppSnapshot(diagnosticWithoutError),
    /safe diagnostic requires an Account error/,
  );

  const readySummary = clone(fixture);
  readySummary.account.summary = {
    operation: "idle",
    usageEligibility: "enabled",
    history: {
      availability: "ready",
      startDate: "2025-09-15",
      endDate: "2026-09-15",
      days: [
        {
          date: "2026-09-14",
          inputTokens: "1",
          outputTokens: "2",
          cacheCreationTokens: "3",
          cacheReadTokens: "4",
          totalTokens: "10",
          actualCostU: "0.25",
        },
        {
          date: "2026-09-15",
          inputTokens: "10",
          outputTokens: "20",
          cacheCreationTokens: "30",
          cacheReadTokens: "40",
          totalTokens: "100",
          actualCostU: "2.5",
        },
      ],
      syncedAt: "1720000000000",
      errorCode: "none",
      safeDiagnostic: "",
    },
    vipLevel: 1,
  };
  assert.deepEqual(decodeAppSnapshot(readySummary), readySummary);
  for (const mutate of [
    (value) => (value.account.summary.history.days[0].date = "2026-02-30"),
    (value) => (value.account.summary.history.days[1].date = "2026-09-14"),
    (value) => (value.account.summary.history.days[0].totalTokens = "010"),
    (value) => (value.account.summary.history.startDate = null),
    (value) => (value.account.summary.history.startDate = "2025-09-17"),
  ]) {
    const invalid = clone(readySummary);
    mutate(invalid);
    assert.throws(() => decodeAppSnapshot(invalid));
  }

  const refreshingCatalog = clone(fixture);
  refreshingCatalog.models.operation = "refreshing_catalog";
  refreshingCatalog.models.availability = "loading";
  refreshingCatalog.models.providers[0].catalogState = "loading";
  assert.doesNotThrow(() => decodeAppSnapshot(refreshingCatalog));

  const signedOut = clone(fixture);
  signedOut.account = {
    state: "signed_out",
    actions: {
      cancel: false,
      retry: false,
      login: false,
      logout: false,
      clear: false,
    },
    unreachable: false,
    attempt: null,
    accountId: "",
    displayName: "",
    emailHint: "",
    phoneHint: "",
    errorCode: "none",
    safeDiagnostic: "",
    summary: emptyAccountSummary,
    avatarRevision: null,
  };
  signedOut.models.availability = "needs_authentication";
  signedOut.models.providers[0].catalogState = "needs_authentication";
  signedOut.models.providers[0].principalRef = "";
  signedOut.models.providers[0].models = [];
  signedOut.models.providers[0].catalogGeneration = "0";
  signedOut.models.providers[0].sourceGeneration = "0";
  signedOut.models.providers[0].errorCode = "authorization_unavailable";
  assert.doesNotThrow(() => decodeAppSnapshot(signedOut));

  const leakedSignedOutPhone = clone(signedOut);
  leakedSignedOutPhone.account.phoneHint = "138****8000";
  assert.throws(
    () => decodeAppSnapshot(leakedSignedOutPhone),
    /must hide identity/,
  );

  const leakedSignedOutSummary = clone(signedOut);
  leakedSignedOutSummary.account.summary = readySummary.account.summary;
  assert.throws(
    () => decodeAppSnapshot(leakedSignedOutSummary),
    /must hide its summary/,
  );

  const duplicateModel = clone(fixture);
  duplicateModel.models.providers[0].models = [
    {
      ...fixture.models.providers[0].models[0],
      id: "model-1",
      displayName: "One",
    },
    {
      ...fixture.models.providers[0].models[0],
      id: "model-1",
      displayName: "Two",
    },
  ];
  assert.throws(
    () => decodeAppSnapshot(duplicateModel),
    /identities must be unique/,
  );

  const revisionOneTask = clone(fixture);
  revisionOneTask.tasks[0].workspaceRoot = "/repo/legacy";
  delete revisionOneTask.tasks[0].workspaceId;
  assert.throws(() => decodeAppSnapshot(revisionOneTask), /expected keys/);

  const unavailableContinuable = clone(fixture);
  unavailableContinuable.tasks[0].binding.availability = "unavailable";
  unavailableContinuable.tasks[0].binding.unavailableReason =
    "runtime_detached";
  assert.throws(
    () => decodeAppSnapshot(unavailableContinuable),
    /cannot accept future work/,
  );

  const leakedTaskIdentity = clone(fixture);
  leakedTaskIdentity.tasks[0].binding.accountId = "retired-account";
  assert.throws(() => decodeAppSnapshot(leakedTaskIdentity), /expected keys/);

  const orphanHistory = clone(fixture);
  orphanHistory.workspaces = [];
  assert.doesNotThrow(() => decodeAppSnapshot(orphanHistory));

  const missingField = clone(fixture);
  delete missingField.tasks[0].runs[0].usage.cacheCreation;
  assert.throws(() => decodeAppSnapshot(missingField), /expected keys/);

  const missingPrivacyFlag = clone(fixture);
  delete missingPrivacyFlag.tasks[0].runs[0].output.provisionalRedacted;
  assert.throws(() => decodeAppSnapshot(missingPrivacyFlag), /expected keys/);

  const mismatchedCurrentRun = clone(fixture);
  mismatchedCurrentRun.tasks[0].currentRunPhase = "waiting_ui";
  assert.throws(
    () => decodeAppSnapshot(mismatchedCurrentRun),
    /matching projected Run/,
  );

  const terminalCurrentRun = clone(fixture);
  terminalCurrentRun.tasks[0].currentRunPhase = "completed";
  terminalCurrentRun.tasks[0].runs[0].phase = "completed";
  terminalCurrentRun.tasks[0].runs[0].terminal = terminal("completed");
  terminalCurrentRun.tasks[0].runs[0].activity = null;
  assert.throws(
    () => decodeAppSnapshot(terminalCurrentRun),
    /unexpected value/,
  );

  const nonTerminalOutcome = clone(fixture);
  nonTerminalOutcome.tasks[0].runs[0].terminal = terminal("completed");
  assert.throws(
    () => decodeAppSnapshot(nonTerminalOutcome),
    /non-terminal Run cannot have an outcome/,
  );

  const mismatchedTerminalOutcome = clone(fixture);
  mismatchedTerminalOutcome.tasks[0].runs[0].phase = "failed";
  mismatchedTerminalOutcome.tasks[0].runs[0].terminal = terminal("completed");
  assert.throws(
    () => decodeAppSnapshot(mismatchedTerminalOutcome),
    /failed Run phase and outcome must agree/,
  );

  // Tool records arrive in pages; the page decoder holds the record rules.
  const mismatchedToolFailure = {
    afterOutputCount: 0,
    id: "tool-mismatch",
    order: "1",
    name: "Bash",
    bash: null,
    presentation: null,
    errorDetail: null,
    mcpToolName: null,
    connectorNamespace: null,
    approvalRequestId: null,
    input: "false",
    progress: "",
    content: "exit 1",
    state: "completed",
    isError: true,
    elapsedMs: "5",
    inputTruncated: false,
    progressTruncated: false,
    contentTruncated: false,
    redacted: false,
    fileRefs: [],
  };
  assert.throws(
    () => decodeRunToolsFixture([mismatchedToolFailure]),
    /tool failure state and error flag must agree/,
  );

  const archivedRunning = clone(fixture);
  archivedRunning.tasks[0].archived = true;
  assert.throws(() => decodeAppSnapshot(archivedRunning), /archived Task/);

  const nonContinuableRunning = clone(fixture);
  nonContinuableRunning.tasks[0].continuationAvailable = false;
  nonContinuableRunning.tasks[0].continuationUnavailableReason =
    "session_poisoned";
  assert.throws(
    () => decodeAppSnapshot(nonContinuableRunning),
    /open non-continuable Task cannot have active work/,
  );

  const closingRun = clone(fixture);
  closingRun.tasks[0].lifecycle = "closing";
  closingRun.tasks[0].continuationAvailable = false;
  closingRun.tasks[0].continuationUnavailableReason = "closing";
  closingRun.tasks[0].currentRunPhase = "stopping";
  closingRun.tasks[0].runs[0].phase = "stopping";
  closingRun.tasks[0].runs[0].activity = { kind: "stopping" };
  assert.doesNotThrow(() => decodeAppSnapshot(closingRun));

  const continuableClosing = clone(closingRun);
  continuableClosing.tasks[0].continuationAvailable = true;
  continuableClosing.tasks[0].continuationUnavailableReason = null;
  assert.throws(
    () => decodeAppSnapshot(continuableClosing),
    /non-open Task cannot accept future work/,
  );

  const closingWithRequest = clone(closingRun);
  closingWithRequest.tasks[0].currentRunPhase = "waiting_ui";
  closingWithRequest.tasks[0].runs[0].phase = "waiting_ui";
  closingWithRequest.tasks[0].runs[0].activity = { kind: "waiting_user" };
  closingWithRequest.tasks[0].pendingUi = {
    requestId: "9",
    runId: "7",
    order: "1",
    redacted: true,
    kind: "permission",
    toolNamespace: "builtin",
    tool: "Bash",
    toolBinding: "binding-9",
    presentation: null,
    args: "***",
    availableChoices: ["deny_once", "allow_once"],
    policyGeneration: "1",
    canonicalArgumentsDigest: "digest-9",
    candidate: null,
    remember: null,
    onceOnly: null,
    reason: null,
    unattendedDeadlineUnixMs: null,
  };
  assert.throws(
    () => decodeAppSnapshot(closingWithRequest),
    /non-open Task cannot expose actionable UI/,
  );

  const foreignUiHistory = clone(fixture);
  foreignUiHistory.tasks[0].uiHistory.push({
    requestId: "8",
    runId: "99",
    order: "1",
    kind: "permission",
    state: "allowed_once",
    detail: "{}",
    itemCount: 0,
    detailTruncated: false,
    redacted: false,
    answeredBy: "user",
    policyBasis: null,
    review: null,
    reviewReason: null,
    agentRequestId: "",
    permission: null,
  });
  assert.throws(
    () => decodeAppSnapshot(foreignUiHistory),
    /reference a projected Run/,
  );

  const duplicateUiHistory = clone(fixture);
  const record = {
    requestId: "8",
    runId: "7",
    order: "1",
    kind: "permission",
    state: "denied",
    detail: "{}",
    itemCount: 0,
    detailTruncated: false,
    redacted: false,
    answeredBy: "user",
    policyBasis: null,
    review: null,
    reviewReason: null,
    agentRequestId: "",
    permission: null,
  };
  duplicateUiHistory.tasks[0].uiHistory.push(record, { ...record });
  assert.throws(
    () => decodeAppSnapshot(duplicateUiHistory),
    /identities must be unique/,
  );

  const pendingPermission = clone(fixture);
  pendingPermission.tasks[0].currentRunPhase = "waiting_ui";
  pendingPermission.tasks[0].runs[0].phase = "waiting_ui";
  pendingPermission.tasks[0].runs[0].activity = { kind: "waiting_user" };
  pendingPermission.tasks[0].pendingUi = {
    requestId: "9",
    runId: "7",
    order: "1",
    redacted: true,
    kind: "permission",
    toolNamespace: "builtin",
    tool: "Bash",
    toolBinding: "binding-9",
    presentation: null,
    args: "***",
    availableChoices: ["deny_once", "allow_once"],
    policyGeneration: "1",
    canonicalArgumentsDigest: "digest-9",
    candidate: null,
    remember: null,
    onceOnly: null,
    reason: null,
    unattendedDeadlineUnixMs: null,
  };
  assert.doesNotThrow(() => decodeAppSnapshot(pendingPermission));

  const sessionPermission = clone(pendingPermission);
  sessionPermission.tasks[0].pendingUi.availableChoices.push("allow_session");
  assert.throws(
    () => decodeAppSnapshot(sessionPermission),
    /Session choices require a permission candidate/,
  );
  sessionPermission.tasks[0].pendingUi.candidate = {
    ruleId: "rule-9",
    scope: "exact_arguments",
  };
  assert.doesNotThrow(() => decodeAppSnapshot(sessionPermission));
  // A card that allows only once may say why; nothing else may.
  for (const onceOnly of ["reviewer_denied", "hidden_content", "runs_code"]) {
    const once = clone(pendingPermission);
    once.tasks[0].pendingUi.onceOnly = onceOnly;
    assert.equal(decodeAppSnapshot(once).tasks[0].pendingUi.onceOnly, onceOnly);
  }
  for (const [mutate, message] of [
    [(p) => (p.onceOnly = "denied_session"), /onceOnly/],
    [(p) => delete p.onceOnly, /onceOnly/],
    // A card that offers the remembered allow states no reason.
    [
      (p) => {
        p.onceOnly = "hidden_content";
        p.candidate = { ruleId: "rule-9", scope: "exact_arguments" };
        p.availableChoices = ["deny_once", "allow_once", "allow_session"];
      },
      /allows once and offers nothing to remember/,
    ],
    // Nor a card without "allow once".
    [
      (p) => {
        p.onceOnly = "hidden_content";
        p.availableChoices = ["deny_once"];
      },
      /allows once and offers nothing to remember/,
    ],
    // Only built-in Bash runs code.
    [
      (p) => {
        p.onceOnly = "runs_code";
        p.toolNamespace = "mcp";
      },
      /runs_code belongs to built-in Bash/,
    ],
  ]) {
    const refused = clone(pendingPermission);
    mutate(refused.tasks[0].pendingUi);
    assert.throws(() => decodeAppSnapshot(refused), message);
  }
  // No card offers a remembered denial: a Host that published one broke the contract.
  const deniedSession = clone(sessionPermission);
  deniedSession.tasks[0].pendingUi.availableChoices.push("deny_session");
  assert.throws(
    () => decodeAppSnapshot(deniedSession),
    /pendingUi\.availableChoices\[3\]/,
  );

  const filePermission = clone(sessionPermission);
  Object.assign(filePermission.tasks[0].pendingUi, {
    tool: "Write",
    candidate: {
      ruleId: "file-rule",
      scope: "file_target",
      target: "C:/work/output.txt",
    },
  });
  assert.doesNotThrow(() => decodeAppSnapshot(filePermission));
  for (const mutate of [
    (p) => {
      p.tool = "Bash";
    },
    (p) => {
      p.toolNamespace = "mcp";
    },
    (p) => {
      delete p.candidate.target;
    },
    (p) => {
      p.candidate.target = "";
    },
    (p) => {
      p.candidate.extra = true;
    },
  ]) {
    const invalid = clone(filePermission);
    mutate(invalid.tasks[0].pendingUi);
    assert.throws(() => decodeAppSnapshot(invalid));
  }
  const unexpectedTarget = clone(sessionPermission);
  unexpectedTarget.tasks[0].pendingUi.candidate.target = "C:/work/output.txt";
  assert.throws(() => decodeAppSnapshot(unexpectedTarget));

  const unsupportedScope = clone(sessionPermission);
  unsupportedScope.tasks[0].pendingUi.candidate.scope = "workspace";
  assert.throws(
    () => decodeAppSnapshot(unsupportedScope),
    /candidate.scope: unexpected value for enum/,
  );

  const resolvedAndPending = clone(pendingPermission);
  resolvedAndPending.tasks[0].uiHistory.push({
    requestId: "9",
    runId: "7",
    order: "2",
    kind: "permission",
    state: "allowed_once",
    detail: "{}",
    itemCount: 0,
    detailTruncated: false,
    redacted: false,
    answeredBy: "user",
    policyBasis: null,
    review: null,
    reviewReason: null,
    agentRequestId: "",
    permission: null,
  });
  assert.throws(
    () => decodeAppSnapshot(resolvedAndPending),
    /a pending UI request cannot already be resolved/,
  );

  delete pendingPermission.tasks[0].pendingUi.redacted;
  assert.throws(() => decodeAppSnapshot(pendingPermission), /expected keys/);

  // Tool orders are checked by the Host against approvals when history is
  // saved and loaded; the snapshot still rejects two approvals on one order.
  const duplicateActivityOrder = clone(fixture);
  duplicateActivityOrder.tasks[0].uiHistory.push({
    requestId: "10",
    runId: "7",
    order: "1",
    kind: "permission",
    state: "allowed_once",
    detail: "{}",
    itemCount: 0,
    detailTruncated: false,
    redacted: false,
    answeredBy: "user",
    policyBasis: null,
    review: null,
    reviewReason: null,
    agentRequestId: "",
    permission: null,
  });
  assert.doesNotThrow(() => decodeAppSnapshot(duplicateActivityOrder));
  duplicateActivityOrder.tasks[0].uiHistory.push({
    ...duplicateActivityOrder.tasks[0].uiHistory.at(-1),
    requestId: "12",
  });
  assert.throws(
    () => decodeAppSnapshot(duplicateActivityOrder),
    /activity order must be unique/,
  );

  const permissionHistory = clone(fixture);
  permissionHistory.tasks[0].uiHistory.push({
    requestId: "11",
    runId: "7",
    order: "2",
    kind: "permission",
    state: "allowed_always",
    detail: "{}",
    itemCount: 0,
    detailTruncated: false,
    redacted: false,
    answeredBy: "user",
    policyBasis: null,
    review: null,
    reviewReason: null,
    agentRequestId: "agent-request-11",
    permission: {
      requestId: "agent-request-11",
      matchedRuleId: "rule-11",
      toolNamespace: "builtin",
      toolName: "Bash",
      toolBinding: "binding-11",
      canonicalArgumentsDigest: "digest-11",
      decision: "allow",
      source: "session_allow",
      policyGeneration: "7",
      usedSessionRule: true,
      callbackOutcome: "answered",
    },
  });
  assert.doesNotThrow(() => decodeAppSnapshot(permissionHistory));
  const approval = permissionHistory.tasks[0].uiHistory[0];
  approval.afterOutputCount = 1;
  assert.equal(
    decodeAppSnapshot(permissionHistory).tasks[0].uiHistory[0].afterOutputCount,
    1,
  );
  approval.afterOutputCount = -1;
  assert.throws(() => decodeAppSnapshot(permissionHistory), /afterOutputCount/);
  delete approval.afterOutputCount;
  permissionHistory.tasks[0].uiHistory[0].permission.requestId =
    "other-request";
  assert.throws(
    () => decodeAppSnapshot(permissionHistory),
    /permission request identity must match record/,
  );

  const firstDuplicateTool = {
    afterOutputCount: null,
    id: "tool-1",
    order: "1",
    name: "Read",
    bash: null,
    presentation: null,
    errorDetail: null,
    mcpToolName: null,
    connectorNamespace: null,
    approvalRequestId: null,
    input: "",
    progress: "",
    content: "done",
    state: "completed",
    isError: false,
    elapsedMs: "1",
    inputTruncated: false,
    progressTruncated: false,
    contentTruncated: false,
    redacted: false,
    fileRefs: [],
  };
  assert.throws(
    () =>
      decodeRunToolsFixture([
        firstDuplicateTool,
        { ...firstDuplicateTool, order: "2" },
      ]),
    /Tool identities are unique in a page/,
  );
});

test("Host notifications and lifecycle responses require their exact payload shapes", () => {
  assert.deepEqual(
    decodePingResponse({
      sequence: 4,
      transport: "BridgeDispatcher.response",
      origin: "zero://app",
      onMainThread: true,
    }),
    { sequence: 4 },
  );
  assert.deepEqual(
    decodeHostSignalEvent({
      sequence: 4,
      transport: "Runtime.emitWindowEvent",
      origin: "zero://app",
      onMainThread: true,
      requestBytes: 2,
    }),
    { sequence: 4 },
  );
  assert.doesNotThrow(() =>
    assertSignalAcknowledged(
      {
        sequence: 4,
        transport: "React.eventAck",
        origin: "zero://app",
        onMainThread: true,
      },
      4,
    ),
  );
  assert.doesNotThrow(() =>
    assertDisconnected({ generation: "9", detached: true }, "9"),
  );
  assert.throws(
    () =>
      decodePingResponse({
        sequence: 4,
        transport: "BridgeDispatcher.response",
        origin: "zero://app",
        onMainThread: true,
        requestBytes: 2,
      }),
    /expected keys/,
  );
  assert.throws(
    () => assertDisconnected({ generation: "8", detached: true }, "9"),
    /mismatch/,
  );
  assert.throws(
    () =>
      decodePingResponse({
        sequence: -1,
        transport: "BridgeDispatcher.response",
        origin: "zero://app",
        onMainThread: true,
      }),
    /positive safe integer/,
  );
  assert.throws(
    () => assertDisconnected({ generation: "0", detached: true }, "0"),
    /positive wire integer/,
  );
});

test("Skill preparation distinguishes cancellation, diagnostics and bound confirmation", () => {
  assert.deepEqual(decodeSkillImportPreview({ status: "cancelled" }), {
    status: "cancelled",
  });
  assert.deepEqual(
    decodeSkillImportPreview({
      status: "rejected",
      reason: "multiple_definitions",
    }),
    { status: "rejected", reason: "multiple_definitions" },
  );
  const preview = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/skill-import-preview.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  assert.deepEqual(decodeSkillImportPreview(preview), preview);
  for (const invalid of [
    { ...preview, sourcePath: "/private/skill" },
    { ...preview, allowReplace: true },
    { ...preview, preparationRevision: "0" },
    { ...preview, effect: "create" },
    {
      ...preview,
      scope: { kind: "personal", workspaceId: "1", workspaceEpoch: "3" },
    },
    { ...preview, blocker: "guessed_reason" },
    { selected: false },
    { status: "cancelled", reason: null },
  ])
    assert.throws(() => decodeSkillImportPreview(invalid));
});

test("Skill management responses keep mutations and file access explicit", () => {
  assert.deepEqual(
    decodeSkillMutationResult({
      accepted: true,
      installId: "aabbccdd",
      verificationPending: true,
      reason: null,
    }),
    {
      accepted: true,
      installId: "aabbccdd",
      verificationPending: true,
      reason: null,
    },
  );
  assert.deepEqual(
    decodeSkillMutationResult({
      accepted: false,
      installId: null,
      verificationPending: false,
      reason: "source_changed",
    }),
    {
      accepted: false,
      installId: null,
      verificationPending: false,
      reason: "source_changed",
    },
  );
  assert.throws(
    () =>
      decodeSkillMutationResult({
        accepted: false,
        installId: null,
        verificationPending: true,
        reason: "busy",
      }),
    /rejection cannot be pending/,
  );

  assert.deepEqual(
    decodeSkillExportResult({
      exported: true,
      fileName: "release-check.skill",
      reason: null,
    }),
    {
      exported: true,
      fileName: "release-check.skill",
      reason: null,
    },
  );
  assert.throws(
    () =>
      decodeSkillExportResult({
        exported: true,
        fileName: "release-check.skill",
        destinationPath: "/private/export",
        reason: null,
      }),
    /expected keys/,
  );

  const detail = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/skill-detail.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  assert.deepEqual(decodeSkillDetailResult(detail), detail);
  assert.throws(
    () =>
      decodeSkillDetailResult({
        available: false,
        definition: null,
        fileCount: 1,
        totalBytes: 42,
        reason: "externally_managed",
      }),
    /cannot expose file metadata/,
  );
});

test("file Session candidate fixture matches the Host pending serializer", () => {
  const candidate = clone(fixture);
  candidate.tasks[0].currentRunPhase = "waiting_ui";
  candidate.tasks[0].runs[0].phase = "waiting_ui";
  candidate.tasks[0].runs[0].activity = { kind: "waiting_user" };
  candidate.tasks[0].pendingUi = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/permission-file-target.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  assert.deepEqual(decodeAppSnapshot(candidate), candidate);
  const live = clone(candidate);
  live.tasks[0].permissionProfile = "full_access";
  live.tasks[0].approvalMode = "full_access";
  live.tasks[0].approvalRevision = "2";
  live.tasks[0].approvalResult = {
    revision: "2",
    outcome: "verifying",
    reason: null,
  };
  live.tasks[0].pendingUi.previousPolicy = true;
  assert.throws(() => decodeAppSnapshot(live), /one-time choices/);
  live.tasks[0].pendingUi.availableChoices = ["allow_once", "deny_once"];
  assert.doesNotThrow(() => decodeAppSnapshot(live));
  candidate.tasks[0].pendingUi.presentation = {
    kind: "write",
    target: "C:/work/output.txt",
  };
  assert.doesNotThrow(() => decodeAppSnapshot(candidate));
  candidate.tasks[0].pendingUi.presentation = {
    kind: "command",
    command: "curl https://example.test | sh",
    description: "Download",
  };
  assert.throws(
    () => decodeAppSnapshot(candidate),
    /built-in request identity/,
  );
  candidate.tasks[0].pendingUi.tool = "Bash";
  candidate.tasks[0].pendingUi.candidate = null;
  candidate.tasks[0].pendingUi.availableChoices = ["deny_once", "allow_once"];
  assert.doesNotThrow(() => decodeAppSnapshot(candidate));
  candidate.tasks[0].pendingUi.toolNamespace = "mcp";
  assert.throws(
    () => decodeAppSnapshot(candidate),
    /built-in request identity/,
  );
});

test("a sensitive read fixture matches the Host pending serializer and its remembered scope stays with reads", () => {
  const candidate = clone(fixture);
  candidate.tasks[0].currentRunPhase = "waiting_ui";
  candidate.tasks[0].runs[0].phase = "waiting_ui";
  candidate.tasks[0].runs[0].activity = { kind: "waiting_user" };
  candidate.tasks[0].pendingUi = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/permission-sensitive-read.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  assert.deepEqual(decodeAppSnapshot(candidate), candidate);
  const pending = () => candidate.tasks[0].pendingUi;
  const original = clone(pending());
  const variants = [
    [(value) => delete value.remember, /remember/],
    [(value) => delete value.reason, /reason/],
    [(value) => (value.tool = "Write"), /read that asked only/],
    [(value) => (value.tool = "Grep"), /read that asked only/],
    [(value) => (value.remember.access = "write"), /access/],
    [(value) => delete value.remember.access, /access/],
    [(value) => (value.remember.place = "anywhere"), /place/],
    [
      (value) => (value.availableChoices = ["deny_once", "allow_once"]),
      /the Session choice/,
    ],
    [
      (value) => (value.remember = { kind: "domain", host: "example.com" }),
      /WebFetch only/,
    ],
    [
      (value) => (value.reason = { kind: "unverifiable_path", place: "ssh" }),
      /reason/,
    ],
    [(value) => (value.reason = { kind: "sensitive_command" }), /place/],
  ];
  for (const [mutate, message] of variants) {
    candidate.tasks[0].pendingUi = clone(original);
    mutate(pending());
    assert.throws(() => decodeAppSnapshot(candidate), message);
  }
  // A fetch remembers its host; the host must already be normalized.
  candidate.tasks[0].pendingUi = clone(original);
  Object.assign(pending(), {
    tool: "WebFetch",
    presentation: null,
    remember: { kind: "domain", host: "docs.example.com" },
    reason: null,
  });
  assert.doesNotThrow(() => decodeAppSnapshot(candidate));
  pending().remember.host = "Docs.Example.com";
  assert.throws(() => decodeAppSnapshot(candidate), /normalized host/);
  // A scope of its own needs no Core candidate.
  candidate.tasks[0].pendingUi = clone(original);
  pending().candidate = null;
  assert.doesNotThrow(() => decodeAppSnapshot(candidate));
  pending().remember = null;
  assert.throws(() => decodeAppSnapshot(candidate), /permission candidate/);
});

test("approval mode changes preserve historical Run permissions and reviewer provenance", () => {
  const value = clone(fixture);
  const task = value.tasks[0];
  task.activeOperation = null;
  task.currentRunId = "0";
  task.currentRunPhase = null;
  task.runs[0].phase = "completed";
  task.runs[0].activity = null;
  task.runs[0].terminal = terminal("completed");
  task.permissionProfile = "full_access";
  task.approvalMode = "full_access";
  task.approvalRevision = "2";
  task.approvalResult = { revision: "2", outcome: "completed", reason: null };
  task.uiHistory.push({
    requestId: "8",
    runId: "7",
    order: "1",
    kind: "permission",
    state: "allowed_once",
    detail: "",
    itemCount: 0,
    detailTruncated: false,
    redacted: false,
    answeredBy: "reviewer",
    policyBasis: null,
    review: null,
    reviewReason: "Matches the user request",
    agentRequestId: "",
    permission: null,
  });
  assert.doesNotThrow(() => decodeAppSnapshot(value));
  task.runs[0].permissionProfile = "full_access";
  assert.throws(() => decodeAppSnapshot(value), /reviewer decisions require/);
  task.uiHistory[0].reviewAuthority = {
    approvalRevision: "2",
    policyGeneration: "3",
  };
  assert.doesNotThrow(() => decodeAppSnapshot(value));
  task.uiHistory[0].reviewAuthority.approvalRevision = "3";
  assert.throws(() => decodeAppSnapshot(value), /reviewer decisions require/);
});

test("ready Metask catalog can retain unavailable desired selections", () => {
  for (const models of [[], [fixture.models.providers[0].models[0]]]) {
    const value = clone(fixture);
    value.models.providers[0].models = models;
    value.models.providers[0].errorCode = models.length ? "none" : "no_models";
    value.models.defaultSelection.modelId = "retired-model";
    const decoded = decodeAppSnapshot(value);
    assert.equal(decoded.models.providers[0].catalogState, "ready");
    assert.equal(decoded.models.providers[0].models.length, models.length);
    assert.equal(decoded.models.defaultSelection.modelId, "retired-model");
    assert.equal(decoded.newTaskAdmission.available, true);
  }
});

test("complete model declarations and tokens survive the shared Host fixture", () => {
  const metadata = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/model-metadata.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  const candidate = clone(fixture);
  candidate.models.providers[0].models[0].metadata = metadata;
  assert.deepEqual(
    decodeAppSnapshot(candidate).models.providers[0].models[0].metadata,
    metadata,
  );
});

test("model metadata excludes the deferred limits field", () => {
  const candidate = clone(fixture);
  candidate.models.providers[0].models[0].metadata.limits = {};
  assert.throws(() => decodeAppSnapshot(candidate), /expected keys/);
});

test("active input shared fixture preserves exact receipts and adoption history", () => {
  const wire = JSON.parse(
    readFileSync(
      new URL("../src/bridge/active_input.fixture", import.meta.url),
      "utf8",
    ),
  );
  assert.deepEqual(
    decodeSendInputResult(wire.accepted, "1", "input-1"),
    wire.accepted,
  );
  assert.deepEqual(
    decodeSendInputResult(wire.rejected, "1", "input-late"),
    wire.rejected,
  );
  const snapshot = clone(fixture);
  const task = snapshot.tasks[0];
  task.id = "1";
  task.currentRunId = "1";
  task.activeOperation.id = "1";
  task.runs[0].id = "1";
  task.inputReady = true;
  task.runs[0].additionalInputs = [wire.history];
  assert.deepEqual(
    decodeAppSnapshot(snapshot).tasks[0].runs[0].additionalInputs,
    [wire.history],
  );
  for (const change of [
    (input) => (input.state = "held"),
    (input) => delete input.afterOutputCount,
    (input) => delete input.transferredToRunId,
    (input) => delete input.continuationReason,
    (input) => (input.transferredToRunId = "2"),
    (input) => (input.state = "transferred"),
    (input) => (input.continuationReason = "schedule_failed"),
    (input) => (input.afterOutputCount = -1),
    (input) => (input.afterOutputCount = 0.5),
    (input) => (input.afterOutputCount = 258),
    (input) => (input.afterOutputCount = null),
    (input) => (input.sequence = 0),
    (input) => (input.order = null),
    (input) => (input.adoptedTurn = 0),
    (input) => (input.operationId = ""),
  ]) {
    const bad = clone(snapshot);
    change(bad.tasks[0].runs[0].additionalInputs[0]);
    assert.throws(() => decodeAppSnapshot(bad));
  }
  const unknown = clone(snapshot);
  // A discarded provisional slot may leave the anchor past current output.
  unknown.tasks[0].runs[0].additionalInputs[0].afterOutputCount = 257;
  Object.assign(unknown.tasks[0].runs[0].additionalInputs[0], {
    state: "unknown",
    sequence: null,
    adoptedTurn: null,
    order: null,
  });
  assert.deepEqual(decodeAppSnapshot(unknown), unknown);
  const transferred = clone(snapshot);
  const sourceRun = transferred.tasks[0].runs[0];
  const targetRun = clone(sourceRun);
  targetRun.id = "2";
  targetRun.additionalInputs = [];
  sourceRun.phase = "completed";
  sourceRun.activity = null;
  sourceRun.terminal = terminal("completed");
  Object.assign(sourceRun.additionalInputs[0], {
    state: "transferred",
    adoptedTurn: null,
    order: null,
    transferredToRunId: "2",
  });
  transferred.tasks[0].runs.push(targetRun);
  transferred.tasks[0].currentRunId = "2";
  transferred.tasks[0].activeOperation.id = "2";
  assert.deepEqual(decodeAppSnapshot(transferred), transferred);
  const failedSource = clone(transferred);
  Object.assign(failedSource.tasks[0].runs[0], {
    phase: "failed",
    terminal: terminal("failed"),
  });
  assert.throws(() => decodeAppSnapshot(failedSource));
  // An edited message replaced the turn it went into, so no page has that Run.
  transferred.tasks[0].runs.pop();
  Object.assign(transferred.tasks[0], {
    currentRunId: "0",
    currentRunPhase: null,
    activeOperation: null,
  });
  assert.deepEqual(decodeAppSnapshot(transferred), transferred);
  sourceRun.additionalInputs[0].transferredToRunId = "1";
  assert.throws(() => decodeAppSnapshot(transferred), /later Run/);
  assert.throws(() => decodeSendInputResult(wire.accepted, "1", "other"));
  assert.throws(() =>
    decodeSendInputResult(
      { ...wire.accepted, reason: "too_late" },
      "1",
      "input-1",
    ),
  );
  assert.throws(() =>
    decodeSendInputResult({ ...wire.rejected, runId: "1" }, "1", "input-late"),
  );
});

test("a batch retired by an approval change decodes its explicit resend entry", () => {
  const wire = JSON.parse(
    readFileSync(
      new URL("../src/bridge/active_input.fixture", import.meta.url),
      "utf8",
    ),
  );
  const snapshot = clone(fixture);
  const task = snapshot.tasks[0];
  task.id = "1";
  task.currentRunId = "1";
  task.activeOperation.id = "1";
  task.runs[0].id = "1";
  task.inputReady = true;
  task.runs[0].additionalInputs = [
    {
      ...wire.history,
      state: "unadopted",
      adoptedTurn: null,
      order: null,
      continuationReason: "approval_mode_change",
      retryAvailable: true,
    },
  ];
  assert.deepEqual(
    decodeAppSnapshot(snapshot).tasks[0].runs[0].additionalInputs,
    task.runs[0].additionalInputs,
  );
  for (const change of [
    // A resend is offered only for input the Run did not adopt, and only
    // together with the reason the batch was retired.
    (input) => (input.retryAvailable = false),
    (input) => (input.continuationReason = null),
    (input) => {
      input.state = "unknown";
      input.sequence = null;
    },
    (input) => {
      input.state = "adopted";
      input.adoptedTurn = 2;
      input.order = "3";
      input.continuationReason = null;
    },
  ]) {
    const bad = clone(snapshot);
    change(bad.tasks[0].runs[0].additionalInputs[0]);
    assert.throws(() => decodeAppSnapshot(bad));
  }
  const withoutResend = clone(snapshot);
  delete withoutResend.tasks[0].runs[0].additionalInputs[0].retryAvailable;
  assert.deepEqual(decodeAppSnapshot(withoutResend), withoutResend);
});

test("unavailable Host attachment fixture stays decodable without advertising image formats", () => {
  const value = clone(fixture);
  value.capabilities.attachments = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/attachments-unavailable.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  assert.deepEqual(decodeAppSnapshot(value), value);
  value.capabilities.attachments.imageFormats = ["png", "jpeg", "webp"];
  assert.throws(
    () => decodeAppSnapshot(value),
    /attachment formats must match/,
  );
});

test("field mismatch locates missing schema fields without exposing input keys or values", () => {
  const value = clone(fixture);
  delete value.tasks[0].inputReady;
  delete value.tasks[0].inputSubmissions;
  const privateKey = "private-input-key-".repeat(1000);
  value.tasks[0][privateKey] = "private-input-value";
  assert.throws(
    () => decodeAppSnapshot(value),
    (error) => {
      assert.match(error.message, /\$\.taskPage\.task/);
      assert.match(
        error.message,
        /missing \(2\): inputReady, inputSubmissions/,
      );
      assert.match(error.message, /unexpected fields: 1/);
      assert.doesNotMatch(error.message, /private-input/);
      assert.ok(error.message.length < 512);
      return true;
    },
  );
  assert.throws(
    () => decodeAppSnapshot({}),
    (error) => {
      assert.ok(error.message.length < 512);
      assert.match(error.message, /unexpected fields: 0/);
      return true;
    },
  );
});

test("unknown enum and tagged values are rejected without echoing their content", () => {
  const privateValue = "private-input-value-".repeat(1000);
  for (const [field, mutate] of [
    [
      "permissionProfile",
      (value) => {
        value.tasks[0].permissionProfile = privateValue;
      },
    ],
    [
      "activity.kind",
      (value) => {
        value.tasks[0].runs[0].activity = { kind: privateValue };
      },
    ],
    [
      "pendingUi.kind",
      (value) => {
        value.tasks[0].pendingUi = { kind: privateValue };
      },
    ],
  ]) {
    const value = clone(fixture);
    mutate(value);
    assert.throws(
      () => decodeAppSnapshot(value),
      (error) => {
        assert.ok(error.message.includes(field));
        assert.doesNotMatch(error.message, /private-input/);
        assert.ok(error.message.length < 512);
        return true;
      },
    );
  }
});

test("actual interrupted Compact fixture is accepted by the existing snapshot decoder", () => {
  const value = clone(fixture);
  const task = value.tasks[0];
  task.activeOperation = null;
  task.currentRunId = "0";
  task.currentRunPhase = null;
  task.runs[0].phase = "completed";
  task.runs[0].activity = null;
  task.runs[0].terminal = terminal("completed");
  value.tasks[0].compacts = [
    JSON.parse(
      readFileSync(
        new URL(
          "../frontend/src/contracts/__fixtures__/compact-interrupted.fixture",
          import.meta.url,
        ),
        "utf8",
      ),
    ),
  ];
  assert.deepEqual(decodeAppSnapshot(value), value);
});

test("Task waiting input and reception metadata are strict safe projections", () => {
  const value = clone(fixture),
    task = value.tasks[0];
  const metadata = {
    operationId: "queued",
    receivedAtUnixMs: "1792390000000",
    presentationOrder: null,
    anchorRunId: task.runs[0].id,
    afterOutputCount: 0,
  };
  task.inputSubmissions = [
    {
      submission: metadata,
      input: { kind: "text", text: "waiting", redacted: false },
      state: "waiting",
      reason: null,
      queue: { phase: "queued", insertBlocker: "no_run", insertNotice: null },
    },
  ];
  assert.deepEqual(decodeAppSnapshot(value), value);
  for (const change of [
    (t) => delete t.inputSubmissions[0].queue,
    (t) => (t.inputSubmissions[0].queue.phase = "paused"),
    (t) => (t.inputSubmissions[0].queue.insertBlocker = "busy"),
    (t) => (t.inputSubmissions[0].queue.insertNotice = "too_late"),
    (t) => {
      // A notice belongs to a message back in the queue, not one being
      // inserted.
      t.inputSubmissions[0].queue.phase = "inserting";
      t.inputSubmissions[0].queue.insertNotice = "resource_limit";
    },
    (t) => (t.inputSubmissions[0].state = "interrupted"),
    (t) => (t.inputAcceptance.reason = "task_busy"),
    (t) => (t.inputSubmissions[0].state = "submitting"),
    (t) => (t.inputSubmissions[0].reason = "capacity_reached"),
    (t) => (t.inputSubmissions[0].submission.receivedAtUnixMs = "0"),
    (t) =>
      (t.inputSubmissions[0].submission.receivedAtUnixMs = "8640000000000001"),
    (t) => (t.inputSubmissions[0].submission.afterOutputCount = 0.5),
    (t) => (t.inputSubmissions[0].submission.anchorRunId = "0"),
    (t) => (t.inputSubmissions[0].payload = "private executable input"),
    (t) => delete t.inputSubmissions[0].submission.operationId,
  ]) {
    const invalid = clone(value);
    change(invalid.tasks[0]);
    assert.throws(() => decodeAppSnapshot(invalid));
  }
  task.inputSubmissions[0].queue.insertNotice = "combined_input_too_large";
  assert.deepEqual(decodeAppSnapshot(value), value);
  task.inputSubmissions[0].state = "interrupted";
  task.inputSubmissions[0].queue = null;
  assert.deepEqual(decodeAppSnapshot(value), value);
});

test("Models rejects retired image selection projection and execution authority", () => {
  for (const key of [
    "imageGeneration",
    "imageModel",
    "imageCredential",
    "imageEndpoint",
  ]) {
    const value = clone(fixture);
    value.models[key] = {};
    assert.throws(() => decodeAppSnapshot(value));
  }
});

test("file preview preserves explicit refusal reasons", () => {
  const response = {
    state: "unsupported",
    content: "",
    truncated: false,
    redacted: false,
  };
  for (const reason of ["image_limit", "animated_image"]) {
    assert.deepEqual(decodeFilePreview({ ...response, reason }), {
      ...response,
      reason,
    });
    assert.throws(
      () => decodeFilePreview({ ...response, state: "ready", reason }),
      /Invalid Host contract/,
    );
  }
  assert.throws(
    () => decodeFilePreview({ ...response, reason: "unknown" }),
    /Invalid Host contract/,
  );
});

test("file preview admits only bounded ready original image descriptors", () => {
  const value = JSON.parse(
    readFileSync(
      new URL("../src/bridge/file_preview_image.fixture", import.meta.url),
      "utf8",
    ),
  );
  const decoded = decodeFilePreview(value);
  assert.equal(decoded.image.sizeBytes, 10485760);
  for (const invalid of [
    { ...value, state: "missing" },
    { ...value, state: "busy" },
    { ...value, content: "binary must not become text" },
    { ...value, truncated: true },
    ...[
      { mediaType: "image/svg+xml" },
      { address: "file:///image.png" },
      { address: "https://native-sdk-app.localhost/preview/image.png" },
      { version: "a1" },
      { token: "0".repeat(48) },
      { sizeBytes: "10485761" },
      { sizeBytes: "01" },
      { width: 0 },
      { height: 8193 },
      { width: 4097, height: 4097 },
      { width: 1.5 },
      { securityEpoch: "0" },
      { dataBase64: "iVBORw0KGgo=" },
    ].map((change) => ({ ...value, image: { ...value.image, ...change } })),
  ])
    assert.throws(() => decodeFilePreview(invalid), /Invalid Host contract/);
  for (const state of ["busy", "stale_security"])
    assert.equal(
      decodeFilePreview({
        state,
        content: "",
        truncated: false,
        redacted: false,
      }).state,
      state,
    );
});

test("file image preview matches the Host shared fixture", () => {
  const value = JSON.parse(
    readFileSync(
      new URL("../src/bridge/file_preview_image.fixture", import.meta.url),
      "utf8",
    ),
  );
  const decoded = decodeFilePreview(value);
  assert.deepEqual(decoded, {
    ...value,
    image: {
      ...value.image,
      sizeBytes: Number(value.image.sizeBytes),
    },
  });
});

test("visible Tasks allow failed deletion without archiving and reject deleting while open", () => {
  const value = clone(fixture);
  const scoped = productViewFixture(value, {
    ...initialViewScope,
    taskId: value.tasks[0].id,
  });
  scoped.taskPage.task.deletionStatus = "failed";
  scoped.taskIndex[0].deletionStatus = "failed";
  assert.equal(
    decodeScopedSnapshot(scoped).taskPage.task.deletionStatus,
    "failed",
  );
  scoped.taskPage.task.deletionStatus = "deleting";
  assert.throws(
    () => decodeScopedSnapshot(scoped),
    /in-progress deletion must have closing lifecycle/,
  );
});

test("active Compact identity must match the sole active compact", () => {
  const value = clone(fixture);
  const task = value.tasks[0];
  task.currentRunId = "0";
  task.currentRunPhase = null;
  task.runs[0].phase = "completed";
  task.runs[0].activity = null;
  task.runs[0].terminal = terminal("completed");
  const compact = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/compact-interrupted.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  compact.phase = "compacting";
  task.compacts = [compact];
  task.activeOperation = { kind: "compact", id: compact.operationId };
  assert.doesNotThrow(() => decodeAppSnapshot(value));
  const scoped = productViewFixture(value, {
    ...initialViewScope,
    taskId: task.id,
  });
  scoped.taskPage.task.activeOperation.id = "8";
  assert.throws(
    () => decodeScopedSnapshot(scoped),
    /active Compact operation must be the only active Task work/,
  );
});

test("disabled MCP management rejects a nonbaseline redaction state", () => {
  const value = clone(fixture);
  value.mcp.redacted = true;
  assert.throws(
    () => decodeAppSnapshot(value),
    /disabled MCP management must use the unavailable view/,
  );
});

test("presentation anchors are strict and lossless for both messages and outputs", () => {
  const value = clone(fixture);
  const run = value.tasks[0].runs[0];
  run.submission = {
    operationId: "presentation",
    receivedAtUnixMs: null,
    anchorRunId: null,
    afterOutputCount: 1,
    presentationOrder: "18446744073709551614",
  };
  run.outputs = [
    {
      id: "0a".repeat(16),
      displayPath: "image.png",
      kind: "image",
      anchor: {
        afterOutputCount: 1,
        presentationOrder: "18446744073709551613",
      },
      sizeBytes: "3",
      contentVersion: "0a0a0a0a0a0a0a0a",
      redacted: false,
    },
  ];
  assert.deepEqual(decodeAppSnapshot(value), value);
  for (const order of ["0", "18446744073709551616", 1, "01"]) {
    const candidate = clone(value);
    candidate.tasks[0].runs[0].outputs[0].anchor.presentationOrder = order;
    assert.throws(() => decodeAppSnapshot(candidate));
  }
  const missing = clone(value);
  delete missing.tasks[0].runs[0].submission.presentationOrder;
  assert.throws(() => decodeAppSnapshot(missing), /presentationOrder/);
  // An output always says whether it has a place.
  const unplaced = clone(value);
  delete unplaced.tasks[0].runs[0].outputs[0].anchor;
  assert.throws(() => decodeAppSnapshot(unplaced));
});

test("an output is read by its kind and place, never by how it was made", () => {
  const value = clone(fixture);
  const run = value.tasks[0].runs[0];
  const row = (values) => ({
    id: "0a".repeat(16),
    displayPath: "results/clip.mp4",
    kind: "video",
    anchor: null,
    sizeBytes: "3",
    contentVersion: "0a0a0a0a0a0a0a0a",
    redacted: false,
    ...values,
  });
  for (const output of [
    row({}),
    // From older history: a delivery with no kind or place, and media
    // generated before outputs were read, with no bytes.
    row({ kind: null }),
    row({ sizeBytes: null, contentVersion: null }),
    // A hidden path keeps its size alone.
    row({ displayPath: "", redacted: true, contentVersion: null }),
  ]) {
    run.outputs = [output];
    assert.deepEqual(decodeAppSnapshot(value).tasks[0].runs[0].outputs, [
      output,
    ]);
  }
  for (const output of [
    row({ kind: null, sizeBytes: null, contentVersion: null }),
    row({ kind: "file", sizeBytes: null, contentVersion: null }),
    // A version is of the bytes the size is of, and of no hidden file.
    row({ sizeBytes: null }),
    row({ contentVersion: null }),
    row({ displayPath: "", redacted: true }),
    row({ contentVersion: "0A0a0a0a0a0a0a0a" }),
    row({ contentVersion: "0a0a0a0a0a0a0a" }),
    row({ contentVersion: "0a".repeat(32) }),
    row({ contentVersion: 7 }),
    row({ contentVersion: undefined }),
    row({ kind: "document" }),
    row({ generated: "video" }),
    row({ fileReferenceId: "file-3-5-2-1" }),
  ]) {
    run.outputs = [output];
    assert.throws(() => decodeAppSnapshot(value), JSON.stringify(output));
  }
  // A reference is only a reference.
  run.outputs = [];
  run.tools = [];
  const reference = clone(value);
  reference.tasks[0].runs[0].tools = [
    {
      afterOutputCount: null,
      id: "tool-1",
      order: "1",
      name: "GenerateImage",
      bash: null,
      presentation: null,
      errorDetail: null,
      mcpToolName: null,
      connectorNamespace: null,
      approvalRequestId: null,
      input: "{}",
      progress: "",
      content: "ok",
      state: "completed",
      isError: false,
      elapsedMs: "1",
      inputTruncated: false,
      progressTruncated: false,
      contentTruncated: false,
      redacted: false,
      fileRefs: [
        {
          id: "image",
          title: "",
          displayPath: "image.png",
          generatedImage: true,
        },
      ],
    },
  ];
  assert.throws(() => decodeAppSnapshot(reference));
});

// Outputs are shown by kind and place alone: no output contract carries how
// a file became one.
test("no output contract names how an output was made", () => {
  const source = readFileSync(
    new URL("../frontend/src/contracts/contracts.ts", import.meta.url),
    "utf8",
  );
  for (const name of [
    "OutputView",
    "ConversationOutputView",
    "FileReferenceView",
    "RunFileReferences",
  ]) {
    const start = source.indexOf(`export type ${name} =`);
    assert.notEqual(start, -1, name);
    const end = source.indexOf("\nexport ", start + 1);
    assert.doesNotMatch(source.slice(start, end), /generated/i, name);
  }
});

test("handoff history keeps model advice separate from user and cancellation attribution", () => {
  const value = clone(fixture);
  const record = {
    requestId: "18",
    runId: "7",
    order: "1",
    kind: "permission",
    state: "allowed_once",
    detail: "",
    itemCount: 0,
    detailTruncated: false,
    redacted: false,
    answeredBy: "user",
    policyBasis: null,
    reviewReason: null,
    agentRequestId: "",
    permission: null,
    review: {
      outcome: "needs_user",
      cause: "reviewer_concern",
      reason: "Confirm this publication.",
      durationMs: null,
      usage: null,
    },
  };
  value.tasks[0].uiHistory.push(record);
  assert.doesNotThrow(() => decodeAppSnapshot(value));
  record.state = "cancelled";
  record.answeredBy = null;
  assert.doesNotThrow(() => decodeAppSnapshot(value));
  record.reviewReason = "Wrong attribution";
  assert.throws(() => decodeAppSnapshot(value));
  record.reviewReason = null;
  record.review.reason = "bad\nreason";
  assert.throws(() => decodeAppSnapshot(value));
  record.review = {
    outcome: "failed",
    cause: "timeout",
    reason: null,
    durationMs: null,
    usage: null,
  };
  assert.doesNotThrow(() => decodeAppSnapshot(value));
});

test("a review audit carries its time and usage, and refuses spending no review produces", () => {
  const value = clone(fixture);
  const usage = {
    input: "11",
    output: "7",
    cacheRead: "3",
    cacheCreation: "2",
  };
  const record = {
    requestId: "18",
    runId: "7",
    order: "1",
    kind: "permission",
    state: "allowed_once",
    detail: "",
    itemCount: 0,
    detailTruncated: false,
    redacted: false,
    answeredBy: "user",
    policyBasis: null,
    reviewReason: null,
    agentRequestId: "",
    permission: null,
    review: {
      outcome: "needs_user",
      cause: "reviewer_concern",
      reason: "Confirm this publication.",
      durationMs: "3250",
      usage,
    },
  };
  value.tasks[0].uiHistory.push(record);
  const decoded = decodeAppSnapshot(value).tasks[0].uiHistory.at(-1).review;
  assert.equal(decoded.durationMs, "3250");
  assert.deepEqual(decoded.usage, usage);
  const rejects = (review) => {
    record.review = review;
    assert.throws(() => decodeAppSnapshot(value), /review/);
  };
  const accepts = (review) => {
    record.review = review;
    assert.doesNotThrow(() => decodeAppSnapshot(value));
  };
  // A decision with a known time reports what its reply used.
  rejects({
    outcome: "needs_user",
    cause: "reviewer_concern",
    reason: "Confirm.",
    durationMs: "3250",
    usage: null,
  });
  rejects({
    outcome: "needs_user",
    cause: "reviewer_concern",
    reason: "Confirm.",
    durationMs: "-1",
    usage,
  });
  rejects({
    outcome: "needs_user",
    cause: "reviewer_concern",
    reason: "Confirm.",
    durationMs: "1.5",
    usage,
  });
  rejects({
    outcome: "needs_user",
    cause: "reviewer_concern",
    reason: "Confirm.",
    durationMs: "3250",
    usage: { ...usage, input: "x" },
  });
  // A failure may have spent tokens, or not.
  accepts({
    outcome: "failed",
    cause: "invalid_response",
    reason: null,
    durationMs: "60000",
    usage,
  });
  accepts({
    outcome: "failed",
    cause: "timeout",
    reason: null,
    durationMs: "60000",
    usage: null,
  });
  // Never reviewed: nothing spent.
  rejects({
    outcome: "not_started",
    cause: "sensitive_location",
    reason: null,
    durationMs: "1",
    usage: null,
  });
  rejects({
    outcome: "not_started",
    cause: "sensitive_location",
    reason: null,
    durationMs: null,
    usage,
  });
  // Superseded: a person answered first, or the run ended.
  accepts({
    outcome: "superseded",
    cause: null,
    reason: null,
    durationMs: "1500",
    usage: null,
  });
  rejects({
    outcome: "superseded",
    cause: "state_changed",
    reason: null,
    durationMs: "1500",
    usage: null,
  });
  rejects({
    outcome: "superseded",
    cause: null,
    reason: "No reason.",
    durationMs: "1500",
    usage: null,
  });
  rejects({
    outcome: "superseded",
    cause: null,
    reason: null,
    durationMs: "1500",
    usage,
  });
  record.review = {
    outcome: "superseded",
    cause: null,
    reason: null,
    durationMs: "1500",
    usage: null,
  };
  record.state = "cancelled";
  record.answeredBy = null;
  assert.doesNotThrow(() => decodeAppSnapshot(value));
  // An unattended request released unanswered while under review.
  record.state = "unanswered";
  assert.doesNotThrow(() => decodeAppSnapshot(value));
  record.state = "allowed_once";
  record.answeredBy = "policy";
  record.policyBasis = "grant";
  assert.throws(() => decodeAppSnapshot(value), /superseded|review/);
});

test("a policy answer names why MetaWork's rules answered, and no other answer names a basis", () => {
  // Product writes these exact records (task/view.zig pins them).
  const records = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/permission-policy-records.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  const value = clone(fixture);
  value.tasks[0].uiHistory.push(...records);
  assert.deepEqual(
    decodeAppSnapshot(value)
      .tasks[0].uiHistory.slice(-records.length)
      .map((record) => [record.answeredBy, record.policyBasis]),
    [
      ["policy", "grant"],
      ["policy", "hard_limit"],
      ["policy", "user_named_host"],
      ["reviewer", null],
      ["user", null],
    ],
  );
  const rejects = (index, change) => {
    const broken = clone(value);
    const tail = broken.tasks[0].uiHistory.length - records.length;
    Object.assign(broken.tasks[0].uiHistory[tail + index], change);
    assert.throws(() => decodeAppSnapshot(broken), /policy|basis/);
  };
  // A policy answer without its basis, or with one Product never writes.
  rejects(0, { policyBasis: null });
  rejects(0, { policyBasis: "whim" });
  // Nobody else names one.
  rejects(3, { policyBasis: "grant" });
  rejects(4, { policyBasis: "hard_limit" });
  // A hard limit only denies; a host the user wrote only allows.
  rejects(1, { state: "allowed_once" });
  rejects(2, { state: "denied" });
  // A remembered choice does either.
  const denied = clone(value);
  denied.tasks[0].uiHistory.at(-records.length).state = "denied";
  assert.doesNotThrow(() => decodeAppSnapshot(denied));
});

test("every review audit Product writes decodes, for each way a request ends at each review phase", () => {
  // The Zig lifecycle test drives each path and phase and checks Product
  // wrote exactly these shapes; here the Renderer must accept every one.
  const shapes = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/permission-review-audits.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  assert.ok(shapes.length >= 16);
  assert.ok(
    shapes.some((shape) => shape.path === "unattended_reviewer_answer"),
    "a scheduled run's reviewer answer is among Product's records",
  );
  const usage = {
    input: "11",
    output: "7",
    cacheRead: "3",
    cacheCreation: "2",
  };
  for (const shape of shapes) {
    const value = clone(fixture);
    const reason = shape.review?.reason ? "A reviewer's reason." : null;
    // The record sits in a Run like the one Product wrote it in: a
    // scheduled occurrence's Run is noninteractive.
    value.tasks[0].runs[0].permissionInteraction = shape.interaction;
    value.tasks[0].uiHistory.push({
      requestId: "18",
      runId: "7",
      order: "1",
      kind: "permission",
      state: shape.state,
      detail: "",
      itemCount: 0,
      detailTruncated: false,
      redacted: false,
      answeredBy: shape.answeredBy,
      policyBasis: shape.policyBasis,
      reviewReason: shape.answeredBy === "reviewer" ? reason : null,
      agentRequestId: "",
      permission: null,
      review:
        shape.review === null
          ? null
          : {
              outcome: shape.review.outcome,
              cause: shape.review.cause,
              reason,
              durationMs: shape.review.durationMs ? "1500" : null,
              usage: shape.review.usage ? usage : null,
            },
    });
    assert.doesNotThrow(
      () => decodeAppSnapshot(value),
      `${shape.path} at ${shape.phase}`,
    );
    if (shape.path !== "unattended_reviewer_answer") continue;
    // Product never writes the reviewer's refusal in an unattended Run: a
    // step it would refuse there goes to a person.
    const refused = clone(value);
    Object.assign(refused.tasks[0].uiHistory.at(-1), { state: "denied" });
    refused.tasks[0].uiHistory.at(-1).review.outcome = "deny";
    assert.throws(
      () => decodeAppSnapshot(refused),
      /unattended Run's reviewer only allows once/,
    );
  }
});

test("a review start is published only while the review is under way", () => {
  const value = clone(fixture);
  const task = value.tasks[0];
  assert.equal(
    decodeAppSnapshot(value).tasks[0].permissionReviewStartedAtUnixMs,
    null,
  );
  task.permissionReviewStartedAtUnixMs = "1765000000000";
  assert.throws(
    () => decodeAppSnapshot(value),
    /permissionReviewStartedAtUnixMs/,
  );
  task.approvalMode = "auto_review";
  task.permissionReviewState = "reviewing";
  assert.equal(
    decodeAppSnapshot(value).tasks[0].permissionReviewStartedAtUnixMs,
    "1765000000000",
  );
  // Unknown while reviewing is still a review under way.
  task.permissionReviewStartedAtUnixMs = null;
  assert.doesNotThrow(() => decodeAppSnapshot(value));
  task.permissionReviewStartedAtUnixMs = "0";
  assert.throws(
    () => decodeAppSnapshot(value),
    /permissionReviewStartedAtUnixMs/,
  );
  delete task.permissionReviewStartedAtUnixMs;
  assert.throws(
    () => decodeAppSnapshot(value),
    /permissionReviewStartedAtUnixMs/,
  );
});

test("rejection-limit handoff keeps the model reason and no new approval mode", () => {
  const value = clone(fixture);
  const task = value.tasks[0];
  task.approvalMode = "auto_review";
  task.permissionReviewState = "needs_user";
  task.permissionReviewExplanation = {
    cause: "rejection_limit",
    reason: "Confirm this operation.",
  };
  assert.doesNotThrow(() => decodeAppSnapshot(value));
  task.permissionReviewExplanation.reason = "bad\nreason";
  assert.throws(() => decodeAppSnapshot(value));
  task.permissionReviewExplanation = {
    cause: "timeout",
    reason: "Not a model reason",
  };
  assert.throws(() => decodeAppSnapshot(value));
});

test("calendar Schedule projection strictly validates frequency, zone and timestamp", () => {
  const snapshot = clone(fixture);
  Object.assign(snapshot.capabilities, {
    scheduledTasks: true,
    scheduledTaskPersistence: true,
    scheduledTaskPersistenceHealth: "ready",
    backgroundScheduleWake: true,
  });
  const entries = JSON.parse(
    readFileSync(
      new URL(
        "../src/product/schedule/renderer_projection.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  snapshot.scheduledTasks = [entries[0]];
  for (const frequency of ["hourly", "daily", "weekly", "monthly", "yearly"]) {
    snapshot.scheduledTasks[0].recurrence.frequency = frequency;
    if (frequency !== "weekly" && frequency !== "monthly")
      delete snapshot.scheduledTasks[0].recurrence.days;
    assert.equal(
      decodeAppSnapshot(snapshot).scheduledTasks[0].recurrence.frequency,
      frequency,
    );
  }
  for (const patch of [
    { frequency: "unknown" },
    { timezone: "Invalid Zone" },
    { timezone: "" },
    { startAtUnixSeconds: "253402300800" },
    { startAtUnixSeconds: "01" },
    { everySeconds: "86400" },
    { localTime: "24:00" },
    { localTime: null },
  ]) {
    const invalid = clone(snapshot);
    Object.assign(invalid.scheduledTasks[0].recurrence, patch);
    assert.throws(() => decodeAppSnapshot(invalid));
  }
  snapshot.scheduledTasks[0].recurrence.timezone = "Factory";
  assert.equal(
    decodeAppSnapshot(snapshot).scheduledTasks[0].recurrence.localTime,
    "08:33",
  );
});

test("calendar day sets decode strictly and preserve all selected dates", () => {
  const snapshot = clone(fixture);
  Object.assign(snapshot.capabilities, {
    scheduledTasks: true,
    scheduledTaskPersistence: true,
    scheduledTaskPersistenceHealth: "ready",
    backgroundScheduleWake: true,
  });
  const entries = JSON.parse(
    readFileSync(
      new URL(
        "../src/product/schedule/renderer_projection.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  snapshot.scheduledTasks = [entries[0]];
  Object.assign(snapshot.scheduledTasks[0].recurrence, {
    frequency: "weekly",
    days: [1, 3, 7],
  });
  assert.deepEqual(
    decodeAppSnapshot(snapshot).scheduledTasks[0].recurrence.days,
    [1, 3, 7],
  );
  for (const days of [[], [0], [8], [1, 1], [3, 1], [1.5], ["1"], null]) {
    const invalid = clone(snapshot);
    invalid.scheduledTasks[0].recurrence.days = days;
    assert.throws(() => decodeAppSnapshot(invalid));
  }
  snapshot.scheduledTasks[0].recurrence.frequency = "daily";
  assert.throws(() => decodeAppSnapshot(snapshot));
});

test("Task projects allow retained identities outside the Snapshot and validate projected kinds", () => {
  const retained = clone(fixture);
  retained.tasks[0].projectId = "18446744073709551615";
  assert.equal(
    decodeAppSnapshot(retained).tasks[0].projectId,
    "18446744073709551615",
  );
  const automatic = clone(fixture);
  automatic.workspaces[0].kind = "automatic";
  automatic.workspaces[0].recentOrder = "0";
  automatic.workspaces[0].projectEntry = false;
  assert.throws(() => decodeAppSnapshot(automatic), /Manual Workspace/);
  delete retained.tasks[0].projectId;
  assert.throws(() => decodeAppSnapshot(retained), /projectId/);
});

test("Task project results validate identity, nullable target and exact business rejection", () => {
  const applied = { applied: true, taskId: "3", projectId: "9", reason: null };
  assert.deepEqual(decodeTaskProjectResult(applied, "3"), applied);
  assert.deepEqual(
    decodeTaskProjectResult({ ...applied, projectId: null }, "3"),
    { ...applied, projectId: null },
  );
  assert.throws(
    () => decodeTaskProjectResult(applied, "4"),
    /identity mismatch/,
  );
  assert.throws(
    () => decodeTaskProjectResult({ ...applied, projectId: "0" }, "3"),
    /positive/,
  );
  assert.throws(
    () =>
      decodeTaskProjectResult(
        { ...applied, applied: false, reason: "project_unavailable" },
        "3",
      ),
    /expected null/,
  );
  const rejected = {
    applied: false,
    taskId: "3",
    projectId: null,
    reason: "project_unavailable",
  };
  assert.deepEqual(decodeTaskProjectResult(rejected, "3"), rejected);
});

test("pin results validate identity, the committed value and exact business rejection", () => {
  const applied = { applied: true, taskId: "3", pinned: true, reason: null };
  assert.deepEqual(decodeTaskPinnedResult(applied, "3"), applied);
  assert.deepEqual(decodeTaskPinnedResult({ ...applied, pinned: false }, "3"), {
    ...applied,
    pinned: false,
  });
  for (const invalid of [
    { ...applied, pinned: null },
    { ...applied, reason: "task_missing" },
    { ...applied, applied: false, reason: "task_missing" },
    { ...applied, recentOrder: "1" },
  ])
    assert.throws(() => decodeTaskPinnedResult(invalid, "3"));
  assert.throws(
    () => decodeTaskPinnedResult(applied, "4"),
    /identity mismatch/,
  );
  for (const reason of ["task_missing", "task_unavailable", "shutting_down"]) {
    const rejected = { applied: false, taskId: "3", pinned: null, reason };
    assert.deepEqual(decodeTaskPinnedResult(rejected, "3"), rejected);
  }
  assert.throws(() =>
    decodeTaskPinnedResult(
      {
        applied: false,
        taskId: "3",
        pinned: null,
        reason: "project_unavailable",
      },
      "3",
    ),
  );

  const accepted = { accepted: true, workspaceId: "1", reason: null };
  assert.deepEqual(decodeProjectPinResult(accepted, "1"), accepted);
  for (const reason of [
    "workspace_unavailable",
    "workspace_changed",
    "workspace_removing",
    "capacity_reached",
  ]) {
    const rejected = { accepted: false, workspaceId: "1", reason };
    assert.deepEqual(decodeProjectPinResult(rejected, "1"), rejected);
  }
  for (const invalid of [
    { ...accepted, reason: "workspace_changed" },
    { accepted: false, workspaceId: "1", reason: null },
    { accepted: false, workspaceId: "1", reason: "task_close_failed" },
    { ...accepted, workspaceId: "2" },
    { ...accepted, pinned: true },
  ])
    assert.throws(() => decodeProjectPinResult(invalid, "1"));
});

test("handoff contracts distinguish an empty confirmed history, ambiguous defaults and a recovered creation", () => {
  const storeId = "a".repeat(32);
  assert.deepEqual(decodeHandoffSessions({ storeId, sessions: [] }), {
    storeId,
    sessions: [],
  });
  assert.throws(() =>
    decodeHandoffSessions({ storeId: "stale", sessions: [] }),
  );
  assert.throws(() =>
    decodeHandoffSessions({
      storeId,
      sessions: [
        { taskId: "1", preferred: true },
        { taskId: "2", preferred: true },
      ],
    }),
  );
  assert.equal(decodeHandoffReceipt({ taskId: null }), null);
  assert.equal(decodeHandoffReceipt({ taskId: "7" }), "7");
  assert.throws(() => decodeHandoffReceipt({ taskId: "07" }));
  assert.throws(() => assertHandoffSaved({ saved: false }));
  const result = {
    accepted: true,
    taskId: "7",
    bindingEpoch: "1",
    mcpAuthority: { kind: "ready", selection: "none" },
    reason: null,
    projectId: null,
    existing: true,
  };
  assert.deepEqual(decodeTaskCreateResult(result), result);
});

test("insert, withdraw and delete results name the message and say why not", () => {
  const identity = { taskId: "3", operationId: "op-1" };
  assert.deepEqual(
    decodeInsertInputResult(
      { ...identity, accepted: true, reason: null },
      "3",
      "op-1",
    ),
    { ...identity, accepted: true, reason: null },
  );
  for (const reason of ["skill_run", "not_waiting", "task_unavailable"])
    assert.equal(
      decodeInsertInputResult(
        { ...identity, accepted: false, reason },
        "3",
        "op-1",
      ).reason,
      reason,
    );
  assert.equal(
    decodeWithdrawInputResult(
      { ...identity, withdrawn: false, reason: "starting" },
      "3",
      "op-1",
    ).reason,
    "starting",
  );
  // A queued message taken back to edit stops, or says why not.
  assert.deepEqual(
    decodeStopInputResult(
      { ...identity, stopped: true, reason: null },
      "3",
      "op-1",
    ),
    { ...identity, stopped: true, reason: null },
  );
  for (const reason of ["not_waiting", "starting", "task_unavailable"])
    assert.equal(
      decodeStopInputResult(
        { ...identity, stopped: false, reason },
        "3",
        "op-1",
      ).reason,
      reason,
    );
  // A message the user stopped is deleted from the record, or says why not.
  assert.deepEqual(
    decodeDeleteInputResult(
      { ...identity, deleted: true, reason: null },
      "3",
      "op-1",
    ),
    { ...identity, deleted: true, reason: null },
  );
  for (const reason of ["not_stopped", "task_unavailable"])
    assert.equal(
      decodeDeleteInputResult(
        { ...identity, deleted: false, reason },
        "3",
        "op-1",
      ).reason,
      reason,
    );
  for (const [decode, done, reason] of [
    [decodeInsertInputResult, "accepted", "skill_run"],
    [decodeWithdrawInputResult, "withdrawn", "starting"],
    [decodeStopInputResult, "stopped", "starting"],
    [decodeDeleteInputResult, "deleted", "not_stopped"],
  ])
    for (const invalid of [
      { ...identity, [done]: true, reason },
      { ...identity, [done]: false, reason: null },
      { ...identity, [done]: false, reason: "too_late" },
      { ...identity, operationId: "op-2", [done]: true, reason: null },
      { ...identity, [done]: true, reason: null, runId: "4" },
    ])
      assert.throws(() => decode(invalid, "3", "op-1"));
});

test("nothing of what the Host says of messages it gave back, or of a conversation that is lost, is lost", () => {
  const returned = { inputSubmissions: hostFixture("messages-returned") };
  assert.deepEqual(decodedTaskFields(returned), returned);
  const gone = hostFixture("conversation-lost");
  assert.deepEqual(decodedTaskFields(gone, { atRest: true }), gone);
});

test("a message asked for in place of a Run is accepted, or says why that Run goes on", () => {
  const identity = { taskId: "3", operationId: "op-1" };
  const decode = (result) =>
    decodeInterruptInputResult({ ...identity, ...result }, "3", "op-1");
  assert.deepEqual(decode({ accepted: true, reason: null }), {
    ...identity,
    accepted: true,
    reason: null,
  });
  for (const reason of [
    "run_changed",
    "history_unconfirmed",
    "run_finishing",
    "not_waiting",
    "task_unavailable",
  ])
    assert.equal(decode({ accepted: false, reason }).reason, reason);
  for (const invalid of [
    { accepted: true, reason: "run_changed" },
    { accepted: false, reason: null },
    { accepted: false, reason: "too_late" },
    { accepted: true, reason: null, operationId: "op-2" },
    { accepted: true, reason: null, runId: "4" },
  ])
    assert.throws(() => decode(invalid));
  // An insert names no Run, so none can have changed, and stops none either.
  for (const reason of ["run_changed", "history_unconfirmed"])
    assert.throws(() =>
      decodeInsertInputResult(
        { ...identity, accepted: false, reason },
        "3",
        "op-1",
      ),
    );
});

test("a continuation is answered like any message, and refused when the turn cannot be continued", () => {
  const rejected = {
    taskId: "3",
    operationId: "recover-1",
    outcome: "rejected",
    reason: "continue_unavailable",
  };
  assert.equal(
    decodeSendInputResult(rejected, "3").reason,
    "continue_unavailable",
  );
  assert.throws(() =>
    decodeSendInputResult({ ...rejected, reason: "not_continuable" }, "3"),
  );
});

test("an execution restart answers only with what it met", () => {
  for (const outcome of ["resumed", "not_held", "shutting_down"])
    assert.equal(decodeExecutionRestartResult({ outcome }), outcome);
  for (const invalid of [
    { outcome: "restarted" },
    { outcome: "resumed", taskId: "3" },
    {},
    null,
  ])
    assert.throws(() => decodeExecutionRestartResult(invalid));
});
