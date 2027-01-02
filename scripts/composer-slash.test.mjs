import assert from "node:assert/strict";
import test from "node:test";

import {
  composerDraftHasContent,
  composerDraftUnsent,
  composerInsertsQueued,
  composerDraftToRunInput,
  composerDraftWithinLimits,
  draftSkillProblem,
  draftWithAttachments,
  draftWithoutAttachments,
  draftWithoutSkill,
  draftWithQuotes,
  draftWithSkillCandidate,
  isSkillDraftCurrent,
  parseSlashInput,
  resolveSlashCandidates,
  resolveSlashCommandStates,
  reconcileSkillDraft,
  reviewSkillDraft,
  skillDraftProblem,
  slashCommandNames,
  skillDraftFromCandidate,
} from "../frontend/src/features/composer/slash.ts";
import {
  goalTagText,
  goalWords,
  parseGoalCommand,
  sentGoal,
  sentTextDraft,
  withGoalWords,
} from "../frontend/src/contracts/goal-command.ts";

const catalog = {
  availability: "ready",
  redacted: false,
  revision: "17",
  selectionRevision: "3",
  skills: [
    {
      skillId: "workspace.new",
      skillPolicyKey: "new",
      invocationName: "new",
      displayName: "Prepare new files",
      description: "Prepare files for a new change",
      argumentNames: [],
      maxValues: 0,
      enabled: true,
    },
    {
      skillId: "builtin.review",
      skillPolicyKey: "review",
      invocationName: "review",
      displayName: "Review",
      description: "Review a target",
      argumentNames: ["target"],
      maxValues: 1,
      enabled: true,
    },
  ],
  issues: [],
};

test("Slash resolver keeps Commands authoritative over colliding Skill names", () => {
  const commands = [{ name: "new", enabled: true, disabledReason: null }];
  assert.deepEqual(
    resolveSlashCandidates({
      input: parseSlashInput("/new"),
      commands,
      catalog,
    }).map((candidate) => candidate.key),
    ["command:new"],
  );
  assert.deepEqual(
    resolveSlashCandidates({
      input: parseSlashInput("/skill:new"),
      commands,
      catalog,
    }).map((candidate) => candidate.key),
    ["skill:workspace.new"],
  );
  const review = resolveSlashCandidates({
    input: parseSlashInput("/review src/main.zig"),
    commands,
    catalog,
  })[0];
  assert.deepEqual(skillDraftFromCandidate(review), {
    kind: "skill",
    quotes: [],
    skillId: "builtin.review",
    skillPolicyKey: "review",
    invocationName: "review",
    displayName: "Review",
    catalogRevision: "17",
    selectionRevision: "3",
    argumentNames: ["target"],
    argumentValues: ["src/main.zig"],
    maxValues: 1,
  });
});

test("Slash parsing is limited to one leading identifier token", () => {
  assert.equal(parseSlashInput("Review /tmp/file"), null);
  assert.equal(parseSlashInput("/tmp/file"), null);
  assert.equal(parseSlashInput("https://example.test/review"), null);
  assert.deepEqual(parseSlashInput("/tmp"), {
    query: "tmp",
    tail: "",
    explicitSkill: false,
  });
});

