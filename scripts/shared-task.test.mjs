import assert from "node:assert/strict";
import test from "node:test";

import {
  placeAmongRuns,
  sharedArchiveRefusal,
  sharedBanner,
  sharedElsewhere,
  sharedNotes,
  sharedPlaceholder,
  sharedRowMark,
  sharedSegmentShown,
  sharedSendHeld,
} from "../frontend/src/features/tasks/shared-task.ts";
import { sharedChangeRefusals } from "../frontend/src/contracts/contracts.ts";
import { translate } from "../frontend/src/i18n/runtime.ts";

const sharing = (overrides = {}, controls = {}) => ({
  state: "free",
  product: "metacodes",
  pid: 4821,
  reason: null,
  sinceMs: null,
  wakeups: 0,
  previousExecution: false,
  checking: false,
  loading: false,
  loadFailed: false,
  newerFormat: false,
  root: null,
  takeover: "none",
  refusal: null,
  notice: "none",
  fromCopy: false,
  wakeupsEnded: 0,
  messageReturned: false,
  editReturned: false,
  loaded: 0,
  content: null,
  folder: null,
  ...overrides,
  controls: {
    send: false,
    takeOver: null,
    rename: false,
    archive: false,
    delete: false,
    change: false,
    copy: false,
    ...controls,
  },
});
const says = (value, folder) => {
  const banner = sharedBanner(value, folder);
  return (
    banner && [
      banner.id,
      banner.actions.map(({ action, disabled }) =>
        disabled ? `(${action})` : action,
      ),
    ]
  );
};

test("each state of a shared conversation says who has it and what can be done", () => {
  const can = { takeOver: true };
  const cannot = { takeOver: false };
  for (const [value, expected] of [
    [sharing({}, { send: true }), null],
    [sharing({ state: "idle" }, { send: true }), null],
    [sharing({ state: "yielding" }), null],
    [sharing({ state: "held_idle" }, can), ["shared.held", ["take_over"]]],
    [
      sharing({ state: "held_busy", reason: "run", sinceMs: 5 }, cannot),
      ["shared.busy.run", ["(take_over)"]],
    ],
    [
      sharing({ state: "held_busy", reason: "awaiting_user" }, cannot),
      ["shared.busy.awaiting_user", ["(take_over)"]],
    ],
    [
      sharing(
        { state: "held_idle", takeover: "refused", refusal: "no_response" },
        can,
      ),
      ["shared.refused.no_response", ["take_over"]],
    ],
    [sharing({ state: "held_unsupported" }), ["shared.unsupported", []]],
    [
      sharing({ state: "held_unsupported", newerFormat: true }),
      ["shared.newer_format", []],
    ],
    [sharing({ state: "handing_over" }), ["shared.handing_over", []]],
    [
      sharing({ state: "requesting", takeover: "requesting" }, cannot),
      ["shared.requesting", ["cancel"]],
    ],
    [sharing({ state: "syncing" }), ["shared.syncing", []]],
    [sharing({ loading: true }), ["shared.loading", []]],
    [sharing({ loadFailed: true }), ["shared.load_failed", ["retry"]]],
    [
      sharing({ notice: "now_free", loaded: 2 }, { send: true }),
      ["shared.now_free_loaded", []],
    ],
    [
      sharing({ notice: "checkpoint_unusable" }),
      ["shared.checkpoint_unusable", ["open_from_copy"]],
    ],
    // What was seen too long ago is not repeated.
    [sharing({ state: "held_idle", checking: true }), ["shared.checking", []]],
  ])
    assert.deepEqual(says(value), expected);
});

test("nobody is named, and nothing is asked of the person, before MetaWork has looked who has it", () => {
  const unseen = sharing({
    state: "held_unsupported",
    product: "other",
    checking: true,
    notice: "lost_race",
  });
  assert.deepEqual(says(unseen), ["shared.checking", []]);
  assert.equal(sharedPlaceholder(unseen, true), "shared.checking");
  const seen = sharing({ state: "held_unsupported" });
  assert.deepEqual(says(seen), ["shared.unsupported", []]);
  assert.equal(sharedPlaceholder(seen, true), "shared.placeholder.held");
});

test("letting go of the shared copy is offered for a deleted one, never for a broken folder", () => {
  assert.deepEqual(says(sharing({ state: "deleted" })), [
    "shared.deleted",
    ["keep_unshared", "delete"],
  ]);
  for (const [root, actions] of [
    ["unavailable", ["retry"]],
    ["emptied", ["retry"]],
    ["moved", []],
  ])
    assert.deepEqual(
      says(sharing({ state: "unavailable", root, folder: "/home/.metask" })),
      [`shared.root.${root}`, actions],
    );
});

