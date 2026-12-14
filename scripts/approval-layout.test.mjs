import test from "node:test";
import assert from "node:assert/strict";
import { resolveApprovalLayout } from "../frontend/src/features/approvals/approval-layout.ts";

const regularOptions = Object.freeze([88, 80, 64]);

function layout(availableWidth, optionWidths = regularOptions, gap = 8) {
  return resolveApprovalLayout({ availableWidth, optionWidths, gap });
}

test("narrow action areas stack even short options, and widening restores the row", () => {
  assert.deepEqual(
    [660, 420, 320, 1, 421].map((width) => layout(width)),
    ["compact", "vertical", "vertical", "vertical", "compact"],
  );
});

test("the row fits based on each option's own width and only the gaps between them", () => {
  const options = [300, 100, 80];
  assert.equal(layout(496, options), "compact");
  assert.equal(layout(495.5, options), "vertical");
  assert.equal(layout(500, [500], 24), "compact");
  assert.equal(layout(500, [], 24), "compact");
});

test("long localized choices can stack even in a wide card", () => {
  assert.equal(layout(700, [500, 140, 100]), "vertical");
  assert.equal(layout(700, [240, 60, 60]), "compact");
});

test("the initial unmeasured layout is stable", () => {
  for (const width of [0, -1, NaN, Infinity, -Infinity]) {
    assert.equal(layout(width, [500, 140, 100]), "compact");
  }
});
