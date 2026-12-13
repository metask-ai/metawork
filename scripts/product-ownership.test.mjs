// Product ownership guards (docs/plans/product-owner-architecture.md §4.3).
//
// These guards read source as syntax trees through
// build_support/product_ownership.zig: they ask what a node is and where it
// sits, never how it is spelled. Names appear only in the registries below,
// and the registries are what review reads. The type guards (G1's port shape,
// G6's field registry, G7's fact origins) are Zig tests in
// src/product/control/ownership.zig.
//
// Every guard is proven twice: on a synthetic file under
// build_support/product_ownership/ that writes the violation the ways a name
// pattern misses, and on the repository with a ratchet.
//
// Ratchets: each constant is today's count. A change that lowers a count
// lowers its constant in the same commit; none may rise. A new Bridge command
// or a new Control component that needs one more Task method or field raises
// its constant only with the reason in the PR (G8).

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("../", import.meta.url));
const tool = "build_support/product_ownership.zig";
const fixtures = "build_support/product_ownership";

const RATCHET = {
  // G3: function types in Task code outside registered capabilities. PR 2a
  // removed the input queue's seven callback fields and its four parameter
  // callbacks (57 -> 46).
  taskCallbacks: 46,
  // G1, G8: distinct Task methods Control production code calls.
  taskMethodsCalledByControl: 200,
  // G5: lines where Control production code reads an aggregate's own field
  // or a record nested in what a Task query returned.
  controlInternalReads: 63,
  // G8: fields of the Control Runtime. Each is registered with its category
  // in src/product/control/ownership.zig (G6). PR 2a added the Task driver
  // (a component: its reentry tripwire and end-of-pass publication).
  controlFields: 78,
};

// G3: the only containers a Task file may declare a function type in. Each is
// a leaf capability that never enters a Control transaction and never comes
// back to Task: executors, notifiers, clocks and traces; projection,
// redaction and credential-scrub buffers; the history store port; the release
// function of an owned lease; path and file-open checks; the Account 401 sink.
const TASK_CAPABILITIES = [
  "task/runtime.zig:ExecutorPort",
  "task/runtime.zig:ExecutorCancellation",
  "task/runtime.zig:RunNotifier",
  "task/runtime.zig:RunClock",
  "task/runtime.zig:RunAcceptanceEffect",
  "task/runtime.zig:EventDrainStatus",
  "task/runtime.zig:WorkspaceOrderEffect",
  "task/runtime.zig:FileChangeDiffEffects",
  "task/runtime.zig:FileReaderPreparation",
  "task/runtime.zig:TextProjection",
  "task/runtime.zig:RedactionEffects",
  "task/runtime.zig:MetaskUnauthorizedSink",
  "task/execution.zig:Notifier",
  "task/execution.zig:RunTrace",
  "task/execution.zig:CompletionFactory",
  "task/execution.zig:TextProjector",
  "task/approval_job.zig:Notifier",
  "task/recovery_job.zig:Notifier",
  "task/recovery_job.zig:Job",
  "task/persistence.zig:Capability",
  "task/persistence.zig:CredentialScrub",
  "task/persistence.zig:RestoreProjection",
  "task/state.zig:EventProjection",
  "task/state.zig:OwnedImageExecution",
  "task/state.zig:OwnedVideoExecution",
  "task/state.zig:OwnedFileDelivery",
  "task/state.zig:OwnedFileReaders",
  "task/view.zig:TextProjection",
  "task/view.zig:CatalogProjection",
  "task/view.zig:PendingUiProjection",
  "task/view.zig:FileOpen",
  "task/view.zig:Input",
];

