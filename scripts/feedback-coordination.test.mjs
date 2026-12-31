import assert from "node:assert/strict";
import test from "node:test";
import {
  attentionStatus,
  beginFeedback,
  createFeedbackState,
  clearSecurityFeedback,
  dismissFeedback,
  feedbackTokenCurrent,
  observeFeedback,
  quietStatus,
  resetFeedback,
  settleFeedback,
} from "../frontend/src/stores/feedback-state.ts";

const catalog = attentionStatus("model_setup.catalog_failed", {
  scope: "execution",
});
const connection = attentionStatus("connection.notice.sync_failed", {
  scope: "connection",
});

test("another source's success leaves a result in place", () => {
  const status = attentionStatus("workspace.selection_failed", {
    scope: "workspace",
    workspaceId: null,
  });
  let state = observeFeedback(
    createFeedbackState(),
    "workspace:selection:draft1",
    "result",
    status,
  );
  state = observeFeedback(state, "models:catalog", "result", catalog);
  state = observeFeedback(state, "connection", "condition", null);
  assert.deepEqual(Object.keys(state.entries).sort(), [
    "models:catalog",
    "workspace:selection:draft1",
  ]);
  assert.equal(state.entries["workspace:selection:draft1"].id, status.id);
});

test("independent Task operation results coexist and one success cannot retire the other", () => {
  const audience = { scope: "task", taskId: "t1" };
  const first = beginFeedback(
    createFeedbackState(),
    "compact:t1",
    quietStatus("feedback.pending", audience),
  );
  let state = settleFeedback(
    first.state,
    first.token,
    attentionStatus("compact.start_failed", audience),
  );
  const second = beginFeedback(
    state,
    "task-model:t1",
    quietStatus("feedback.pending", audience),
  );
  state = settleFeedback(second.state, second.token, null);
  assert.equal(state.entries["compact:t1"].id, "compact.start_failed");
  assert.equal(state.entries["task-model:t1"], undefined);
});

test("connection recovery retires only its condition, not an independent result", () => {
  let state = observeFeedback(
    createFeedbackState(),
    "models:catalog",
    "result",
    catalog,
  );
  state = observeFeedback(state, "connection", "condition", connection);
  assert.deepEqual(Object.keys(state.entries).sort(), [
    "connection",
    "models:catalog",
  ]);
  state = observeFeedback(state, "connection", "condition", null);
  assert.deepEqual(Object.keys(state.entries), ["models:catalog"]);
});

test("repeated snapshots preserve dismissal and do not announce again", () => {
  let state = observeFeedback(
    createFeedbackState(),
    "models:catalog",
    "result",
    catalog,
  );
  const announcement = state.announcement;
  state = dismissFeedback(
    state,
    "models:catalog",
    state.entries["models:catalog"].cycle,
  );
  const repeated = observeFeedback(state, "models:catalog", "result", {
    ...catalog,
  });
  assert.equal(repeated, state);
  assert.equal(repeated.announcement, announcement);
  assert.equal(repeated.entries["models:catalog"].dismissed, true);
});

test("a new accepted display cycle shows the same error even when the clearing snapshot was coalesced", () => {
  let state = observeFeedback(
    createFeedbackState(),
    "models:catalog",
    "result",
    catalog,
  );
  state = dismissFeedback(
    state,
    "models:catalog",
    state.entries["models:catalog"].cycle,
  );
  const oldAnnouncement = state.announcement.sequence;
  const next = beginFeedback(
    state,
    "models:catalog",
    quietStatus("feedback.pending", { scope: "execution" }),
  );
  state = settleFeedback(next.state, next.token, catalog);
  assert.equal(state.entries["models:catalog"].dismissed, false);
  assert.ok(state.announcement.sequence > oldAnnouncement);
  assert.equal(
    observeFeedback(state, "models:catalog", "result", catalog),
    state,
  );
});

test("late results and old dismiss actions cannot replace a newer display cycle", () => {
  const first = beginFeedback(createFeedbackState(), "models:catalog", catalog);
  const second = beginFeedback(first.state, "models:catalog", catalog);
  assert.equal(feedbackTokenCurrent(second.state, first.token), false);
  assert.equal(
    settleFeedback(second.state, first.token, connection),
    second.state,
  );
  assert.equal(
    dismissFeedback(second.state, "models:catalog", first.token.cycle),
    second.state,
  );
  assert.equal(feedbackTokenCurrent(second.state, second.token), true);
});

test("security/generation reset invalidates requests even if cycle numbers repeat", () => {
  const old = beginFeedback(createFeedbackState(), "models:catalog", catalog);
  const next = beginFeedback(
    resetFeedback(old.state),
    "models:catalog",
    catalog,
  );
  assert.equal(settleFeedback(next.state, old.token, connection), next.state);
  assert.equal(next.state.announcement, null);
  assert.equal(next.state.entries["models:catalog"].dismissed, false);
});

test("restored results are readable without announcing a new error", () => {
  const state = observeFeedback(
    createFeedbackState(),
    "models:catalog",
    "result",
    catalog,
    false,
  );
  assert.equal(state.announcement, null);
  assert.equal(state.entries["models:catalog"].dismissed, false);
});

test("retiring one source cannot remove an independent result on the same object", () => {
  let state = observeFeedback(
    createFeedbackState(),
    "models:catalog",
    "result",
    catalog,
  );
  state = observeFeedback(
    state,
    "model-effort:fixture",
    "result",
    attentionStatus("model_picker.effort_not_saved", { scope: "execution" }),
  );
  state = observeFeedback(state, "model-effort:fixture", "result", null);
  assert.deepEqual(Object.keys(state.entries), ["models:catalog"]);
});

test("security cleaning preserves non-Account tokens, cycles and dismissal but clears all diagnostic copies", () => {
  let state = observeFeedback(
    createFeedbackState(),
    "account:recharge:settings",
    "result",
    {
      ...attentionStatus("account.recharge_open_failed", { scope: "account" }),
      diagnostic: "old account diagnostic",
    },
  );
  const started = beginFeedback(state, "compact:t1", {
    ...attentionStatus("run.compact_failed", { scope: "task", taskId: "t1" }),
    diagnostic: "old diagnostic",
  });
  state = settleFeedback(started.state, started.token, {
    ...attentionStatus("run.compact_failed", { scope: "task", taskId: "t1" }),
    diagnostic: "old diagnostic",
  });
  state = dismissFeedback(state, started.token.key, started.token.cycle);
  state = clearSecurityFeedback(state);
  assert.equal(state.epoch, started.token.epoch);
  assert.equal(feedbackTokenCurrent(state, started.token), true);
  assert.equal(state.entries["compact:t1"].dismissed, true);
  assert.equal(state.entries["compact:t1"].diagnostic, undefined);
  assert.equal(state.entries["account:recharge:settings"], undefined);
  assert.equal(state.announcement, null);
  state = settleFeedback(
    state,
    started.token,
    attentionStatus("feedback.unconfirmed", { scope: "task", taskId: "t1" }),
  );
  assert.equal(state.entries["compact:t1"].id, "feedback.unconfirmed");
});
