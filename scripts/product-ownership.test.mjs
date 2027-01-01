// Product ownership guards (docs/product-architecture.md §1.1).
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
// pattern misses, and on the repository against its registry.
//
// The registries are allowlists: the Task Port (`task_port` in
// src/product/control/ownership.zig, G1), the capabilities and the listed
// callbacks Task and Schedule may declare (G3), the paths G4 excuses, and the
// Control field registry (G6, in ownership.zig). Each is exact: a new entry
// fails until review adds it, and one that goes must leave the list. Only
// G5, the lines where Control reads another owner's fields, is still a
// count: it may fall and never rise.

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
  // G5: lines where Control production code reads an aggregate's own field
  // or a record nested in what a Task query returned. PR 3: 61 -> 43; PR 5:
  // 43 -> 42; PR 6: file readers ask Attachment (42 -> 40), Workspace slots
  // are counted through `slotCount` (40 -> 39), Update answers its next
  // check and target (39 -> 37), and Inbox answers for a handoff's account
  // and owns its verified detail and its stop (37 -> 32). What is left is
  // listed with its owner in the PR 6 record.
  controlInternalReads: 32,
};

// G4: functions through which the execution table or an owner callback may
// still change Task's state, and the change that removes each. They never
// excuse a path to a reentry root (the driver, lifecycle sync, a command).
const G4_EXCEPTIONS = {
  // The history store's credential maintenance before every write and every
  // credential sync scrubs Task's preserved history: Control lends the store
  // Task's own write function. Every Task already scrubbed itself of each
  // credential when it learned it; the store repeats it, idempotently. Goes
  // only when the store's credential contract stops calling back into the
  // aggregate (S9 or its own design).
  "task.scrubPreservedHistory": "history_scrub",
};

// G1: the protocol is the driver's. A method registered as `protocol` is
// called only from control/task_driver.zig; a call elsewhere is listed here
// with the file and why.
const PROTOCOL_CALLERS = "src/product/control/task_driver.zig";
const PROTOCOL_EXCEPTIONS = {};

// Task calls of `protocol` methods outside the driver and the exceptions.
function protocolCallsOutsideDriver(sites, port, driver, exceptions) {
  return sites.filter(
    (site) =>
      port.get(site.detail) === "protocol" &&
      site.file !== driver &&
      !(exceptions[site.detail] ?? []).includes(site.file),
  );
}

// G4: every function Control takes as a value is lent, so it is a root,
// except those named here: entry ports the Application calls from its main
// loop as top-level entries, and functions only Control's own components call
// on Control's own stack.
const NOT_LENT = {
  renewMetaskExecutionCredentials: "entry-port",
  retireAccountToken: "entry-port",
  consumeAgentEventsWhileJoining: "control-internal",
  writeViewBlock: "control-internal",
};

// G8: the command entries that are thin today, each marked
// `guard: command`. A command made thin in a later PR joins the list.
const THIN_COMMANDS = ["runTask", "runTaskAtBinding"];

// G1: Task's modules Control may not import. Control's module is given only
// the Task facade (build.zig, product_control_runtime), and Zig refuses a
// file import outside a module's directory, so neither compiles; this guard
// keeps build.zig from handing one in. The history store port, the file
// change store and the view contract are ports and wire contracts.
const TASK_INTERNAL_MODULES = [
  "product_task_runtime",
  "product_task_state",
  "product_task_policy",
  "product_task_execution",
  "product_task_execution_binding",
  "product_task_agent_session",
  "product_task_attachment",
  "product_task_deletion",
  "product_task_recovery",
  "product_task_recovery_job",
  "product_task_approval_job",
  "product_task_worker_lease",
  "product_task_view",
  "product_task_terminal",
  "product_task_checkpoint_record",
  "product_task_shared_session",
  "product_task_sharing",
  "product_task_sharing_job",
  "product_task_checkpoint_store",
];