// G1: what src/product/task.zig exports. A new export is a new way for
// Control to reach into Task; it is added here only after review.
const TASK_EXPORTS = [
  "Runtime",
  "SensitivePlace",
  "sensitive_places",
  "HistoryInput",
  "SearchCursor",
  "search_query_bytes",
  "search_result_limit",
  "search_snippet_bytes",
  "writeSearchCursor",
  "CreateTaskInput",
  "PreparedCreate",
  "HandoffLink",
  "PreparedModelIntent",
  "ModelIntentError",
  "PreparedRun",
  "PreparedCompact",
  "PreparedUiResponse",
  "PreparedPermissionReview",
  "PermissionReviewIdentity",
  "PermissionReviewEffects",
  "PermissionReviewOutcome",
  "TerminalSummary",
  "PlanDue",
  "RunInput",
  "SkillReference",
  "selectSkillInput",
  "selectSkillReference",
  "compileSkillInput",
  "Submission",
  "InputSubmission",
  "InputAction",
  "TaskMutation",
  "MutationImpact",
  "mutationImpact",
  "OwnedImageExecution",
  "OwnedVideoExecution",
  "MediaCredentialGeneration",
  "MediaCredentials",
  "PendingInterruption",
  "OwnedFileReaders",
  "FileReaderPreparation",
  "OwnedFileDelivery",
  "RunError",
  "EditError",
  "EventRejection",
  "MultimodalAttachment",
  "AttachmentMedia",
  "attachment_media_name_bytes",
  "attachment_media_max_thumbnail_bytes",
  "attachment_media_max_thumbnail_side",
  "PermissionChoice",
  "UiResponse",
  "FailureRecord",
  "FileReference",
  "OutputFileReference",
  "OutputRegistrationReference",
  "FileChangeDiffAdmission",
  "ProjectionAuthorityQuery",
  "ProjectionAuthority",
  "ProjectionEffects",
  "ProcessPage",
  "ProcessPageState",
  "RecoveryAdmissionEffects",
  "RecoveryWorkspaceTrust",
  "ProjectedText",
  "TextProjection",
  "DurableCommit",
  "CheckpointEffects",
  "SessionReleaseOutcome",
  "DeletionEffects",
  "OperationEffects",
  "WorkspaceOrderEffect",
  "RunClock",
  "RunTrace",
  "RunNotification",
  "RunNotificationKind",
  "RunNotifier",
  "EventDrainStatus",
  "EventEffects",
  "ReleaseEffects",
  "RecoveryAuthorityQuery",
  "RestoreCapabilities",
  "ModelIntentAuthority",
  "RecoveryExternalAuthority",
  "RecoveryEffects",
  "LifecycleEffects",
  "Protocol",
  "PermissionProfile",
  "ApprovalMode",
  "approval_capacity",
  "ApprovalExecutor",
  "ApprovalNotifier",
  "ApprovalRecoveryOutcome",
  "ApprovalFailureReason",
  "PermissionInteraction",
  "McpAuthority",
  "RunOutcome",
  "RunCause",
  "FileReferencePosition",
  "FileReferenceRange",
  "ProjectionError",
  "max_permission_presentation_bytes",
  "ProjectionText",
  "FileOpenKind",
  "FileOpen",
  "ToolProjection",
  "writeInput",
  "writeSendInputResult",
  "writeInputAcceptance",
  "ModelSelectionAvailability",
  "history",
  "checkpoint_store",
  "file_change_store",
  "testing",
  "SendInputResult",
  "InputAcceptance",
  "protocol",
  "Leaves",
  "CommandResult",
  "RedactionEffects",
  "RunAcceptanceEffect",
];

// G5: Control's fields that hold an aggregate, and where that aggregate's
// Runtime is declared. Its fields are the aggregate's own state.
const CONTROL_AGGREGATES = {
  updates: "src/product/update.zig",
  office_python: "src/product/office_component.zig",
  inbox: "src/product/inbox.zig",
  workspace: "src/product/workspace/runtime.zig",
  attachments: "src/product/attachment.zig",
  task_runtime: "src/product/task/runtime.zig",
  schedule: "src/product/schedule/runtime.zig",
  skill: "src/product/skill/runtime.zig",
  custom_providers: "src/product/models/runtime.zig",
  mcp: "src/product/mcp/runtime.zig",
};

// Only the history writer writes history or reads it back (§4.2, PR 1): the
// store port, how files name its module, and what on it writes. The approval
// lane's jobs run the writer's background commits and readbacks on a worker
// thread; approval_job.zig keeps those jobs (§5.1, approval.zig row).
const HISTORY_PORT = {
  store: "src/product/task/persistence.zig:Capability",
  modules:
    "product_task_persistence,persistence.zig,metawork_product_task.history",
  methods: "commit,commitConfirmed,resolveCommit,recover",
  fields:
    "generation_commit_fn,commit_fn,confirmed_commit_fn,resolve_commit_fn,recover_fn",
};
const HISTORY_WRITERS = [
  "src/product/control/history_writer.zig",
  "src/product/task/approval_job.zig",
];

