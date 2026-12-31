import type { RunInputView, RunView } from "../../contracts/contracts.ts";
import { renderMarkdownForClipboard } from "../../components/ai/Markdown.tsx";
import {
  writePlainClipboard,
  writeRichClipboard,
} from "../../platform/clipboard.ts";

export function responseCopyEligible(
  run: Pick<RunView, "terminal" | "output">,
): boolean {
  return (
    run.terminal !== null &&
    run.output.responseKind !== null &&
    run.output.response.length > 0
  );
}

export async function copyResponseMarkdown(markdown: string): Promise<void> {
  await writeRichClipboard(markdown, () =>
    renderMarkdownForClipboard(markdown),
  );
}

export function runInputClipboardText(input: RunInputView): string {
  switch (input.kind) {
    case "text":
      return input.text;
    case "skill":
      return [`/${input.invocationName}`, ...input.argumentValues].join(" ");
    case "multimodal":
      if (!input.skill) return input.text ?? "";
      return [`/${input.skill.invocationName}`, input.text]
        .filter(Boolean)
        .join(" ");
    case "retry":
    case "goal":
      return "";
  }
}

export function runInputCopyAction(input: RunInputView) {
  const text = runInputClipboardText(input);
  return text ? () => writePlainClipboard(text) : undefined;
}

export async function copyCodeText(value: string): Promise<void> {
  await writePlainClipboard(value);
}
