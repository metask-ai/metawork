import test, { after } from "node:test";
import assert from "node:assert/strict";
import { createServer } from "vite";
import { createServer as createHttpServer } from "node:http";

const server = await createServer({
  server: { middlewareMode: true, hmr: { server: createHttpServer() } },
  appType: "custom",
});
after(() => server.close());
const { BridgeClient } = await server.ssrLoadModule("/src/demo/client.ts");
const { demo, snapshot } = await server.ssrLoadModule("/src/demo/state.ts");
const { initialViewScope } = await server.ssrLoadModule(
  "/src/bridge/contracts.ts",
);
const client = new BridgeClient();
await client.connect();

test("main UI receives stable scoped runs, paged tools and current outputs", async () => {
  const scope = { ...initialViewScope, taskId: "1" };
  const first = snapshot(scope);
  const second = snapshot(scope);
  assert.equal(
    first.taskPage.runManifest[0].contentVersion,
    second.taskPage.runManifest[0].contentVersion,
  );
  assert.equal(first.taskPage.task.runs[0].toolLog.count, "1");
  assert.equal(
    first.taskPage.task.conversationOutputs[0].displayPath,
    "产品设计计划.md",
  );
  const page = await client.readRunTools("1", "1", "0");
  assert.equal(page.tools.length, 1);
  assert.equal(page.revision, first.taskPage.task.runs[0].toolLog.revision);
  assert.equal((await client.readRunTools("1", "1", "1")).tools.length, 0);
});

test("all file target kinds preview the same synthetic report and reject absent files", async () => {
  for (const target of [
    { kind: "reference", taskId: "1", runId: "1", fileReferenceId: "2" },
    {
      kind: "output",
      taskId: "1",
      runId: "1",
      outputId: "01010101010101010101010101010101",
    },
    {
      kind: "workspace",
      taskId: "1",
      workspaceId: "1",
      workspaceEpoch: "1",
      path: "产品设计计划.md",
    },
  ]) {
    const result = await client.previewFile(target);
    assert.equal(result.state, "ready");
    assert.match(result.content, /^# 产品设计计划/);
    assert.equal((await client.describeFile(target)).state, "ready");
  }
  assert.equal(
    (
      await client.previewFile({
        kind: "workspace",
        taskId: "missing",
        workspaceId: "1",
        workspaceEpoch: "1",
        path: "产品设计计划.md",
      })
    ).state,
    "missing",
  );
  assert.equal(
    (await client.listWorkspaceDirectory("1", "2", "1", "")).state,
    "missing",
  );
});

test("search uses the main query/page contract", () => {
  const results = snapshot({
    ...initialViewScope,
    search: true,
    searchQuery: "128,400",
  }).searchIndex;
  assert.equal(results.results.length, 1);
  assert.equal(results.results[0].taskId, "3");
  assert.equal(results.nextCursor, null);
});

test("simulated inbox reads and deduplicated replies pass the released decoders", async () => {
  const binding = demo.inbox.binding;
  const before = await client.readInboxConversation(binding, "2", {
    kind: "latest",
  });
  assert.equal(before.state, "ready");
  assert.match(before.messages[0].text, /不会发给真实成员/);
  const first = await client.sendInboxMessage(
    binding,
    "2",
    "检查新界面",
    "same-request",
  );
  const duplicate = await client.sendInboxMessage(
    binding,
    "2",
    "检查新界面",
    "same-request",
  );
  assert.equal(first.state, "sent");
  assert.equal(first.message.id, duplicate.message.id);
  const after = await client.readInboxConversation(binding, "2", {
    kind: "latest",
  });
  assert.equal(after.messages.length, before.messages.length + 1);
  await client.markInboxRead(binding, "2", after.messages.at(-1).id);
  assert.equal(
    demo.inbox.conversations.find((person) => person.peerId === "2").unread,
    "0",
  );
});

test("global instructions remain synthetic and protect a newer in-memory edit", async () => {
  const before = await client.readGlobalInstructions();
  assert.equal(before.path, "/Demo/AGENTS.md");
  const saved = await client.saveGlobalInstructions(
    before.revision,
    "Keep replies concise.",
  );
  assert.equal(saved.outcome, "saved");
  assert.equal(
    (await client.saveGlobalInstructions(before.revision, "stale")).outcome,
    "conflict",
  );
  assert.equal(
    (await client.readGlobalInstructions()).text,
    "Keep replies concise.",
  );
});

test("new-task model selection is valid and a synthetic run can be stopped", async () => {
  const { newTaskModelSelectionState } = await server.ssrLoadModule(
    "/src/app/new-task-model-selection.ts",
  );
  const selection = newTaskModelSelectionState(demo.models, null);
  assert.equal(selection.valid, true);
  const created = await client.createTask(
    { kind: "manual", workspaceId: "1", expectedWorkspaceEpoch: "1" },
    selection.intent,
    null,
    null,
    "auto_review",
    "1",
  );
  assert.equal(created.accepted, true);
  const result = await client.sendInput("new-run", created.taskId, {
    kind: "text",
    text: "测试停止",
  });
  assert.equal(result.outcome, "accepted");
  await client.stopTask(created.taskId);
  const task = snapshot({ ...initialViewScope, taskId: created.taskId })
    .taskPage.task;
  assert.equal(task.runs.at(-1).terminal.outcome, "stopped");
  assert.equal(task.currentRunPhase, null);
  assert.equal(task.projectId, "1");
});

test("one-off schedules retain the selected model and date without a background timer", async () => {
  const atUnixSeconds = String(Math.floor(Date.now() / 1000) + 3600);
  const result = await client.createScheduledTask({
    title: "演示一次性计划",
    modelSelection: {
      targetModelRef: demo.models.defaultSelection,
      expectedSourceGeneration: "1",
      expectedCatalogGeneration: "4",
    },
    permissionProfile: "approval_required",
    input: { kind: "text", text: "整理行动项" },
    recurrence: { kind: "once", atUnixSeconds },
  });
  assert.equal(result.accepted, true);
  const schedule = demo.scheduledTasks.find(
    (schedule) => schedule.id === result.scheduledTaskId,
  );
  assert.deepEqual(schedule.binding.modelRef, demo.models.defaultSelection);
  assert.equal(schedule.nextRunAtUnixSeconds, atUnixSeconds);
});
