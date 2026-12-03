import type {
  RunToolsPage,
  RunView,
  TaskView,
  ToolView,
} from "../../bridge/contracts.ts";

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
) => Promise<RunToolsPage>;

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
    tools.push(...page.tools);
    if (page.nextAfterOrder === null) return tools;
    cursor = page.nextAfterOrder;
  }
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

/**
 * The Task's conversation as the metacodes transcript the feedback service
 * renders: one `{role, blocks}` per line. It is built from what the Host
 * already projects, so credentials are redacted the same way as on screen.
 */
export async function buildTranscript(task: TaskView, read: ToolReader) {
  const messages: Message[] = [];
  for (const run of task.runs) {
    messages.push({ role: "user", blocks: text(inputText(run)) });
    for (const input of run.additionalInputs)
      if (input.state === "adopted")
        messages.push({ role: "user", blocks: text(input.text) });
    const tools =
      run.toolLog.count === "0" ? [] : await readTools(read, task.id, run.id);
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
  }
  return messages
    .filter((message) => message.blocks.length)
    .map((message) => JSON.stringify(message) + "\n")
    .join("");
}