// G3: the only containers a Task file may declare a function type in. Each is
// a leaf capability that never enters a Control transaction and never comes
// back to Task: executors, notifiers, clocks and traces; projection,
// redaction and credential-scrub buffers; the history store port; the release
// function of an owned lease; path and file-open checks; the Account 401 sink;
// another owner's read-only walk over its credentials. An entry
// `file:Container.field` registers one field and leaves the others counted.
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
  // How a Session's close gets its thread: Application starts it on a
  // reserved stack, and on a refused start answers whether to defer it to a
  // later lifecycle pass (it arms its own timer, never calling back).
  "task/runtime.zig:CloseThreads",
  // Only its leaves: the projection bytes a release gives back, and the files
  // of a message that Attachment discards. Schedule's release preparation and
  // the retirement outside Task are counted: the first commits Schedule's
  // store, the second syncs the history store, whose maintenance scrubs Task
  // (G4 `history_scrub`).
  "task/runtime.zig:ReleaseEffects.release_projection_bytes_fn",
  "task/runtime.zig:ReleaseEffects.discard_retry_attachment_fn",
  "task/runtime.zig:ReleaseEffects.discard_input_attachment_fn",
  "task/protocol.zig:CredentialSource",
  "task/execution.zig:Notifier",
  "task/execution.zig:RunTrace",
  "task/execution.zig:TextProjector",
  "task/approval_job.zig:Notifier",
  "task/recovery_job.zig:Notifier",
  "task/recovery_job.zig:Job",
  "task/persistence.zig:Capability",
  "task/persistence.zig:CredentialScrub",
  "task/persistence.zig:RestoreProjection",
  "task/state.zig:EventProjection",
  "task/state.zig:OwnedImageExecution",
  "task/state.zig:OwnedMediaJobExecution",
  "task/state.zig:OwnedFileDelivery",
  "task/state.zig:OwnedKnowledge",
  "task/state.zig:OwnedFileReaders",
  "task/view.zig:TextProjection",
  "task/view.zig:CatalogProjection",
  "task/view.zig:PendingUiProjection",
  "task/view.zig:FileOpen",
  "task/view.zig:FileReferencePaths",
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
  "ApprovalRequest",
  "CreateEntry",
  "CreateReport",
  // Sharing a Task's saved session (docs/product-architecture.md §4.10):
  // the id and directory Control creates the Task with, and the sessions a
  // crash may have kept from being made, which Application looks for.
  "SharedCreate",
  "newSharedSessionId",
  "UnmadeSession",
  "SharedSessionPresence",
  // The shared directory by its names, as Application says them: Task reads it
  // by the rule of MetaWork's own data.
  "SharedDirectory",
  "scrubPreservedHistory",
  "HandoffLink",
  "PreparedModelIntent",
  "ModelIntentError",
  "PreparedRun",
  "PreparedCompact",
  "PreparedUiResponse",
  "PreparedPermissionReview",
  // A first Run's title request and the worker's part of it, which
  // Control runs as an auxiliary call of its own (task/automatic_title.zig).
  "PreparedAutomaticTitle",
  "GeneratedAutomaticTitle",
  "generateAutomaticTitle",
  "PermissionReviewIdentity",
  "PermissionReviewEffects",
  "PermissionReviewOutcome",
  "TerminalSummary",
  "PlanDue",
  "RunInput",
  // The types and limits of what a message quotes, which command input names.
  "quote",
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
  "OwnedMediaJobExecution",
  "MediaJobNote",
  "MediaJobDue",
  // Control enumerates due jobs without consuming their retry turn; a Task
  // callback would introduce another borrowed reentry path (G4).
  "MediaJobCursor",
  "MediaCredentialGeneration",
  "MediaCredentials",
  "PendingInterruption",
  "OwnedFileReaders",
  "FileReaderPreparation",
  "OwnedFileDelivery",
  "OwnedKnowledge",
  // Control asks it whether a Session's profile is the next Run's.
  "sectionsKey",
  "MemoryPreparation",
  "MemoryProject",
  "MemoryUse",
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
  // What an output is, as the Task records it. Control's file check gives a
  // user-added output its kind with this type; the rule that judges a kind
  // from a file's content stays in Control alone (file_preview.outputKind).
  "OutputKind",
  "OutputRegistrationReference",
  "FileChangeDiffAdmission",
  "ProjectionAuthorityQuery",
  "ProjectionAuthority",
  "ProjectionEffects",
  "ProcessPage",
  "ProcessPageState",
  "FileChangeCursor",
  "FileChangesPage",
  "RestoreOrigin",
  "RecoveryWorkspaceTrust",
  "ProjectedText",
  "TextProjection",
  "DurableCommit",
  "CheckpointCommit",
  "CheckpointEffects",
  "OperationEffects",
  // The Office request (task/office_request.zig): the component's facts
  // Control gives by value.
  "OfficeComponent",
  "WorkspaceOrderEffect",
  "RunClock",
  "RunTrace",
  // A Session close's thread (Application binds it) and the close it runs.
  "CloseThreads",
  "CloseWork",
  "RunNotification",
  "RunNotificationKind",
  "RunNotifier",
  "EventDrainStatus",
  "EventEffects",
  "ReleaseEffects",
  "RestoreCapabilities",
  "ModelIntentAuthority",
  "LifecycleEffects",
  "Protocol",
  "PermissionProfile",
  // Why a Run's execution process went (#701): Control hands the cause the
  // execution link reported to the Runs that process held; the Task keeps
  // and publishes it.
  "ExecutionLoss",
  "ApprovalMode",
  "approval_capacity",
  "ApprovalExecutor",
  "ApprovalNotifier",
  "ApprovalFailureReason",
  "PermissionInteraction",
  "McpAuthority",
  "RunOutcome",
  "RunCause",
  "FileReferencePosition",
  "FileReferenceRange",
  "ProjectionError",
  "max_permission_presentation_bytes",
  "max_shared_path_bytes",
  "ProjectionText",
  "FileOpenKind",
  "FileOpen",
  // What a Workspace's root is, from its kind: Control says it with the
  // facts of the projection, and the opening rule Application answers takes
  // it with the file's name.
  "RootKind",
  "ToolProjection",
  "writeInput",
  "writeSendInputResult",
  "writeInputAcceptance",
  "ModelSelectionAvailability",
  // A shared conversation's events and actions, which Control sends to
  // `stepSharing` and carries out (control/shared_tasks.zig). Pure values.
  "sharing",
  // A change of the shared copy, which Control asks AgentCore for on a thread
  // of its own (task/shared_changes.zig), what followed from its answer, and
  // what a look at the copy says.
  "PreparedSharedChange",
  "SharedChangeSettled",
  "SharedTold",
  // The side that has the Session: what Control borrows to ask AgentCore
  // (control/shared_holder.zig).
  "holding",
  "history",
  "checkpoint_store",
  // The id that names what AgentCore keeps for a Session, and its check:
  // the cleaner deletes and keeps directories by it.
  "SessionId",
  "parseSessionId",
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
  office_python: "src/product/office_component.zig",
  inbox: "src/product/inbox.zig",
  knowledge: "src/product/knowledge.zig",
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