test("Run input conversion rejects unresolved Slash outside the UI layer", () => {
  assert.equal(
    composerDraftToRunInput({ kind: "text", quotes: [], text: "/new" }),
    null,
  );
  assert.equal(
    composerDraftToRunInput({
      kind: "text",
      quotes: [],
      text: "/not-a-command",
    }),
    null,
  );
  assert.deepEqual(
    composerDraftToRunInput({ kind: "text", quotes: [], text: "/tmp/file" }),
    { kind: "text", text: "/tmp/file" },
  );
  assert.deepEqual(
    composerDraftToRunInput({
      kind: "skill",
      quotes: [],
      skillId: "builtin.review",
      invocationName: "review",
      displayName: "Review",
      catalogRevision: "17",
      selectionRevision: "3",
      argumentNames: ["target"],
      argumentValues: ["src/main.zig"],
      maxValues: 1,
    }),
    {
      kind: "skill",
      skillId: "builtin.review",
      catalogRevision: "17",
      selectionRevision: "3",
      argumentValues: ["src/main.zig"],
    },
  );
  const attachments = [
    {
      token: "a".repeat(48),
      kind: "image",
      format: "png",
      displayName: "diagram.png",
      sizeBytes: "128",
    },
    {
      token: "b".repeat(48),
      kind: "image",
      format: "webp",
      displayName: "brief.webp",
      sizeBytes: "256",
    },
  ];
  assert.deepEqual(
    composerDraftToRunInput({
      kind: "multimodal",
      quotes: [],
      skill: null,
      text: "Explain these",
      attachments,
    }),
    {
      kind: "multimodal",
      skill: null,
      text: "Explain these",
      attachmentTokens: ["a".repeat(48), "b".repeat(48)],
      skill: null,
    },
  );
  assert.deepEqual(
    composerDraftToRunInput({
      kind: "multimodal",
      quotes: [],
      skill: null,
      text: "",
      attachments: [attachments[0]],
    }),
    {
      kind: "multimodal",
      skill: null,
      text: "",
      attachmentTokens: ["a".repeat(48)],
      skill: null,
    },
  );
  assert.deepEqual(
    composerDraftToRunInput({
      kind: "multimodal",
      quotes: [],
      skill: null,
      text: "/review",
      attachments,
    }),
    null,
  );
});

test("a file counts as draft content and preserves the supplied message text", () => {
  const file = {
    token: "c".repeat(48),
    kind: "file",
    displayName: "notes.txt",
    sizeBytes: "64",
  };
  for (const text of ["", " ", "Read this"]) {
    const draft = {
      kind: "multimodal",
      quotes: [],
      skill: null,
      text,
      attachments: [file],
    };
    assert.equal(composerDraftHasContent(draft), true);
    assert.deepEqual(composerDraftToRunInput(draft), {
      kind: "multimodal",
      skill: null,
      text,
      attachmentTokens: [file.token],
    });
  }
  assert.equal(
    composerDraftHasContent({ kind: "text", quotes: [], text: " " }),
    false,
  );
  assert.equal(
    composerDraftUnsent({ kind: "text", quotes: [], text: " " }),
    false,
  );
  // The note that files are to be chosen again cannot be sent, but is kept.
  const note = {
    kind: "text",
    quotes: [],
    text: "",
    attachmentsReloadRequired: true,
  };
  assert.equal(composerDraftHasContent(note), false);
  assert.equal(composerDraftUnsent(note), true);
});

test("desktop Command registry is explicit and excludes CLI session controls", () => {
  assert.deepEqual(slashCommandNames, ["new", "compact", "goal"]);
  for (const legacy of [
    "model",
    "status",
    "resume",
    "continue",
    "history",
    "retry",
    "clear",
    "exit",
  ])
    assert.equal(slashCommandNames.includes(legacy), false);
});

test("Command availability is derived independently for new task and compact", () => {
  assert.deepEqual(
    resolveSlashCommandStates({
      newTaskDraftActive: true,
      bridgeUnavailable: false,
      taskMutationDisabled: false,
      task: null,
    }),
    [
      {
        name: "new",
        enabled: false,
        disabledReason: "already_new_task",
      },
      { name: "compact", enabled: false, disabledReason: "no_history" },
      { name: "goal", enabled: true, disabledReason: null },
    ],
  );

  const idleTask = { compactBlocker: null };
  assert.deepEqual(
    resolveSlashCommandStates({
      newTaskDraftActive: false,
      bridgeUnavailable: false,
      taskMutationDisabled: false,
      task: idleTask,
    }),
    [
      { name: "new", enabled: true, disabledReason: null },
      { name: "compact", enabled: true, disabledReason: null },
      { name: "goal", enabled: true, disabledReason: null },
    ],
  );
  assert.equal(
    resolveSlashCommandStates({
      newTaskDraftActive: false,
      bridgeUnavailable: false,
      taskMutationDisabled: true,
      task: { compactBlocker: "busy" },
    })[1].disabledReason,
    "task_busy",
  );
});

