import type {
  RunProcessPage,
  RunView,
  ToolView,
  ViewScope,
  AppSnapshot,
} from "../../contracts/contracts.ts";

type Block =
  | { type: "text"; text: string }
  | { type: "tool_use"; id: string; name: string; input: string }
  | {
      type: "tool_result";
      tool_use_id: string;
      content: string;
      is_error: boolean;
    };
type Message = { role: "user" | "assistant"; blocks: Block[] };

export type ToolReader = (
  taskId: string,
  runId: string,
  afterOrder: string,
) => Promise<RunProcessPage>;

async function readTools(
  read: ToolReader,
  taskId: string,
  runId: string,
): Promise<ToolView[]> {
  const tools: ToolView[] = [];
  let cursor = "0";
  for (;;) {
    const page = await read(taskId, runId, cursor);
    if (page.state === "missing") return tools;
    tools.push(
      ...page.entries.filter((entry): entry is ToolView => "id" in entry),
    );
    if (page.nextAfterOrder === null) return tools;
    cursor = page.nextAfterOrder;
  }
}

export type SnapshotReader = (scope: ViewScope) => Promise<AppSnapshot>;

function taskScope(taskId: string, beforeRunId: string | null): ViewScope {
  return {
    taskId,
    beforeRunId,
    runLimit: 4,
    management: "none",
    search: false,
    searchQuery: "",
    searchCursor: null,
    receipts: [],
  };
}

/**
 * Every Run of the Task in manifest order, whatever the reader has loaded:
 * the latest page names the manifest, then earlier pages are read until each
 * Run is present. A changed security or history epoch fails the read rather
 * than mixing two histories.
 */
async function readAllRuns(read: SnapshotReader, taskId: string) {
  const latest = await read(taskScope(taskId, null));
  const page = latest.taskPage;
  if (page?.task.id !== taskId) throw new Error("Task history unavailable");
  const manifest = page.runManifest.map((run) => run.id);
  const runs = new Map(page.task.runs.map((run) => [run.id, run]));
  while (runs.size < manifest.length) {
    const oldest = manifest.findIndex((id) => runs.has(id));
    const beforeRunId = manifest[oldest];
    if (oldest <= 0 || !beforeRunId)
      throw new Error("Task history page missing");
    const next = await read(taskScope(taskId, beforeRunId));
    if (
      next.securityEpoch !== latest.securityEpoch ||
      next.historyEpoch !== latest.historyEpoch ||
      next.historyPage?.beforeRunId !== beforeRunId
    )
      throw new Error("Task history changed during read");
    const before = runs.size;
    for (const run of next.historyPage.runs)
      if (manifest.includes(run.id)) runs.set(run.id, run);
    if (runs.size === before) throw new Error("Task history made no progress");
  }
  return manifest.map((id) => runs.get(id)!);
}

function inputText(run: RunView) {
  const input = run.input;
  switch (input.kind) {
    case "text":
      return input.text;
    case "skill":
      return [`/${input.invocationName}`, ...input.argumentValues].join(" ");
    case "multimodal":
      return [
        input.skill ? `/${input.skill.invocationName}` : null,
        input.text,
        ...input.attachments.map(
          (item) => `[${item.kind}: ${item.displayName}]`,
        ),
      ]
        .filter((part) => part)
        .join("\n");
  }
}

function text(value: string): Block[] {
  return value.trim() ? [{ type: "text", text: value }] : [];
}

export const transcriptPreviewCharacters = 200_000;
const previewTurns = 5;

export type TranscriptExcerpt = {
  text: string;
  first: number;
  last: number;
  total: number;
};

/**
 * The Task's conversation as the metacodes transcript the feedback service
 * renders: one `{role, blocks}` per line. It is built from what the Host
 * already projects, so credentials are redacted the same way as on screen.
 */
export async function buildTranscript(
  taskId: string,
  readSnapshot: SnapshotReader,
  read: ToolReader,
  previewThroughRunId?: string,
) {
  const runs = await readAllRuns(readSnapshot, taskId);
  const last =
    previewThroughRunId === undefined
      ? runs.length
      : runs.findIndex((run) => run.id === previewThroughRunId) + 1;
  if (previewThroughRunId !== undefined && !last)
    throw new Error("Reported run unavailable");

  // A Run can contribute several user and assistant lines, including tool results.
  const turns: string[] = [];
  for (const run of runs) {
    const messages: Message[] = [];
    messages.push({ role: "user", blocks: text(inputText(run)) });
    for (const input of run.additionalInputs)
      if (input.state === "adopted")
        messages.push({ role: "user", blocks: text(input.text) });
    const tools =
      run.toolLog.count === "0" ? [] : await readTools(read, taskId, run.id);
    const assistant: Block[] = run.output.commentary.flatMap(text);
    for (const tool of tools)
      assistant.push({
        type: "tool_use",
        id: tool.id,
        name: tool.name,
        input: tool.input,
      });
    if (assistant.length)
      messages.push({ role: "assistant", blocks: assistant });
    if (tools.length)
      messages.push({
        role: "user",
        blocks: tools.map((tool) => ({
          type: "tool_result",
          tool_use_id: tool.id,
          content: tool.errorDetail ?? tool.content,
          is_error: tool.isError,
        })),
      });
    const response = text(run.output.response || run.output.provisional);
    if (response.length) messages.push({ role: "assistant", blocks: response });
    turns.push(
      messages
        .filter((message) => message.blocks.length)
        .map((message) => JSON.stringify(message) + "\n")
        .join(""),
    );
  }

  // Keep the selected Run even if it alone needs clipping in the preview.
  let start = Math.max(0, last - 1);
  let length = turns[start]?.length ?? 0;
  while (start > 0 && last - start < previewTurns) {
    const previous = turns[start - 1]!;
    if (length + previous.length > transcriptPreviewCharacters) break;
    length += previous.length;
    start--;
  }
  const excerpt: TranscriptExcerpt = {
    text: turns.slice(start, last).join(""),
    first: start + 1,
    last,
    total: turns.length,
  };
  return { text: turns.join(""), excerpt };
}