// G1: the Task Port registry, method name -> category.
function taskPort() {
  const source = readFileSync(
    join(root, "src/product/control/ownership.zig"),
    "utf8",
  );
  const start = source.indexOf("pub const task_port = [_]PortMethod{");
  assert.ok(start >= 0, "task_port registry not found");
  const block = source.slice(start, source.indexOf("};", start));
  return new Map(
    [...block.matchAll(/\.name = "(\w+)", \.category = \.(\w+)/g)].map((m) => [
      m[1],
      m[2],
    ]),
  );
}

let controlReport;
function controlGuard() {
  controlReport ??= guard(
    "control",
    controlScope(
      "src/product/control/runtime.zig",
      "task_runtime",
      CONTROL_AGGREGATES,
    ),
    zigTree("src/product/control"),
  );
  return controlReport;
}

function markedLines(file, kind) {
  return readFileSync(join(root, file), "utf8")
    .split("\n")
    .flatMap((line, index) =>
      line.trim() === `// guard: ${kind}` ? [index + 1] : [],
    );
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
  const { violations } = guard(
    "functions",
    { capabilities: "RunNotifier,callbacks.zig:Release.release_bytes_fn" },
    [file],
  );
  assert.deepEqual(
    reportedLines(violations, file),
    expectedLines(file, "G3"),
    describe(violations),
  );
});