test("stale Skill drafts retain values but cannot be treated as current", () => {
  const draft = {
    kind: "skill",
    quotes: [],
    skillId: "builtin.review",
    invocationName: "review",
    displayName: "Review",
    catalogRevision: "16",
    selectionRevision: "3",
    argumentNames: ["target"],
    argumentValues: ["src/main.zig"],
    maxValues: 1,
  };
  assert.equal(isSkillDraftCurrent(draft, catalog), false);
  assert.deepEqual(draft.argumentValues, ["src/main.zig"]);
});

test("logical Skill drafts automatically follow compatible winners and preserve arguments", () => {
  const candidate = resolveSlashCandidates({
    input: parseSlashInput("/review src"),
    commands: [],
    catalog,
  })[0];
  const draft = skillDraftFromCandidate(candidate);
  const next = structuredClone(catalog);
  next.revision = "updated";
  next.selectionRevision = "9";
  next.skills[1].skillId = "new-core-winner";
  next.skills[1].displayName = "Review v2";
  const resolved = reconcileSkillDraft(draft, next);
  assert.equal(resolved.skillId, "new-core-winner");
  assert.equal(resolved.catalogRevision, "updated");
  assert.equal(resolved.selectionRevision, "9");
  assert.deepEqual(resolved.argumentValues, ["src"]);
  assert.equal(isSkillDraftCurrent(draft, next), true);
  assert.equal(reconcileSkillDraft(resolved, next), resolved);
  assert.equal(composerDraftToRunInput(resolved).skillId, "new-core-winner");
  assert.equal("skillPolicyKey" in composerDraftToRunInput(resolved), false);

  next.skills[1].argumentNames = [];
  next.skills[1].maxValues = 0;
  assert.equal(skillDraftProblem(draft, next), "arguments");
  assert.equal(reconcileSkillDraft(draft, next), draft);
  const reviewed = reviewSkillDraft(draft, next);
  assert.deepEqual(reviewed.argumentValues, ["src"]);
  assert.equal(composerDraftWithinLimits(reviewed), false);
  next.skills[1].enabled = false;
  assert.equal(skillDraftProblem(draft, next), "disabled");
  next.skills[1].enabled = true;
  next.skills[1].skillPolicyKey = "another-skill";
  assert.equal(skillDraftProblem(draft, next), "missing");
});

test("a selection without its logical key is never matched by name, even at its exact revisions", () => {
  const candidate = resolveSlashCandidates({
    input: parseSlashInput("/review src"),
    commands: [],
    catalog,
  })[0];
  const { skillPolicyKey: _key, ...keyless } =
    skillDraftFromCandidate(candidate);
  assert.equal(reconcileSkillDraft(keyless, catalog), keyless);
  assert.equal(skillDraftProblem(keyless, catalog), "missing");
  assert.equal(isSkillDraftCurrent(keyless, catalog), false);
});

test("ordinary text uses a UTF-8 byte budget independent of Skill arguments", () => {
  for (const text of ["x".repeat(256 * 1024), "界".repeat(87381) + "x"]) {
    assert.equal(new TextEncoder().encode(text).byteLength, 256 * 1024);
    assert.equal(
      composerDraftWithinLimits({ kind: "text", quotes: [], text }),
      true,
    );
    assert.equal(
      composerDraftWithinLimits({ kind: "text", quotes: [], text: text + "x" }),
      false,
    );
    assert.equal(
      composerDraftWithinLimits({
        kind: "multimodal",
        quotes: [],
        text,
        attachments: [],
      }),
      true,
    );
  }
});