function zigFiles(directory) {
  return readdirSync(join(root, directory))
    .filter((name) => name.endsWith(".zig"))
    .sort()
    .map((name) => `${directory}/${name}`);
}

function zigTree(directory) {
  return readdirSync(join(root, directory), { recursive: true })
    .map((name) => name.replaceAll("\\", "/"))
    .filter((name) => name.endsWith(".zig"))
    .sort()
    .map((name) => `${directory}/${name}`);
}

function guard(command, options, files) {
  const args = [
    "run",
    tool,
    "--cache-dir",
    join(".zig-cache", "product-ownership"),
    "--",
    command,
  ];
  for (const [name, value] of Object.entries(options)) {
    args.push(`--${name}`, value);
  }
  args.push(...files);
  const result = spawnSync("zig", args, {
    cwd: root,
    encoding: "utf8",
    maxBuffer: 64 * 1024 * 1024,
  });
  if (result.error) throw result.error;
  assert.equal(result.status, 0, result.stderr);
  return JSON.parse(result.stdout);
}

function controlScope(runtime, task, aggregates) {
  return {
    runtime,
    task,
    aggregates: Object.entries(aggregates)
      .map(([field, file]) => `${field}=${file}`)
      .join(","),
  };
}

// Lines of a fixture that carry `<tag> violation`.
function expectedLines(file, tag) {
  return readFileSync(join(root, file), "utf8")
    .split("\n")
    .flatMap((line, index) =>
      line.includes(`// ${tag} violation`) ? [index + 1] : [],
    );
}

function reportedLines(violations, file) {
  return [
    ...new Set(violations.filter((v) => v.file === file).map((v) => v.line)),
  ].sort((a, b) => a - b);
}

function describe(violations) {
  return violations.map((v) => `${v.file}:${v.line} ${v.detail}`).join("\n");
}

function assertRatchet(name, actual, details) {
  assert.ok(
    actual <= RATCHET[name],
    `${name} rose from ${RATCHET[name]} to ${actual}:\n${details}`,
  );
  assert.equal(
    actual,
    RATCHET[name],
    `${name} fell to ${actual}; lower RATCHET.${name} in this change`,
  );
}

test("G3 rejects a callback however it is written", () => {
  const file = `${fixtures}/callbacks.zig`;
  const { violations } = guard("functions", { capabilities: "RunNotifier" }, [
    file,
  ]);
  assert.deepEqual(
    reportedLines(violations, file),
    expectedLines(file, "G3"),
    describe(violations),
  );
});

test("Task declares function types only in registered capabilities (G3)", () => {
  const { violations } = guard(
    "functions",
    { capabilities: TASK_CAPABILITIES.join(",") },
    zigTree("src/product/task"),
  );
  assertRatchet("taskCallbacks", violations.length, describe(violations));
});

test("G1 rejects an export the Task facade did not register", () => {
  const { exports } = guard("exports", {}, [`${fixtures}/task_facade.zig`]);
  assert.deepEqual(
    exports.filter((name) => !["Runtime", "SendInputResult"].includes(name)),
    ["internal"],
  );
});

test("the Task facade exports only registered declarations (G1)", () => {
  const { exports } = guard("exports", {}, ["src/product/task.zig"]);
  assert.deepEqual(
    exports.filter((name) => !TASK_EXPORTS.includes(name)),
    [],
    "register a new Task export here only after review",
  );
  assert.deepEqual(
    TASK_EXPORTS.filter((name) => !exports.includes(name)),
    [],
    "remove the exports Task no longer has from TASK_EXPORTS",
  );
});

test("G5 rejects internal reads through aliases, captures and helpers", () => {
  const directory = `${fixtures}/control`;
  const file = `${directory}/runtime.zig`;
  const split = `${directory}/writer.zig`;
  const { reads, taskCalls, fields } = guard(
    "control",
    controlScope(file, "task_runtime", {
      mcp: `${directory}/mcp.zig`,
      task_runtime: `${directory}/task.zig`,
    }),
    [file, split],
  );
  for (const source of [file, split]) {
    assert.deepEqual(
      reportedLines(reads, source),
      expectedLines(source, "G5"),
      describe(reads),
    );
  }
  assert.deepEqual(Object.keys(taskCalls).sort(), [
    "modelFacts",
    "sendInput",
    "setApprovalMode",
  ]);
  assert.equal(taskCalls.modelFacts, 2);
  assert.deepEqual(
    fields.map((field) => field.name),
    ["mcp", "task_runtime", "shutting_down", "revision", "component"],
  );
});