test("a shared copy nobody can open is said to be too large, and never to be in use or unwritable", () => {
  // What a look, a reading or an opening left behind goes behind it.
  for (const left of [
    {},
    { loadFailed: true },
    { loading: true },
    { checking: true },
    { notice: "copy_unwritable" },
    { notice: "lost_race" },
  ]) {
    const large = (canKeep) =>
      sharing({ state: "too_large", canKeep, ...left });
    assert.deepEqual(says(large(true)), [
      "shared.too_large",
      ["keep_unshared"],
    ]);
    // Without anything saved in MetaWork there is nothing to go on from.
    assert.deepEqual(says(large(false)), ["shared.too_large_no_point", []]);
    assert.equal(
      sharedPlaceholder(large(true), true),
      "shared.placeholder.too_large",
    );
  }
});

test("a Task that left its shared copy says what is where, in both languages", () => {
  for (const [id, zh, en] of [
    [
      "shared.outgrown",
      /只保存在 MetaWork.*MetaCodes 里还在/,
      /MetaWork only.*still in MetaCodes/,
    ],
    ["shared.outgrown_theirs", /请到那边查看/, /Open MetaCodes/],
    ["shared.saved_here_only", /只保存在 MetaWork/, /MetaWork only/],
    [
      "shared.too_large",
      /助手不记得那之后的内容/,
      /not remember anything after that/,
    ],
    ["shared.too_large_no_point", /请新建任务继续/, /Start a new task/],
  ]) {
    assert.match(translate("zh-CN", id), zh);
    assert.match(translate("en-US", id), en);
  }
});

test("a folder MetaWork is not using is not tried again: it comes by itself, or after reopening", () => {
  const value = sharing({
    state: "unavailable",
    root: "unavailable",
    folder: "/home/.metask",
  });
  for (const folder of ["confirming", "not_this_run"])
    assert.deepEqual(says(value, folder), [`shared.root.${folder}`, []]);
  // Not about a folder that was found elsewhere or empty, nor about a Task
  // that has nothing wrong with it.
  for (const root of ["moved", "emptied"])
    assert.equal(
      says({ ...value, root }, "not_this_run")[0],
      `shared.root.${root}`,
    );
  assert.equal(says(sharing({ state: "idle" }), "not_this_run"), null);
});

test("the input says why sending waits, and nothing once it does not", () => {
  for (const attention of [true, false]) {
    const input = (value) => sharedPlaceholder(value, attention);
    for (const state of ["free", "idle", "busy"])
      assert.equal(input(sharing({ state }, { send: true })), null);
    assert.equal(
      input(sharing({ state: "held_idle" })),
      "shared.placeholder.held",
    );
    assert.equal(
      input(sharing({ state: "unavailable", root: "moved" })),
      "shared.placeholder.root",
    );
    assert.equal(input(sharing({ loading: true })), "shared.loading");
    // Only too old, also where there is something new: the banner says the same.
    for (const loading of [false, true]) {
      const old = sharing({ checking: true, loading });
      assert.deepEqual(says(old), ["shared.checking", []]);
      assert.equal(input(old), "shared.checking");
    }
    assert.equal(
      input(sharing({ checking: true, loadFailed: true })),
      "shared.placeholder.load_failed",
    );
    // Let go while it was about to be asked for: the banner says the same.
    const asking = sharing({ takeover: "asking" });
    assert.deepEqual(says(asking), ["shared.requesting", ["cancel"]]);
    assert.equal(input(asking), "shared.requesting");
  }
});

test("the input says that a conversation is being opened, and nothing of a look that is not old yet", () => {
  // Nobody has it, everything new is on screen, and nothing can be sent.
  const waits = sharing();
  assert.equal(says(waits), null);
  // It is being opened.
  assert.equal(sharedPlaceholder(waits, true), "shared.placeholder.syncing");
  // MetaWork is behind another application, and looked more than five seconds
  // ago and not yet fifteen: that comes and goes, and is not said.
  assert.equal(sharedPlaceholder(waits, false), null);
  // From fifteen on the Host says that it is checking.
  assert.equal(
    sharedPlaceholder(sharing({ checking: true }), false),
    "shared.checking",
  );
});

