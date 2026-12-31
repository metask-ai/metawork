import assert from "node:assert/strict";
import test from "node:test";

import {
  answerRechargePrompt,
  beginRechargePrompt,
  insufficientBalance,
  observeRechargePrompt,
  rechargePromptOpen,
} from "../frontend/src/features/tasks/recharge-prompt.ts";
import { conversationCovered } from "../frontend/src/app/conversation-cover.ts";

// The Run as the balance prompt reads it: its id and its terminal facts.
const live = (id) => ({ id, terminal: null });
const ended = (id, feedback = {}, outcome = "failed") => ({
  id,
  terminal: {
    outcome,
    feedback: {
      guidance: "recharge",
      reason: "metask_insufficient_balance",
      ...feedback,
    },
  },
});
const task = (...runs) => ({ currentRunId: runs.at(-1)?.id ?? "", runs });

/** The prompt after the view takes in each Task in turn, uncovered. */
function viewed(first, ...next) {
  let prompt = beginRechargePrompt(first);
  for (const shown of next)
    prompt = observeRechargePrompt(prompt, shown, false);
  return prompt;
}

test("only the Host's balance reason with the recharge guidance asks", () => {
  assert.equal(insufficientBalance(ended("1")), true);
  for (const run of [
    live("1"),
    ended("1", { reason: null }),
    ended("1", { guidance: "account_settings" }),
    ended("1", { reason: "metask_account_suspended", guidance: "none" }),
    ended("1", { reason: "metask_vip_level_required", guidance: "membership" }),
    ended("1", { reason: "metask_concurrency_limited", guidance: "none" }),
    ended("1", {}, "stopped"),
    ended("1", {}, "completed"),
  ])
    assert.equal(insufficientBalance(run), false, JSON.stringify(run));
});

test("a Run that had ended when the view began is history and never asks", () => {
  const history = task(ended("1"));
  const prompt = beginRechargePrompt(history);
  assert.deepEqual(prompt, { settled: "1", asking: null });
  assert.equal(observeRechargePrompt(prompt, history, false), prompt);
  assert.equal(rechargePromptOpen(prompt, history, false), false);
});

test("a Run that ends in view asks once, until the person answers", () => {
  const failed = task(ended("1"));
  const prompt = viewed(task(live("1")), task(live("1")), failed);
  assert.deepEqual(prompt, { settled: "1", asking: "1" });
  assert.equal(rechargePromptOpen(prompt, failed, false), true);
  // The same view again, a repeated synchronization, changes nothing.
  assert.equal(observeRechargePrompt(prompt, failed, false), prompt);
  const answered = answerRechargePrompt(prompt);
  assert.deepEqual(answered, { settled: "1", asking: null });
  assert.equal(observeRechargePrompt(answered, failed, false), answered);
  assert.equal(rechargePromptOpen(answered, failed, false), false);
  assert.equal(answerRechargePrompt(answered), answered);
});

test("a Run that became current after the view began asks though it was never seen in flight", () => {
  const prompt = viewed(
    task(ended("1", { reason: null })),
    task(ended("1", { reason: null }), ended("2")),
  );
  assert.deepEqual(prompt, { settled: "2", asking: "2" });
  // The view began with no Run at all.
  assert.deepEqual(viewed(task(), task(ended("1"))), {
    settled: "1",
    asking: "1",
  });
});

test("a Run that ends otherwise settles without asking", () => {
  for (const other of [
    ended("1", { reason: null }),
    ended("1", { guidance: "account_settings" }),
    ended("1", {}, "stopped"),
  ])
    assert.deepEqual(viewed(task(live("1")), task(other)), {
      settled: "1",
      asking: null,
    });
});

test("an end taken in under a cover never asks, then or later", () => {
  const failed = task(ended("1"));
  const covered = observeRechargePrompt(
    beginRechargePrompt(task(live("1"))),
    failed,
    true,
  );
  assert.deepEqual(covered, { settled: "1", asking: null });
  assert.equal(observeRechargePrompt(covered, failed, false), covered);
  assert.equal(rechargePromptOpen(covered, failed, false), false);
});

test("an asking prompt waits under a cover and closes when another Run is current", () => {
  const failed = task(ended("1"));
  const prompt = viewed(task(live("1")), failed);
  assert.equal(rechargePromptOpen(prompt, failed, true), false);
  assert.equal(observeRechargePrompt(prompt, failed, true), prompt);
  assert.equal(rechargePromptOpen(prompt, failed, false), true);
  const next = task(ended("1"), live("2"));
  assert.equal(observeRechargePrompt(prompt, next, false), prompt);
  assert.equal(rechargePromptOpen(prompt, next, false), false);
  // The next Run failing for the balance too is another end: it asks.
  assert.deepEqual(
    observeRechargePrompt(prompt, task(ended("1"), ended("2")), false),
    { settled: "2", asking: "2" },
  );
});

test("the current Run is the one the Host names, else the latest", () => {
  const named = { currentRunId: "1", runs: [live("1"), ended("2")] };
  assert.deepEqual(viewed(task(live("1")), named), {
    settled: null,
    asking: null,
  });
  const unnamed = { currentRunId: "9", runs: [live("1"), ended("2")] };
  assert.deepEqual(viewed(task(live("1")), unnamed), {
    settled: "2",
    asking: "2",
  });
});

test("the conversation is covered by another page, Settings, search, the stage or any dialog the App composes", () => {
  const inFront = {
    place: { route: "workbench", settingsOpen: false, searchOpen: false },
    stageExposed: true,
    dialogs: {
      rename: false,
      deletion: false,
      feedback: false,
      quickModel: false,
      mediaViewer: false,
    },
  };
  assert.equal(conversationCovered(inFront), false);
  const covers = [
    { place: { ...inFront.place, route: "inbox" } },
    { place: { ...inFront.place, settingsOpen: true } },
    { place: { ...inFront.place, searchOpen: true } },
    { stageExposed: false },
    ...Object.keys(inFront.dialogs).map((name) => ({
      dialogs: { ...inFront.dialogs, [name]: true },
    })),
  ];
  for (const cover of covers)
    assert.equal(
      conversationCovered({ ...inFront, ...cover }),
      true,
      JSON.stringify(cover),
    );
});