test("Control keeps to its counted Task methods, fields and reads (G1, G5, G8)", () => {
  const runtime = "src/product/control/runtime.zig";
  const { reads, taskCalls, fields } = guard(
    "control",
    controlScope(runtime, "task_runtime", CONTROL_AGGREGATES),
    zigTree("src/product/control"),
  );
  assertRatchet(
    "taskMethodsCalledByControl",
    Object.keys(taskCalls).length,
    Object.keys(taskCalls).sort().join("\n"),
  );
  assertRatchet(
    "controlFields",
    fields.length,
    fields.map((f) => f.name).join("\n"),
  );
  assertRatchet("controlInternalReads", reads.length, describe(reads));
  // The bypass the old name-based guard missed (CR:8853 at 9ec33f29): Control
  // compares an installed binding's protocol. It must be one of the reads.
  assert.ok(
    reads.some(
      (read) =>
        read.file === runtime &&
        read.detail.startsWith("reads .protocol nested"),
    ),
    describe(reads),
  );
});

test("G4 reports every path from the execution table or an owner callback to a reentry root", () => {
  const files = zigFiles(`${fixtures}/package`);
  const { violations } = guard("reach", {}, files);
  const driver = `${fixtures}/package/driver.zig`;
  assert.deepEqual(
    reportedLines(violations, driver),
    expectedLines(driver, "G4"),
    describe(violations),
  );
  assert.deepEqual(violations.map((v) => v.detail).sort(), [
    "executeRestore -> refreshAfterRestore -> settle -> syncLifecycle",
    "scheduleLaunch -> sendInput",
  ]);
});

test("G7 rejects an else prong in a disposition", () => {
  const file = `${fixtures}/dispositions.zig`;
  const { violations } = guard("dispositions", {}, [file]);
  assert.deepEqual(
    reportedLines(violations, file),
    expectedLines(file, "G7"),
    describe(violations),
  );
});

test("only the history writer writes history, however the port is held", () => {
  const directory = `${fixtures}/history`;
  const file = `${directory}/elsewhere.zig`;
  const { violations, writes } = guard(
    "history",
    {
      ...HISTORY_PORT,
      store: `${directory}/persistence.zig:Capability`,
      writers: `${directory}/writer.zig`,
    },
    zigFiles(directory),
  );
  assert.deepEqual(
    reportedLines(violations, file),
    expectedLines(file, "writer"),
    describe(violations),
  );
  assert.deepEqual(
    writes.map((w) => `${w.file}:${w.detail}`),
    [`${directory}/writer.zig:commit`, `${directory}/writer.zig:resolveCommit`],
  );
});

test("Control and Task write history only through the writer and its lane", () => {
  const { violations, writes } = guard(
    "history",
    { ...HISTORY_PORT, writers: HISTORY_WRITERS.join(",") },
    [...zigTree("src/product/control"), ...zigTree("src/product/task")],
  );
  assert.deepEqual(violations, [], describe(violations));
  // The guard must see the writes it permits, or it proves nothing.
  assert.deepEqual(
    [...new Set(writes.map((w) => `${w.file}:${w.detail}`))].sort(),
    [
      "src/product/control/history_writer.zig:commit",
      "src/product/control/history_writer.zig:commitConfirmed",
      "src/product/control/history_writer.zig:recover",
      "src/product/control/history_writer.zig:resolveCommit",
      "src/product/task/approval_job.zig:commitConfirmed",
      "src/product/task/approval_job.zig:resolveCommit",
    ],
  );
});

test("G8 keeps a command entry thin", () => {
  const directory = `${fixtures}/control`;
  const file = `${directory}/runtime.zig`;
  const { violations } = guard(
    "commands",
    controlScope(file, "task_runtime", {
      mcp: `${directory}/mcp.zig`,
      task_runtime: `${directory}/task.zig`,
    }),
    [file],
  );
  assert.deepEqual(
    reportedLines(violations, file),
    expectedLines(file, "G8"),
    describe(violations),
  );
});