test("the input names nobody while MetaWork closes what it had open itself", () => {
  for (const state of ["idle", "busy"]) {
    assert.equal(says(sharing({ state })), null);
    assert.equal(
      sharedPlaceholder(sharing({ state }), true),
      "shared.placeholder.closing",
    );
    assert.equal(
      sharedPlaceholder(sharing({ state }, { send: true }), true),
      null,
    );
  }
});

test("a row is marked only while something is to be said", () => {
  const row = (state) => ({ state, product: "metacodes" });
  assert.equal(sharedRowMark(undefined), null);
  for (const state of [null, "free", "closed", "idle", "busy"])
    assert.equal(sharedRowMark(row(state)), null);
  assert.equal(sharedRowMark(row("held_busy")).mark, "busy");
  assert.equal(sharedRowMark(row("held_idle")).mark, "open");
  assert.equal(sharedRowMark(row("deleted")).mark, "deleted");
  assert.deepEqual(sharedRowMark(row("too_large")), {
    mark: "folder",
    label: "shared.row.too_large",
  });
  assert.equal(sharedRowMark(row("unavailable")).mark, "folder");
});

test("every reason an archive came to nothing is said, and only an archive's", () => {
  const copy = (change, why) => ({ refused: { change, why } });
  assert.equal(sharedArchiveRefusal(undefined), null);
  assert.equal(sharedArchiveRefusal({ refused: null }), null);
  assert.equal(sharedArchiveRefusal(copy("delete", "in_use")), null);
  for (const why of sharedChangeRefusals)
    assert.match(
      sharedArchiveRefusal(copy("archive", why)),
      /^shared\.archive_refused\./,
    );
  assert.equal(
    sharedArchiveRefusal(copy("archive", "in_use")),
    "shared.archive_refused.in_use",
  );
  assert.equal(
    sharedArchiveRefusal(copy("archive", "workspace_missing")),
    "shared.archive_refused.workspace_missing",
  );
});

test("going on from the shared copy is told until it is dismissed", () => {
  assert.deepEqual(sharedNotes(sharing()), []);
  assert.deepEqual(sharedNotes(sharing({ fromCopy: true, wakeupsEnded: 2 })), [
    "shared.from_copy",
    "shared.wakeups_ended",
  ]);
  assert.deepEqual(sharedNotes(sharing({ editReturned: true })), [
    "shared.edit_returned",
  ]);
});

test("the shared copy is told of without a word on permissions, and its deletion names the folder", () => {
  // What a Task remembers is MetaWork's own, whichever copy it goes on from.
  for (const id of ["shared.from_copy", "shared.open_from_copy_body"]) {
    assert.doesNotMatch(translate("zh-CN", id), /授权|允许/);
    assert.doesNotMatch(translate("en-US", id), /allow|permission/i);
  }
  const deleted = "task.delete_confirm_shared";
  assert.match(translate("zh-CN", deleted), /共享文件夹.*MetaCodes/);
  assert.match(translate("en-US", deleted), /shared folder.*MetaCodes/);
});

test("a message that came back names another application only when that wrote last", () => {
  const returned = (content) =>
    sharedNotes(sharing({ messageReturned: true, content }));
  assert.deepEqual(returned({ writer: "metacodes" }), [
    "shared.message_returned",
  ]);
  // MetaWork's own edit came to nothing, or nobody can say who it was.
  for (const content of [{ writer: "metawork" }, { writer: "other" }, null])
    assert.deepEqual(returned(content), ["shared.message_returned_changed"]);
  // The message itself does not know who it was.
  for (const id of [
    "shared.message_returned_changed",
    "mutation.reason.conversation_moved_on",
  ]) {
    assert.doesNotMatch(translate("zh-CN", id), /应用|MetaCodes|窗口/);
    assert.doesNotMatch(translate("en-US", id), /another app|MetaCodes/i);
  }
});

test("an edit is said to have changed nothing only when that is known", () => {
  const unchanged = {
    "zh-CN": /未作任何改动|没有改动/,
    "en-US": /nothing was changed|was not changed/i,
  };
  for (const [locale, claim] of Object.entries(unchanged)) {
    // Refused before anything was taken back.
    for (const reason of [
      "edit_continued_elsewhere",
      "rewind_position_rejected",
    ])
      assert.match(translate(locale, `mutation.reason.${reason}`), claim);
    // AgentCore did not say how the rewind went: the shared copy may be shorter.
    assert.doesNotMatch(
      translate(locale, "mutation.reason.rewind_failed"),
      claim,
    );
  }
});