// G3 for Schedule (S10): what Schedule's own transitions may call into
// Product Control. Each is a leaf capability (the store's commit, the timer,
// a notifier, a redaction buffer, a projection writer), the one Account
// sample a call takes, or a Task callback that only answers or registers.
// None opens a Task or starts a Run inside Schedule's transaction: the
// launch is Control's, once the trigger has returned. TaskEffects is
// registered by field, so a new callback is counted until review adds it.
const SCHEDULE_CAPABILITIES = [
  "schedule/runtime.zig:Persistence",
  "schedule/runtime.zig:Timer",
  "schedule/runtime.zig:Notifier",
  "schedule/runtime.zig:Redaction",
  "schedule/runtime.zig:ExecutionBinding",
  "schedule/runtime.zig:TaskEffects.has_active_fn",
  "schedule/runtime.zig:TaskEffects.preflight_fn",
  "schedule/runtime.zig:TaskEffects.observe_fn",
  "schedule/runtime.zig:TaskEffects.unattended_run_fn",
  "schedule/runtime.zig:TaskEffects.awaiting_approval_fn",
  "schedule/runtime.zig:TaskEffects.waiting_on_user_fn",
  "schedule/runtime.zig:TaskEffects.successor_due_fn",
  "schedule/view.zig:TextProjection",
  "schedule/view.zig:AdmissionProjection",
  "schedule/view.zig:TaskFactsProjection",
];

test("Schedule declares function types only in registered capabilities (G3, S10)", () => {
  const { violations } = guard(
    "functions",
    { capabilities: SCHEDULE_CAPABILITIES.join(",") },
    zigTree("src/product/schedule"),
  );
  assert.deepEqual(violations, [], describe(violations));
});

// G3: the function types Task still declares outside its registered
// capabilities, by file and place, with how many. Leaf answers and
// validators only read or check a value and reach no transaction of
// Control's; the write callbacks reach Control's history writer and
// credential set, and stay until those writes become needs.
const TASK_CALLBACKS = {
  // The job body Task hands the executor.
  "src/product/task/runtime.zig parameter or local of ExecutorPort.enqueue": 2,
  // The projection's authority query and its output path validator.
  "src/product/task/runtime.zig function type in ProjectionEffects": 2,
  "src/product/task/view.zig parameter or local of (file).writeFileChange": 1,
  "src/product/task/view.zig parameter or local of (file).writeFileChanges": 1,
  "src/product/task/view.zig parameter or local of (file).writeRun": 1,
  // A Session's process number, for the Run's log.
  "src/product/task/runtime.zig function type in Runtime": 1,
  "src/product/task/run_logging.zig parameter or local of (file).finished": 1,
  // Whether Schedule owns a Run's terminal; redaction of published data.
  "src/product/task/runtime.zig parameter or local of Runtime.notifyRunAttention": 1,
  "src/product/task/runtime.zig parameter or local of Runtime.scrubPublishedTerminalData": 1,
  "src/product/task/runtime.zig parameter or local of Runtime.visitExecutionCredentials": 1,
  "src/product/task/runtime.zig parameter or local of Runtime.redactWithExecutionCredentialsNoFail": 1,
  // Write callbacks: the reviewer's answer committed by the history writer,
  // the credential release outside Task, the checkpoint commit and delete,
  // and a terminal output failure's publication and event invalidation.
  "src/product/task/permission.zig function type in PermissionReviewEffects": 1,
  "src/product/task/runtime.zig function type in ReleaseEffects": 2,
  "src/product/task/runtime.zig function type in CheckpointEffects": 2,
  "src/product/task/runtime.zig function type in TerminalOutputEffects": 2,
};

function assertListed(violations, listed) {
  const found = {};
  for (const v of violations) {
    const key = `${v.file} ${v.detail}`;
    found[key] = (found[key] ?? 0) + 1;
  }
  assert.deepEqual(found, listed, describe(violations));
}