test("a Skill and attachments share one draft in either order and send as one message", () => {
  const image = {
    token: "a".repeat(48),
    kind: "image",
    format: "png",
    displayName: "chart.png",
    sizeBytes: "12",
  };
  const file = {
    token: "b".repeat(48),
    kind: "file",
    displayName: "sales.xlsx",
    sizeBytes: "24",
  };
  const [candidate] = resolveSlashCandidates({
    input: { query: "review", tail: "", explicitSkill: true },
    commands: [],
    catalog,
  }).filter((item) => item.kind === "skill");
  const selection = {
    skillId: candidate.skillId,
    catalogRevision: "17",
    selectionRevision: "3",
  };

  // Skill first: the body, as the Composer shows it, becomes the message.
  const skillDraft = {
    ...skillDraftFromCandidate(candidate),
    argumentValues: ["first line", "second line"],
  };
  const withFile = draftWithAttachments(skillDraft, [file]);
  assert.equal(withFile.kind, "multimodal");
  assert.equal(withFile.text, "first line\nsecond line");
  assert.equal(withFile.skill.skillId, candidate.skillId);
  assert.equal("argumentValues" in withFile.skill, false);
  assert.deepEqual(composerDraftToRunInput(withFile), {
    kind: "multimodal",
    text: "first line\nsecond line",
    attachmentTokens: [file.token],
    skill: selection,
  });

  // Attachments first: the tail becomes the text and the files stay.
  const imageDraft = draftWithAttachments(
    { kind: "text", quotes: [], text: "/review" },
    [image],
  );
  assert.equal(imageDraft.skill, null);
  assert.equal(composerDraftToRunInput(imageDraft), null);
  const chosen = draftWithSkillCandidate(imageDraft, {
    ...candidate,
    tail: "Explain the chart",
  });
  assert.deepEqual(chosen.attachments, [image]);
  assert.deepEqual(composerDraftToRunInput(chosen), {
    kind: "multimodal",
    text: "Explain the chart",
    attachmentTokens: [image.token],
    skill: selection,
  });
  // With a Skill selected, a leading slash is ordinary text.
  assert.equal(
    composerDraftToRunInput({ ...chosen, text: "/not a command" }).text,
    "/not a command",
  );
  const fileOnly = { ...chosen, text: "", attachments: [file] };
  assert.equal(composerDraftHasContent(fileOnly), true);
  assert.deepEqual(composerDraftToRunInput(fileOnly), {
    kind: "multimodal",
    text: "",
    attachmentTokens: [file.token],
    skill: selection,
  });

  // Removing the Skill keeps text and attachments; removing the last
  // attachment returns to a Skill draft whose text is one value.
  assert.deepEqual(draftWithoutSkill(chosen), { ...chosen, skill: null });
  const back = draftWithoutAttachments(chosen, false);
  assert.equal(back.kind, "skill");
  assert.deepEqual(back.argumentValues, ["Explain the chart"]);
  assert.equal("attachmentsReloadRequired" in back, false);
  assert.equal(
    draftWithoutAttachments(chosen, true).attachmentsReloadRequired,
    true,
  );
  assert.deepEqual(draftWithoutAttachments(imageDraft, false), {
    kind: "text",
    quotes: [],
    text: "/review",
  });
});

