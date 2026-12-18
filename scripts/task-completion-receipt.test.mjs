import assert from "node:assert/strict";
import test from "node:test";

import {
  completionAcknowledgementCandidate,
  completionReminderSuppressionTaskId,
} from "../frontend/src/features/tasks/completion-receipt.ts";
import { documentHasAttention } from "../frontend/src/app/document-attention.ts";

const task = { id: "3", unreadCompletionRunId: "7" };
const visible = {
  task,
  workbenchRoute: true,
  settingsOpen: false,
  searchOpen: false,
  modalOpen: false,
  taskStageExposed: true,
  documentAttention: true,
  bridgeAvailable: true,
};

test("completion acknowledgement requires the genuine foreground Task stage", () => {
  assert.deepEqual(completionAcknowledgementCandidate(visible), {
    taskId: "3",
    runId: "7",
    key: "3:7",
  });

  for (const override of [
    { task: null },
    { task: { ...task, unreadCompletionRunId: null } },
    { workbenchRoute: false },
    { settingsOpen: true },
    { searchOpen: true },
    { modalOpen: true },
    { taskStageExposed: false },
    { documentAttention: false },
    { bridgeAvailable: false },
  ])
    assert.equal(
      completionAcknowledgementCandidate({ ...visible, ...override }),
      null,
    );
});

test("document attention requires both visibility and window focus", () => {
  assert.equal(
    documentHasAttention({ visibilityState: "visible", hasFocus: () => true }),
    true,
  );
  assert.equal(
    documentHasAttention({ visibilityState: "hidden", hasFocus: () => true }),
    false,
  );
  assert.equal(
    documentHasAttention({ visibilityState: "visible", hasFocus: () => false }),
    false,
  );
});

test("a failed acknowledgement immediately restores the canonical reminder", () => {
  const acknowledgement = completionAcknowledgementCandidate(visible);
  assert.equal(completionReminderSuppressionTaskId(acknowledgement, null), "3");
  assert.equal(
    completionReminderSuppressionTaskId(acknowledgement, "3:7"),
    null,
  );
});

// That a stale answer changes nothing, and that the new task's draft
// acknowledges no Task behind it, are navigation-host's behaviour tests
// "an answer for an earlier completion leaves the later one's reminder
// hidden" and "a completion is not marked while Settings or search covers
// it, or the new task's draft shows" (the receipt is features/tasks/hooks/completion-receipt.ts).