test("Task declares function types only in registered capabilities and listed callbacks (G3)", () => {
  const { violations } = guard(
    "functions",
    { capabilities: TASK_CAPABILITIES.join(",") },
    zigTree("src/product/task"),
  );
  assertListed(violations, TASK_CALLBACKS);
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

test("Control's reads of other owners' fields do not grow (G5)", () => {
  const runtime = "src/product/control/runtime.zig";
  const { reads } = controlGuard();
  assertRatchet("controlInternalReads", reads.length, describe(reads));
  // The bypass the old name-based guard missed (CR:8853 at 9ec33f29): Control
  // compared an installed binding's protocol. PR 3 took the binding's fields
  // out of Task's model facts; the G5 fixture above still proves such a read
  // is caught however it is written.
  assert.ok(
    !reads.some(
      (read) =>
        read.file === runtime &&
        read.detail.startsWith("reads .protocol nested"),
    ),
    describe(reads),
  );
});

test("every Task method Control calls is registered in the Task Port by category (G1)", () => {
  const { taskCalls } = controlGuard();
  const port = taskPort();
  const called = Object.keys(taskCalls);
  assert.deepEqual(
    called.filter((name) => !port.has(name)).sort(),
    [],
    "register each new Task method Control calls in task_port, with its category",
  );
  assert.deepEqual(
    [...port.keys()].filter((name) => !called.includes(name)).sort(),
    [],
    "remove the methods Control no longer calls from task_port",
  );
  for (const [name, category] of port) {
    assert.ok(
      ["command", "query", "protocol", "other"].includes(category),
      `unknown Port category ${category} of ${name}`,
    );
  }
});

test("G1 rejects a protocol method called outside the driver", () => {
  const directory = `${fixtures}/control`;
  const file = `${directory}/runtime.zig`;
  const { taskCallSites } = guard(
    "control",
    controlScope(file, "task_runtime", {
      mcp: `${directory}/mcp.zig`,
      task_runtime: `${directory}/task.zig`,
    }),
    [file],
  );
  // Registered as protocol, `sendInput` is called from a command here.
  const port = new Map([
    ["sendInput", "protocol"],
    ["modelFacts", "query"],
    ["setApprovalMode", "command"],
  ]);
  const outside = protocolCallsOutsideDriver(
    taskCallSites,
    port,
    `${directory}/driver.zig`,
    {},
  );
  assert.deepEqual(
    [...new Set(outside.map((site) => site.detail))],
    ["sendInput"],
  );
  assert.deepEqual(
    protocolCallsOutsideDriver(taskCallSites, port, `${directory}/driver.zig`, {
      sendInput: [file],
    }),
    [],
  );
});

test("only the Task driver calls Task's protocol (G1)", () => {
  const { taskCallSites } = controlGuard();
  const outside = protocolCallsOutsideDriver(
    taskCallSites,
    taskPort(),
    PROTOCOL_CALLERS,
    PROTOCOL_EXCEPTIONS,
  );
  assert.deepEqual(outside, [], describe(outside));
  // The guard sees the driver's own calls, or it proves nothing.
  assert.ok(
    taskCallSites.some(
      (site) => site.file === PROTOCOL_CALLERS && site.detail === "settle",
    ),
  );
});

test("G1 rejects a Task-internal import however it is named", () => {
  const file = `${fixtures}/boundary/imports.zig`;
  const { violations } = guard(
    "imports",
    {
      modules: TASK_INTERNAL_MODULES.join(","),
      directories: "src/product/task",
    },
    [file],
  );
  assert.deepEqual(
    reportedLines(violations, file),
    expectedLines(file, "G1"),
    describe(violations),
  );
});

test("Control imports Task only through its facade (G1)", () => {
  const { violations } = guard(
    "imports",
    {
      modules: TASK_INTERNAL_MODULES.join(","),
      directories: "src/product/task",
    },
    zigTree("src/product/control"),
  );
  assert.deepEqual(violations, [], describe(violations));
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
    "admit -> syncLifecycle",
    "executeRestore -> refreshAfterRestore -> settle -> syncLifecycle",
    "executeThroughAlias -> syncLifecycle",
    "executeThroughAnytype -> relay -> stop",
    "executeThroughContext -> drive",
    "executeThroughField -> drive",
    "executeThroughLocalType -> run -> sendInput",
    "executeThroughValue lends syncLifecycle",
    "lentUnmarked -> sendInput",
    "scheduleLaunch -> sendInput",
  ]);
});

test("G4 reports every path from the execution table to a Task method that changes Task", () => {
  const directory = `${fixtures}/reach`;
  const file = `${directory}/runtime.zig`;
  const { violations } = guard(
    "reach",
    {
      ...controlScope(file, "task_runtime", {
        task_runtime: `${directory}/task.zig`,
      }),
      "task-runtime": `${directory}/task.zig`,
    },
    [file],
  );
  assert.deepEqual(
    reportedLines(violations, file),
    expectedLines(file, "G4"),
    describe(violations),
  );
  assert.deepEqual(violations.map((v) => v.detail).sort(), [
    "executeMutation -> task.scrub",
    "executeThroughAlias -> task.scrub",
    "executeThroughHelper -> prepare -> registerCredential -> task.scrub",
    "retire -> task.renew",
    "scheduleObservation -> task.renew",
    "syncStore -> task.scrubRetained",
  ]);
});