test("a Skill selected with attachments follows the catalog without checking arguments", () => {
  const draft = {
    kind: "multimodal",
    quotes: [],
    text: "Summarize",
    attachments: [
      {
        token: "a".repeat(48),
        kind: "file",
        displayName: "notes.txt",
        sizeBytes: "4",
      },
    ],
    skill: {
      skillId: "workspace.review",
      skillPolicyKey: "review",
      invocationName: "review",
      displayName: "Review changes",
      catalogRevision: "17",
      selectionRevision: "3",
      argumentNames: ["target"],
      maxValues: 2,
    },
  };
  assert.equal(draftSkillProblem(draft, catalog), null);
  assert.equal(isSkillDraftCurrent(draft, catalog), true);
  const changed = {
    ...catalog,
    revision: "18",
    skills: catalog.skills.map((skill) =>
      skill.skillPolicyKey === "review"
        ? {
            ...skill,
            skillId: "workspace.review.v2",
            argumentNames: ["other"],
          }
        : skill,
    ),
  };
  // No argument travels with attachments, so a new definition does not hold
  // the selection back; it binds to the current winner.
  assert.equal(draftSkillProblem(draft, changed), null);
  const bound = reconcileSkillDraft(draft, changed);
  assert.equal(bound.skill.skillId, "workspace.review.v2");
  assert.equal(bound.skill.catalogRevision, "18");
  assert.deepEqual(bound.attachments, draft.attachments);
  const disabled = {
    ...catalog,
    skills: catalog.skills.map((skill) =>
      skill.skillPolicyKey === "review" ? { ...skill, enabled: false } : skill,
    ),
  };
  assert.equal(draftSkillProblem(draft, disabled), "disabled");
  assert.equal(isSkillDraftCurrent(draft, disabled), false);
  assert.equal(draftSkillProblem({ ...draft, skill: null }, disabled), null);
});

test("quotes stay with a draft through every change of its shape and leave with its message", () => {
  const quotes = [
    { source: "assistant", text: "use 8080" },
    { source: "user", text: "keep 3000" },
  ];
  const text = { kind: "text", text: "which one?", quotes };
  const file = {
    token: "a".repeat(48),
    kind: "file",
    displayName: "a.txt",
    sizeBytes: "1",
  };
  const candidate = resolveSlashCandidates({
    input: { query: "review", tail: "which one?", explicitSkill: true },
    commands: [],
    catalog,
    skillsOnly: true,
  })[0];
  const skill = draftWithSkillCandidate(text, candidate);
  const shapes = [
    text,
    skill,
    draftWithAttachments(text, [file]),
    draftWithAttachments(skill, [file]),
    draftWithoutAttachments(draftWithAttachments(text, [file]), true),
    draftWithoutAttachments(draftWithAttachments(skill, [file]), true),
    draftWithoutSkill(skill),
    draftWithoutSkill(draftWithAttachments(skill, [file])),
    reconcileSkillDraft(skill, { ...catalog, revision: "18" }),
    reviewSkillDraft(skill, catalog),
  ];
  assert.deepEqual(
    shapes.map((draft) => draft.kind),
    [
      "text",
      "skill",
      "multimodal",
      "multimodal",
      "text",
      "skill",
      "text",
      "multimodal",
      "skill",
      "skill",
    ],
  );
  for (const draft of shapes) {
    assert.deepEqual(draft.quotes, quotes);
    assert.deepEqual(composerDraftToRunInput(draft).quotes, quotes);
  }
  // Without any the message says nothing of quotes.
  assert.ok(
    !("quotes" in composerDraftToRunInput({ ...text, quotes: [] })),
    "no quotes key",
  );
});

test("a draft that only quotes is kept but is no message, and quotes count toward its limits", () => {
  const quote = { source: "assistant", text: "a" };
  const only = { kind: "text", text: " ", quotes: [quote] };
  assert.equal(composerDraftHasContent(only), false);
  assert.equal(composerDraftUnsent(only), true);
  assert.equal(composerInsertsQueued(only), false);
  assert.equal(composerInsertsQueued({ ...only, quotes: [] }), true);

  const within = (draft) => composerDraftWithinLimits(draft);
  assert.equal(within({ ...only, quotes: Array(8).fill(quote) }), true);
  assert.equal(within({ ...only, quotes: Array(9).fill(quote) }), false);
  const long = (bytes) => ({
    ...only,
    text: "x",
    quotes: [{ source: "assistant", text: "a".repeat(bytes) }],
  });
  // One text of 256 KiB once the quote is marked and headed.
  assert.equal(within(long(256 * 1024 - 1 - 256 - 64 - 3)), true);
  assert.equal(within(long(256 * 1024 - 1 - 256 - 64 - 2)), false);
  const lines = "a\n".repeat(60 * 1024);
  assert.equal(within({ ...long(1), text: lines }), true);
  assert.equal(
    within({ ...only, quotes: [{ source: "user", text: lines }] }),
    false,
  );
});

