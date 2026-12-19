import assert from "node:assert/strict";
import test from "node:test";

import {
  attentionStatus,
  createFeedbackState,
  initialFeedbackContext,
  localFeedbackApplicable,
  quietStatus,
  resetFeedback,
} from "../frontend/src/stores/feedback-state.ts";
import { feedbackStore } from "../frontend/src/stores/feedback.ts";
import {
  feedbackSource,
  feedbackWriter,
} from "../frontend/src/stores/feedback-writer.ts";
import { snapshotWriter } from "../frontend/src/stores/snapshot-writer.ts";

const task = { scope: "task", taskId: "task-1" };
const inView = {
  taskId: "task-1",
  scope: "draft-1",
  route: "workbench",
  settingsOpen: false,
  settingsSection: null,
  signInBanner: false,
};

test.afterEach(() => {
  feedbackWriter.clear();
  feedbackWriter.setContext(initialFeedbackContext);
  snapshotWriter.clear();
});

test("the feedback store is the writer's state, read through feedbackStore", () => {
  assert.equal(feedbackStore.get, feedbackSource.get);
  assert.deepEqual(feedbackStore.get(), createFeedbackState());
  const seen = [];
  const stop = feedbackStore.subscribe(() => seen.push(feedbackStore.get()));
  feedbackWriter.update(resetFeedback);
  // A transition that changes nothing notifies nobody.
  feedbackWriter.update((state) => state);
  stop();
  feedbackWriter.update(resetFeedback);
  assert.equal(seen.length, 1);
  assert.equal(seen[0].epoch, 1);
  assert.equal(feedbackStore.get().epoch, 2);
  feedbackWriter.clear();
  assert.deepEqual(feedbackStore.get(), createFeedbackState());
});

test("begin shows the operation pending; settle shows its result, announced in view", () => {
  feedbackWriter.setContext(inView);
  const token = feedbackWriter.begin("task-archive:task-1", task);
  assert.deepEqual(feedbackStore.get().entries["task-archive:task-1"], {
    ...quietStatus("feedback.pending", task),
    local: true,
    key: "task-archive:task-1",
    lifecycle: "result",
    cycle: 1,
    dismissed: false,
  });
  feedbackWriter.settle(
    token,
    attentionStatus("task.project_change_failed", task),
  );
  const state = feedbackStore.get();
  assert.equal(
    state.entries["task-archive:task-1"].id,
    "task.project_change_failed",
  );
  assert.equal(state.entries["task-archive:task-1"].local, true);
  assert.equal(state.announcement.status.id, "task.project_change_failed");

  // Out of view (another Task), the result is kept but not announced.
  feedbackWriter.setContext({ ...inView, taskId: "task-2" });
  const next = feedbackWriter.begin("task-archive:task-1", task);
  feedbackWriter.settle(
    next,
    attentionStatus("task.project_change_failed", task),
  );
  assert.equal(
    feedbackStore.get().announcement.sequence,
    state.announcement.sequence,
  );
  // A settle after the source began again, or after a reset, is ignored.
  feedbackWriter.settle(token, null);
  assert.equal(
    feedbackStore.get().entries["task-archive:task-1"].cycle,
    feedbackStore.get().sequence - 1,
  );
  const stale = feedbackWriter.begin("task-pin:task-1", task);
  feedbackWriter.update(resetFeedback);
  feedbackWriter.settle(stale, attentionStatus("task.pin_failed", task));
  assert.equal(feedbackStore.get().entries["task-pin:task-1"], undefined);
});

test("settle shows a diagnostic only while the snapshot's security epoch is the one given", () => {
  const failed = attentionStatus("task.project_change_failed", task, {
    diagnostic: "HostRejected",
  });
  snapshotWriter.accept({ securityEpoch: "4" });
  const kept = feedbackWriter.begin("a", task);
  feedbackWriter.settle(kept, failed, "4");
  assert.equal(feedbackStore.get().entries.a.diagnostic, "HostRejected");
  const dropped = feedbackWriter.begin("b", task);
  feedbackWriter.settle(dropped, failed, "3");
  assert.equal(feedbackStore.get().entries.b.diagnostic, undefined);
  const unnamed = feedbackWriter.begin("c", task);
  feedbackWriter.settle(unnamed, failed);
  assert.equal(feedbackStore.get().entries.c.diagnostic, undefined);
  snapshotWriter.clear();
  const cleared = feedbackWriter.begin("d", task);
  feedbackWriter.settle(cleared, failed, "4");
  assert.equal(feedbackStore.get().entries.d.diagnostic, undefined);
});

test("observeLocal records a local result, announced only in view", () => {
  feedbackWriter.setContext({ ...inView, settingsOpen: true });
  feedbackWriter.observeLocal(
    "permission:task-1",
    attentionStatus("permission.change.not_confirmed", task),
  );
  assert.equal(feedbackStore.get().entries["permission:task-1"].local, true);
  assert.equal(feedbackStore.get().announcement, null);
  feedbackWriter.setContext(inView);
  feedbackWriter.observeLocal(
    "permission:task-2",
    attentionStatus("permission.change.not_confirmed", task),
  );
  assert.equal(
    feedbackStore.get().announcement.status.id,
    "permission.change.not_confirmed",
  );
  feedbackWriter.observeLocal("permission:task-1", null);
  assert.equal(feedbackStore.get().entries["permission:task-1"], undefined);
});

test("a local result is in view on the workbench, for its Task or draft, and the account's where it speaks", () => {
  const workspace = { scope: "workspace", workspaceId: "w" };
  const cases = [
    [inView, "x", task, true],
    [{ ...inView, taskId: "task-2" }, "x", task, false],
    [{ ...inView, route: "mcp" }, "x", task, false],
    [{ ...inView, settingsOpen: true }, "x", task, false],
    [inView, "workspace:selection:draft-1", workspace, true],
    [inView, "workspace:selection:draft-2", workspace, false],
    [inView, "models:catalog", { scope: "execution" }, true],
    // The account's results are in view in Account settings, and where
    // the sign-in notice speaks for the account.
    [inView, "account:logout", { scope: "account" }, false],
    [
      { ...inView, settingsOpen: true, settingsSection: "account" },
      "account:logout",
      { scope: "account" },
      true,
    ],
    [
      { ...inView, settingsOpen: true, settingsSection: "models" },
      "account:logout",
      { scope: "account" },
      false,
    ],
    [
      { ...inView, signInBanner: true },
      "account:logout",
      { scope: "account" },
      true,
    ],
    [
      { ...inView, signInBanner: true, route: "mcp" },
      "account:logout",
      { scope: "account" },
      false,
    ],
    [inView, "connection", { scope: "connection" }, false],
  ];
  for (const [context, source, audience, expected] of cases)
    assert.equal(
      localFeedbackApplicable(context, source, audience),
      expected,
      JSON.stringify([context, source, audience]),
    );
});
