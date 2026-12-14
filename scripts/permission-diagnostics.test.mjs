import assert from "node:assert/strict";
import test from "node:test";

import { diagnoseRepeatedPermission } from "../frontend/src/features/approvals/permission-diagnostics.ts";

const pending = {
  requestId: "2",
  runId: "1",
  order: "2",
  redacted: false,
  kind: "permission",
  toolNamespace: "builtin",
  tool: "Bash",
  toolBinding: "bash-binding",
  presentation: null,
  args: "redacted at the diagnostic boundary",
  availableChoices: ["deny_once", "allow_once", "allow_session"],
  policyGeneration: "7",
  canonicalArgumentsDigest: "digest-a",
  candidate: { ruleId: "rule-a", scope: "exact_arguments" },
  unattendedDeadlineUnixMs: null,
};

function record(state = "allowed_always", overrides = {}) {
  return {
    requestId: "1",
    runId: "1",
    order: "1",
    kind: "permission",
    state,
    agentRequestId: "agent-1",
    permission: {
      requestId: "agent-1",
      matchedRuleId: "rule-a",
      toolNamespace: "builtin",
      toolName: "Bash",
      toolBinding: "bash-binding",
      canonicalArgumentsDigest: "digest-a",
      decision: "allow",
      source: "callback",
      policyGeneration: "7",
      usedSessionRule: false,
      callbackOutcome: "answered",
      ...overrides,
    },
    detail: "",
    itemCount: 0,
    detailTruncated: false,
    redacted: false,
  };
}

function task(previous = record()) {
  return { uiHistory: [previous] };
}

test("a repeat is explained by the earlier answer when it was once only", () => {
  assert.equal(
    diagnoseRepeatedPermission(task(record("allowed_once")), pending)?.reason,
    "allowed_once",
  );
  assert.equal(
    diagnoseRepeatedPermission(task(record("denied")), pending)?.reason,
    "denied_once",
  );
});

test("a repeat after a policy change says the policy changed", () => {
  assert.equal(
    diagnoseRepeatedPermission(
      task(record("allowed_always", { policyGeneration: "6" })),
      pending,
    )?.reason,
    "policy_changed",
  );
});

test("AgentCore's Session rules no longer explain a repeat: MetaWork remembers choices itself", () => {
  // A remembered choice is MetaWork's own Task grant, which the Host applies
  // before asking; the old Session-rule explanations would be wrong.
  for (const candidate of [
    pending.candidate,
    { ruleId: "rule-b", scope: "exact_arguments" },
    null,
  ])
    assert.equal(
      diagnoseRepeatedPermission(task(), { ...pending, candidate }),
      null,
    );
});

test("exact_arguments changes are not mislabeled as a repeated request", () => {
  assert.equal(
    diagnoseRepeatedPermission(task(record("allowed_once")), {
      ...pending,
      canonicalArgumentsDigest: "digest-b",
    }),
    null,
  );
});