test("quotes are added after the draft's own, all of them or none", () => {
  const quote = (text) => ({ source: "assistant", text });
  const skill = {
    kind: "skill",
    quotes: [quote("a")],
    skillId: "builtin.review",
    skillPolicyKey: "review",
    invocationName: "review",
    displayName: "Review",
    catalogRevision: "4",
    selectionRevision: "1",
    argumentNames: [],
    argumentValues: ["src"],
    maxValues: 1,
  };
  assert.deepEqual(draftWithQuotes(skill, [quote("b"), quote("c")]), {
    draft: { ...skill, quotes: ["a", "b", "c"].map(quote) },
  });
  const full = {
    kind: "text",
    text: "",
    quotes: Array.from({ length: 7 }, () => quote("x")),
  };
  assert.equal(draftWithQuotes(full, [quote("y")]).draft.quotes.length, 8);
  assert.deepEqual(draftWithQuotes(full, [quote("y"), quote("z")]), {
    refused: "too_many",
  });
  const typed = { kind: "text", text: "why?", quotes: [] };
  assert.deepEqual(draftWithQuotes(typed, [quote("x".repeat(256 * 1024))]), {
    refused: "too_long",
  });
  assert.ok(draftWithQuotes(typed, [quote("x".repeat(200 * 1024))]).draft);
});

test("beside the goal's tag any words are the goal, and only the typed command is one", () => {
  const sent = (draft) => parseGoalCommand(draft);
  for (const goal of [
    "Set up a meeting",
    "clear",
    "edit the report",
    "status",
    "a\nb",
  ]) {
    const draft = withGoalWords(goalTagText, goal);
    assert.equal(goalWords(draft), goal);
    assert.deepEqual(sent(draft), { kind: "set", text: `/goal ${goal}` });
    // The message says the same goal, and comes back as the draft of it.
    assert.equal(sentGoal(`/goal ${goal}`), goal);
    assert.deepEqual(sent(sentTextDraft(`/goal ${goal}`)), sent(draft));
    assert.equal(goalWords(sentTextDraft(`/goal ${goal}`)), goal);
  }
  // Typed, it still does what it says, also a word at a time.
  const typed = (words) => withGoalWords("/goal ", words);
  assert.equal(sent(typed("stop")).kind, "end");
  assert.equal(goalWords(typed("Set ")), "Set ");
  assert.equal(sent(typed("Set up")).text, "/goal Set up");
  assert.equal(goalWords("/goal"), null);
  assert.equal(goalWords("/goals x"), null);
  for (const text of ["hello", "/goal", "see /goal x"]) {
    assert.equal(sentGoal(text), null);
    assert.equal(sentTextDraft(text), text);
    assert.equal(withGoalWords(text, "x"), "x");
  }
  assert.equal(sentTextDraft("/goal Sum up"), "/goal Sum up");
});