const segments = (overrides = {}) => ({
  state: "ready",
  version: 3,
  omitted: 0,
  items: [
    { first: 2, last: 3, kind: "metacodes", afterRunId: "1" },
    { first: 6, last: 9, kind: "interrupted_run", afterRunId: "2" },
  ],
  ...overrides,
});
const text = (...indexes) => ({
  messages: indexes.map((index) => ({
    index,
    role: "user",
    truncated: false,
    parts: [],
  })),
});

test("what others wrote is still there after a restart, each part with its own messages", () => {
  const shown = (index, value, held, arrived = true) => {
    const part = sharedSegmentShown(value, index, held, arrived);
    return (
      part && [
        part.heading,
        part.note ?? null,
        part.messages.map((message) => message.index),
      ]
    );
  };
  const held = text(2, 3, 6, 7, 8, 9);
  const theirs = "shared.messages.metacodes";
  const cut = "shared.messages.metawork";
  assert.deepEqual(shown(0, segments(), held), [theirs, null, [2, 3]]);
  assert.deepEqual(shown(1, segments(), held), [cut, null, [6, 7, 8, 9]]);
  // The Host let go of the earliest.
  assert.deepEqual(shown(1, segments(), text(8, 9)), [
    cut,
    "shared.messages.earlier",
    [8, 9],
  ]);
  assert.deepEqual(shown(0, segments({ omitted: 4 }), held), [
    theirs,
    "shared.messages.earlier",
    [2, 3],
  ]);
  // Nothing is said while it may still come, and the truth once it will not.
  assert.equal(shown(0, segments({ state: "loading" }), null, false), null);
  assert.equal(shown(1, segments({ version: 4 }), text(2, 3), false), null);
  for (const value of [segments(), segments({ state: "failed" })])
    assert.deepEqual(shown(0, value, text(8, 9)), [
      theirs,
      "shared.messages.unavailable",
      [],
    ]);
  assert.deepEqual(
    shown(0, segments({ state: "gone", version: null }), held, false),
    [theirs, "shared.messages.gone", []],
  );
  // MetaCodes has nothing of what MetaWork was cut off in.
  const broken = segments({ state: "gone", version: null });
  broken.items = broken.items.map((item) => ({
    ...item,
    kind: "interrupted_run",
  }));
  assert.deepEqual(shown(0, broken, held, false), [
    "shared.messages.metawork",
    "shared.messages.unknown",
    [],
  ]);
});

test("each part goes behind the Run it follows, and waits for Runs that are not loaded", () => {
  const parts = [null, "2", "2", "9", "12"].map((afterRunId, at) => ({
    at,
    afterRunId,
  }));
  const placed = (runs, hasEarlier) =>
    [...placeAmongRuns(parts, runs, hasEarlier)].map(([run, found]) => [
      run,
      found.map(({ at }) => at),
    ]);
  // Run 9 is not shown: the part follows the one before it. Ids are numbers.
  assert.deepEqual(placed(["1", "2", "3", "10"], false), [
    [null, [0]],
    ["2", [1, 2]],
    ["3", [3]],
    ["10", [4]],
  ]);
  assert.deepEqual(placed(["10"], true), [["10", [4]]]);
  assert.deepEqual(placed([], false), [[null, [0, 1, 2, 3, 4]]]);
});

test("a message waits only for the conversation it goes to", () => {
  const held = { id: "3", sharing: sharing({ state: "held_idle" }) };
  const free = { id: "3", sharing: sharing({}, { send: true }) };
  for (const [taskId, task, waits] of [
    ["3", held, true],
    ["3", free, false],
    // A Task that shares nothing, and one that is not shown.
    ["3", { id: "3" }, false],
    ["3", null, false],
    // Another Task's, and one whose Task is not made yet: whoever has the
    // conversation on screen is no reason to keep it back.
    ["4", held, false],
    [null, held, false],
    [null, null, false],
  ])
    assert.equal(sharedSendHeld(taskId, task), waits, JSON.stringify(taskId));
});

test("a Task another application has can be neither renamed nor archived in the list", () => {
  for (const [state, blocked] of [
    ["held_busy", true],
    ["held_idle", true],
    ["held_unsupported", true],
    ["handing_over", true],
    ["free", false],
    ["deleted", false],
    ["unavailable", false],
    [null, false],
  ])
    assert.equal(
      sharedElsewhere({ state, product: "metacodes" }),
      blocked,
      String(state),
    );
  assert.equal(sharedElsewhere(undefined), false);
});
