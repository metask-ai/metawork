import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import {
  conversationFileReferable,
  conversationFiles,
  replyMentions,
} from "../frontend/src/app/conversation-files.ts";
import {
  composerDraftToRunInput,
  draftWithAttachments,
} from "../frontend/src/features/composer/slash.ts";

test("conversation file choices keep same-name uploads distinct and deduplicate a workspace output", () => {
  const upload = {
    kind: "file",
    displayName: "报价单.xlsx",
    sizeBytes: "12",
    redacted: false,
    canReference: true,
  };
  function run(id) {
    return {
      id,
      submittedAtUnixMs: id,
      output: {
        commentary: [],
        response: "Use reports/quote.xlsx and elsewhere.txt",
        responseKind: "final",
      },
      submission: null,
      input: { kind: "multimodal", redacted: false, attachments: [upload] },
      outputs: [
        { id: "o", displayPath: "reports/quote.xlsx", redacted: false },
      ],
      fileReferences: {
        links: [
          {
            id: "r",
            displayPath: "reports/quote.xlsx",
            path: "reports/quote.xlsx",
          },
          // Read outside the Workspace: the text names it, and opens nothing.
          { id: "e", displayPath: "elsewhere.txt", path: "" },
        ],
      },
    };
  }
  const task = { id: "3", runs: [run("1"), run("2")], inputSubmissions: [] };
  task.runs[1].fileReferences.links.push({
    id: "hidden",
    displayPath: "never-mentioned.txt",
    path: "never-mentioned.txt",
  });
  const files = conversationFiles(task);
  assert.equal(files.length, 3);
  assert.deepEqual(
    files.filter((f) => f.path).map((f) => f.path),
    ["reports/quote.xlsx"],
  );
  assert.deepEqual(
    files.filter((f) => !f.path).map((f) => f.source.attachment.message.runId),
    ["2", "1"],
  );
  const old = { ...upload, canReference: undefined };
  task.runs[0].input.attachments = [
    old,
    { ...upload, redacted: true },
    { ...upload, referenced: true },
  ];
  assert.equal(conversationFiles(task).filter((f) => !f.available).length, 1);
  assert.equal(conversationFiles(task).length, 3);
});
test("the picker offers an output of a Run outside the loaded history by its identity", () => {
  const output = (id, displayPath, kind, redacted = false) => ({
    id,
    runId: "5",
    displayPath,
    kind,
    anchor: null,
    sizeBytes: "1",
    redacted,
  });
  const task = {
    id: "3",
    inputSubmissions: [],
    runs: [],
    conversationOutputs: [
      output("0a".repeat(16), "generated-images/early.png", "image"),
      output("0b".repeat(16), "", "video", true),
    ],
  };
  const files = conversationFiles(task);
  assert.deepEqual(
    files.map((f) => [f.path, f.source.target]),
    [
      [
        "generated-images/early.png",
        {
          kind: "output",
          taskId: "3",
          runId: "5",
          outputId: "0a".repeat(16),
        },
      ],
    ],
  );
  const draft = {
    allowed: true,
    task,
    workspaces: [],
    current: true,
    scope: "task:3",
  };
  assert.equal(conversationFileReferable(files[0], draft), true);
  // Once the Host no longer lists it, the offer is gone.
  assert.equal(
    conversationFileReferable(files[0], {
      ...draft,
      task: { ...task, conversationOutputs: [] },
    }),
    false,
  );
});
test("referencing a file adds the same attachment input as picking one and preserves the instruction", () => {
  const file = {
    token: "ready",
    kind: "file",
    sizeBytes: "12",
    displayName: "quote.xlsx",
    reference: { key: "stable", detail: "reports/quote.xlsx" },
  };
  const draft = draftWithAttachments(
    { kind: "text", quotes: [], text: "Calculate the tax" },
    [file],
  );
  assert.deepEqual(composerDraftToRunInput(draft), {
    kind: "multimodal",
    attachmentTokens: ["ready"],
    skill: null,
    text: "Calculate the tax",
  });
});

test("only reply links inside the task workspace enter the picker", () => {
  const task = {
    id: "3",
    inputSubmissions: [],
    runs: [
      {
        id: "1",
        submittedAtUnixMs: null,
        outputs: [],
        input: { kind: "text" },
        output: {
          commentary: [],
          responseKind: "final",
          response:
            "[PDF](reports/one.pdf) [External](https://example.org/doc.pdf) [Outside](../private.pdf)",
        },
      },
    ],
  };
  const files = conversationFiles(task, {
    id: "2",
    epoch: "1",
    canonicalRoot: "/project",
  });
  assert.deepEqual(
    files.map((f) => f.path),
    ["reports/one.pdf"],
  );
  assert.equal(files[0].source.target.kind, "workspace");
});