test("/goal is read in one place: what sets a goal, what acts on it, and what MetaWork has nothing for", () => {
  const read = (text) => parseGoalCommand(text);
  for (const [text, goal] of [
    ["/goal 把 80 份合同逐份摘成一张表", "把 80 份合同逐份摘成一张表"],
    ["  /GOAL   Sum up\n every file \n", "Sum up\n every file"],
    ["/goal set 目标", "目标"],
    ["/goal SET sum up", "sum up"],
    // Words that begin like a command are the goal itself.
    ["/goal 运行报表整理", "运行报表整理"],
    ["/goal stop the leak", "stop the leak"],
    ["/goal clear out the inbox", "clear out the inbox"],
    ["/goal complete the report", "complete the report"],
    ["/goal run the report every page", "run the report every page"],
    ["/goal run 5 checks", "run 5 checks"],
    ["/goal resume writing", "resume writing"],
    ["/goal status report for May", "status report for May"],
    ["/goal view and compare both", "view and compare both"],
    ["/goal help me plan", "help me plan"],
    ["/goal block out the week", "block out the week"],
    ["/goal budget for next year", "budget for next year"],
    ["/goal editorial plan", "editorial plan"],
    ["/goal settle the accounts", "settle the accounts"],
    [`/goal ${"字".repeat(4000)}`, "字".repeat(4000)],
  ])
    assert.deepEqual(read(text), { kind: "set", text: `/goal ${goal}` });
  for (const [kind, texts] of [
    ["end", ["/goal stop", " /Goal  CLEAR ", "/goal complete\n"]],
    ["resume", ["/goal run", "/goal Resume "]],
    ["empty", ["/goal", "/goal  ", "/GOAL\n", "/goal set", "/goal set  "]],
    ["too_long", [`/goal ${"😀".repeat(4001)}`]],
    [
      "unsupported",
      [
        ...["view", "status", "help", "pause", "blocked", "block"],
        ...["edit", "edit 新的目标", "budget", "budget 200k", "budget none"],
        ...["run 5", "RUN 12 "],
      ].map((command) => `/goal ${command}`),
    ],
  ])
    for (const text of texts) assert.deepEqual(read(text), { kind }, text);
  for (const text of ["", "goal x", "/goals x", "/goal目标", "see /goal x"])
    assert.equal(read(text), null, text);
});

test("only a /goal that sets one is sent, in the one form the Host reads, and with what goes along", () => {
  const quotes = [{ source: "assistant", text: "use 8080" }];
  const draft = (text) => ({ kind: "text", quotes, text });
  assert.deepEqual(composerDraftToRunInput(draft(" /Goal set  sum up ")), {
    kind: "text",
    text: "/goal sum up",
    quotes,
  });
  const file = {
    token: "a".repeat(48),
    kind: "file",
    displayName: "a.txt",
    sizeBytes: "1",
  };
  const withFile = draftWithAttachments(draft("/goal set sum up"), [file]);
  assert.equal(composerDraftToRunInput(withFile).text, "/goal sum up");
  // With a Skill the words are the Skill's, whatever they are.
  const chosen = {
    ...withFile,
    skill: { skillId: "s", catalogRevision: "1", selectionRevision: "1" },
  };
  assert.equal(composerDraftToRunInput(chosen).text, "/goal set sum up");
  for (const text of ["/goal", "/goal stop", "/goal run", "/goal status"]) {
    assert.equal(composerDraftToRunInput(draft(text)), null);
    assert.equal(composerDraftToRunInput({ ...withFile, text }), null);
  }
  // The menu names the command until the goal follows, files or not.
  const menu = (text, skillsOnly) => {
    const input = parseSlashInput(text);
    return (
      input &&
      resolveSlashCandidates({
        input,
        commands: resolveSlashCommandStates({
          newTaskDraftActive: true,
          bridgeUnavailable: false,
          taskMutationDisabled: false,
          task: null,
        }),
        catalog,
        skillsOnly,
      }).map((candidate) => candidate.key)
    );
  };
  assert.deepEqual(menu("/go", false), ["command:goal"]);
  assert.deepEqual(menu("/goal", true), ["command:goal"]);
  assert.equal(menu("/goal ", false), null);
  assert.equal(menu("/goal sum up", false), null);
});