test("the execution table and owner callbacks reach no reentry root and change Task only through registered exceptions (G4)", () => {
  const { violations, lent } = guard(
    "reach",
    {
      ...controlScope(
        "src/product/control/runtime.zig",
        "task_runtime",
        CONTROL_AGGREGATES,
      ),
      "task-runtime": "src/product/task/runtime.zig",
    },
    zigTree("src/product/control"),
  );
  const hops = (v) => v.detail.split(" -> ");
  const marked = Object.fromEntries(
    lent
      .map((v) => v.detail.split(" "))
      .filter(([kind]) => kind === "entry-port" || kind === "control-internal")
      .map(([kind, name]) => [name, kind]),
  );
  assert.deepEqual(
    marked,
    NOT_LENT,
    "a function lent as a value is a G4 root unless NOT_LENT names it",
  );
  const reentry = violations.filter((v) => !hops(v).at(-1).startsWith("task."));
  assert.deepEqual(reentry, [], describe(reentry));
  const unregistered = violations.filter(
    (v) => !hops(v).some((hop) => Object.hasOwn(G4_EXCEPTIONS, hop)),
  );
  assert.deepEqual(unregistered, [], describe(unregistered));
  // Every exception is still used, or it is removed from the list.
  for (const name of Object.keys(G4_EXCEPTIONS)) {
    assert.ok(
      violations.some((v) => hops(v).includes(name)),
      `G4_EXCEPTIONS.${name} no longer excuses a path; remove it`,
    );
  }
});

test("G4 rejects Control stored in the execution table's state", () => {
  const directory = `${fixtures}/boundary`;
  const file = `${directory}/control.zig`;
  const { violations } = guard(
    "handle",
    {
      field: "opaque_control",
      allowed: `${directory}/handle.zig`,
      ...controlScope(file, "task_runtime", {
        task_runtime: `${fixtures}/reach/task.zig`,
      }),
      holders: "RunSlot,ExecContext",
    },
    [file],
  );
  assert.deepEqual(
    reportedLines(violations, file),
    expectedLines(file, "G4"),
    describe(violations),
  );
});

test("G4 rejects a read of the execution table's handle outside its forwarders", () => {
  const directory = `${fixtures}/boundary`;
  const file = `${directory}/driver.zig`;
  const { violations } = guard(
    "handle",
    { field: "opaque_control", allowed: `${directory}/handle.zig` },
    [`${directory}/handle.zig`, file],
  );
  assert.deepEqual(
    reportedLines(violations, file),
    expectedLines(file, "G4"),
    describe(violations),
  );
  assert.deepEqual(reportedLines(violations, `${directory}/handle.zig`), []);
});

test("only the forwarders turn the execution table's handle into Control (G4)", () => {
  const { violations } = guard(
    "handle",
    {
      field: "opaque_control",
      allowed: "src/product/control/exec_resources.zig",
      ...controlScope(
        "src/product/control/runtime.zig",
        "task_runtime",
        CONTROL_AGGREGATES,
      ),
      holders: "RunSlot,ExecContext",
    },
    zigTree("src/product/control"),
  );
  assert.deepEqual(violations, [], describe(violations));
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

test("Task's dispositions decide every case explicitly (G7)", () => {
  const policy = "src/product/task/policy.zig";
  const { violations } = guard("dispositions", {}, zigTree("src/product/task"));
  assert.deepEqual(violations, [], describe(violations));
  // The guard reads what is marked: the refusal reason, the disposition
  // table and the wake table must stay marked.
  assert.equal(markedLines(policy, "disposition").length, 3);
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

test("Control's thin command entries stay thin (G8)", () => {
  const runtime = "src/product/control/runtime.zig";
  const { violations } = guard(
    "commands",
    controlScope(runtime, "task_runtime", CONTROL_AGGREGATES),
    zigTree("src/product/control"),
  );
  assert.deepEqual(violations, [], describe(violations));
  const source = readFileSync(join(root, runtime), "utf8").split("\n");
  const marked = markedLines(runtime, "command").map((line) => {
    const declaration = source
      .slice(line)
      .find((text) => /\bfn \w+\(/.test(text));
    return /\bfn (\w+)\(/.exec(declaration)[1];
  });
  assert.deepEqual(marked.sort(), [...THIN_COMMANDS].sort());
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