test("the picker lists a renamed output once, and no other file for the name its reply uses", () => {
  const renamed = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/renamed-outputs.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  const [first] = renamed["7"];
  const listed = (
    outputs,
    response = "`report.md` [again](report.md) [notes](notes.md)",
    path = "report.md",
  ) =>
    conversationFiles(
      {
        id: "3",
        inputSubmissions: [],
        runs: [
          {
            id: "7",
            submittedAtUnixMs: null,
            outputs,
            input: { kind: "text" },
            output: {
              commentary: [],
              responseKind: "final",
              response,
            },
            fileReferences: {
              links: [
                { id: "ref", title: "report.md", displayPath: path, path },
              ],
              linksComplete: true,
            },
          },
        ],
      },
      { id: "2", epoch: "1", canonicalRoot: "/project" },
    ).map((file) => [file.path, file.source.target.kind]);
  assert.deepEqual(listed([first]), [
    ["report-v1.md", "output"],
    ["notes.md", "workspace"],
  ]);
  // A path is not another file's short name, an output's or not.
  assert.deepEqual(listed([first], "[report](report.md)", "sub/report.md"), [
    ["report-v1.md", "output"],
  ]);
  assert.deepEqual(listed([], "[report](report.md#top)", "sub/report.md"), [
    ["report.md", "workspace"],
  ]);
});

test("a conversation file joins only the draft of its own Task", () => {
  const upload = {
    key: "upload",
    name: "quote.xlsx",
    time: null,
    available: true,
    source: {
      kind: "message_file",
      attachment: {
        kind: "messageAttachment",
        taskId: "3",
        message: { kind: "run", runId: "7" },
        index: 0,
      },
    },
  };
  const draft = {
    allowed: true,
    task: { id: "3" },
    workspaces: [],
    current: true,
    scope: "task:3",
  };
  assert.equal(conversationFileReferable(upload, draft), true);
  // Another Task is open now: its draft never receives this Task's file.
  assert.equal(
    conversationFileReferable(upload, {
      ...draft,
      task: { id: "4" },
      scope: "task:4",
    }),
    false,
  );
  assert.equal(
    conversationFileReferable(upload, { ...draft, scope: "task:4" }),
    false,
  );
  for (const change of [{ allowed: false }, { current: false }, { task: null }])
    assert.equal(
      conversationFileReferable(upload, { ...draft, ...change }),
      false,
    );
  assert.equal(
    conversationFileReferable({ ...upload, available: false }, draft),
    false,
  );
});

test("a reply is parsed for file mentions again only when its text or names change", () => {
  const reply = (response) => ({
    id: "7",
    output: { commentary: [], response, responseKind: "final" },
  });
  const aliases = new Map([["reports/q.xlsx", { id: "r" }]]);
  const first = replyMentions("3", reply("See reports/q.xlsx"), aliases, true);
  assert.deepEqual(first, [["reference", "reports/q.xlsx"]]);
  // The next snapshot delivers the same reply as new objects.
  assert.equal(
    replyMentions("3", reply("See reports/q.xlsx"), new Map(aliases), true),
    first,
  );
  assert.notEqual(
    replyMentions("3", reply("See reports/q.xlsx again"), aliases, true),
    first,
  );
  assert.deepEqual(
    replyMentions("3", reply("See reports/q.xlsx"), new Map(), true),
    [],
  );
  // Another Task starts afresh.
  const other = replyMentions("4", reply("See reports/q.xlsx"), aliases, true);
  assert.deepEqual(other, first);
  assert.notEqual(other, first);
});

test("a file named after a bare URL in a Chinese sentence is a mention of it", () => {
  const reply = {
    id: "8",
    output: {
      commentary: [],
      response:
        "说明见https://example.com/a，reports/q.xlsx。[https://example.com/b，“（终稿，已审）.docx”",
      responseKind: "final",
    },
  };
  const aliases = new Map([
    ["reports/q.xlsx", { id: "r" }],
    ["（终稿，已审）.docx", { id: "s" }],
  ]);
  assert.deepEqual(replyMentions("5", reply, aliases, true), [
    ["reference", "reports/q.xlsx"],
    ["reference", "（终稿，已审）.docx"],
  ]);
});
