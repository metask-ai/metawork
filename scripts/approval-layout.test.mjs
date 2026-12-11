import test from "node:test";
import assert from "node:assert/strict";
import { resolveApprovalLayout } from "../frontend/src/features/approvals/approval-layout.ts";

const regularOptions = Object.freeze([88, 80, 64]);

test("short approvals keep the compact layout when measured options fit", () => {
  assert.equal(
    resolveApprovalLayout({
      hasExplanation: false,
      availableWidth: 660,
      optionWidths: regularOptions,
      gap: 8,
    }),
    "compact",
  );
});

test("approvals with an explanation use equal horizontal columns when they fit", () => {
  assert.equal(
    resolveApprovalLayout({
      hasExplanation: true,
      availableWidth: 860,
      optionWidths: regularOptions,
      gap: 8,
    }),
    "horizontal",
  );
});

test("the narrow action area takes priority even when every option is short", () => {
  for (const hasExplanation of [false, true]) {
    for (const availableWidth of [1, 320, 420]) {
      assert.equal(
        resolveApprovalLayout({
          hasExplanation,
          availableWidth,
          optionWidths: [20, 20, 20],
          gap: 8,
        }),
        "vertical",
      );
    }
    assert.equal(
      resolveApprovalLayout({
        hasExplanation,
        availableWidth: 421,
        optionWidths: [20, 20, 20],
        gap: 8,
      }),
      hasExplanation ? "horizontal" : "compact",
    );
  }
});

test("long measured options switch a wide short approval to vertical", () => {
  assert.equal(
    resolveApprovalLayout({
      hasExplanation: false,
      availableWidth: 700,
      optionWidths: [500, 140, 100],
      gap: 8,
    }),
    "vertical",
  );
});

test("equal columns reserve the widest option width for every option", () => {
  const measuredOptions = Object.freeze([240, 60, 60]);
  const input = {
    availableWidth: 700,
    optionWidths: measuredOptions,
    gap: 8,
  };
  assert.equal(
    resolveApprovalLayout({ ...input, hasExplanation: false }),
    "compact",
  );
  assert.equal(
    resolveApprovalLayout({ ...input, hasExplanation: true }),
    "vertical",
  );
});

test("compact options fit at the exact measured boundary including gaps", () => {
  const input = {
    hasExplanation: false,
    optionWidths: [300, 100, 80],
    gap: 8,
  };
  assert.equal(
    resolveApprovalLayout({ ...input, availableWidth: 496 }),
    "compact",
  );
  assert.equal(
    resolveApprovalLayout({ ...input, availableWidth: 495.5 }),
    "vertical",
  );
});

test("equal horizontal columns fit at the exact boundary including gaps", () => {
  const input = {
    hasExplanation: true,
    optionWidths: [180, 100, 80],
    gap: 8,
  };
  assert.equal(
    resolveApprovalLayout({ ...input, availableWidth: 556 }),
    "horizontal",
  );
  assert.equal(
    resolveApprovalLayout({ ...input, availableWidth: 555.5 }),
    "vertical",
  );
});

test("remeasuring a narrow area as wide restores each original layout", () => {
  for (const hasExplanation of [false, true]) {
    const input = Object.freeze({
      hasExplanation,
      optionWidths: regularOptions,
      gap: 8,
    });
    const results = [700, 360, 700].map((availableWidth) =>
      resolveApprovalLayout({ ...input, availableWidth }),
    );
    const originalLayout = hasExplanation ? "horizontal" : "compact";
    assert.deepEqual(results, [originalLayout, "vertical", originalLayout]);
  }
});

test("an unknown action area measurement returns the content-based initial layout", () => {
  for (const hasExplanation of [false, true]) {
    for (const availableWidth of [0, -1, NaN, Infinity, -Infinity]) {
      assert.equal(
        resolveApprovalLayout({
          hasExplanation,
          availableWidth,
          optionWidths: [500, 140, 100],
          gap: 8,
        }),
        hasExplanation ? "horizontal" : "compact",
      );
    }
  }
});

test("only gaps between options count toward the required action width", () => {
  for (const hasExplanation of [false, true]) {
    assert.equal(
      resolveApprovalLayout({
        hasExplanation,
        availableWidth: 500,
        optionWidths: [500],
        gap: 24,
      }),
      hasExplanation ? "horizontal" : "compact",
    );
    assert.equal(
      resolveApprovalLayout({
        hasExplanation,
        availableWidth: 500,
        optionWidths: [],
        gap: 24,
      }),
      hasExplanation ? "horizontal" : "compact",
    );
  }
});
