import type { Parent, Root, RootContent, Text } from "mdast";
import type { Extension as FromMarkdownExtension } from "mdast-util-from-markdown";
import type {
  Code,
  Construct,
  Effects,
  Extension as SyntaxExtension,
  State,
} from "micromark-util-types";
import remarkCjkFriendly from "remark-cjk-friendly/parseOnly";
import remarkCjkFriendlyStrikethrough from "remark-cjk-friendly-gfm-strikethrough/parseOnly";
import remarkGfm from "remark-gfm";
import remarkMath from "remark-math";
import type { PluggableList, Processor } from "unified";

// Markdown finds the end of a bare URL, and of `**`, by the space that follows
// it. Chinese puts none there, so the rules below also accept its punctuation.

type Transform = NonNullable<FromMarkdownExtension["transforms"]>[number];

// ASCII punctuation is left to GFM, which already knows when it ends a URL.
function endsUrl(code: Code): boolean {
  return (
    code !== null && code > 127 && /\p{P}/u.test(String.fromCharCode(code))
  );
}

/// Runs a GFM URL construct as if the text ended where `endsUrl` says, so GFM's
/// own rules decide the rest: `**` or `.` before that point is not in the URL.
/// Only the construct sees that end. Whatever goes back to micromark gets the
/// real character, which its development build asserts.
function endingAtPunctuation(construct: Construct): Construct {
  return {
    ...construct,
    tokenize(effects, ok, nok) {
      let code: Code = null;
      let left = false;
      // Calls into micromark, whose next state is then its own.
      const leave =
        (state: State): State =>
        () => {
          const next = state(code);
          left = true;
          return next;
        };
      // Calls into the GFM construct, and stays around its next state.
      const read =
        (state: State): State =>
        (real) => {
          code = real;
          left = false;
          const next = state(endsUrl(real) ? null : real);
          return left || !next ? next : read(next);
        };
      const nested =
        (run: Effects["check"]): Effects["check"] =>
        (part, onOk, onNok) =>
          leave(
            run(
              endingAtPunctuation(part as Construct),
              read(onOk),
              onNok && read(onNok),
            ),
          );
      return read(
        construct.tokenize.call(
          this,
          {
            ...effects,
            attempt: nested(effects.attempt),
            check: nested(effects.check),
          },
          leave(ok),
          leave(nok),
        ),
      );
    },
  };
}

// A URL up to white space or to what `endsUrl` accepts. The two character
// classes must not overlap, or a long run would backtrack.
const urlRun = /(?:https?:\/\/|www\.)(?:[!-~]|[^\0-\x7f\s\p{P}])*/giu;

function cutAfterUrls(value: string): string[] {
  const pieces: string[] = [];
  let start = 0;
  for (const match of value.matchAll(urlRun)) {
    const end = match.index + match[0].length;
    if (end === value.length || !endsUrl(value.charCodeAt(end))) continue;
    pieces.push(value.slice(start, end));
    start = end;
  }
  pieces.push(value.slice(start));
  return pieces;
}

/// GFM looks for URLs a second time, in the text its constructs passed over:
/// after an unmatched `[`, or `www.` after Chinese punctuation. That search
/// reads one text node at a time, so it gets the text in nodes that end where
/// a URL does.
function linkingCutText(link: Transform): Transform {
  function linked(node: Text): RootContent[] {
    const pieces = cutAfterUrls(node.value);
    if (pieces.length === 1) return [node];
    const part: Root = {
      type: "root",
      children: pieces.map((value) => ({ type: "text", value })),
    };
    link(part);
    // Text stays in one node, where a file name can still be recognized.
    const joined: RootContent[] = [];
    for (const child of part.children) {
      const last = joined.at(-1);
      if (child.type === "text" && last?.type === "text")
        last.value += child.value;
      else joined.push(child);
    }
    return joined.length === 1 ? [node] : joined;
  }
  function visit(parent: Parent): void {
    parent.children = parent.children.flatMap((node) => {
      if (node.type === "text") return linked(node);
      if (
        "children" in node &&
        node.type !== "link" &&
        node.type !== "linkReference"
      )
        visit(node);
      return [node];
    });
  }
  return (tree) => {
    visit(tree);
    return link(tree);
  };
}

/// GFM, except that a bare URL also ends at non-ASCII punctuation, and one `~`
/// is a character: Chinese writes ranges with it, as in `3~5天`.
function remarkGfmForChinese(this: Processor): void {
  remarkGfm.call(this, { singleTilde: false });
  // Both were created by the call above, so changing them reaches no other
  // user of the library.
  const data = this.data();
  const syntax = data.micromarkExtensions?.at(-1) as SyntaxExtension;
  const nodes = data.fromMarkdownExtensions?.at(-1) as FromMarkdownExtension[];
  const text = syntax.text as Record<string, Construct[]>;
  for (const [code, constructs] of Object.entries(text))
    text[code] = constructs.map((construct) =>
      construct.name === "protocolAutolink" || construct.name === "wwwAutolink"
        ? endingAtPunctuation(construct)
        : construct,
    );
  for (const extension of nodes)
    if (extension.enter?.literalAutolink)
      extension.transforms = extension.transforms?.map(linkingCutText);
}

/// The Markdown every reader in the app uses: what is shown, what is copied,
/// and what a reply is searched for.
export const markdownSyntax: PluggableList = [
  // What comes later is tried first: an address may start with `_`, so GFM's
  // email rule stays ahead of emphasis, as it is without this plugin.
  remarkCjkFriendly,
  remarkGfmForChinese,
  [remarkCjkFriendlyStrikethrough, { singleTilde: false }],
  // Only `$$…$$` is a formula. Single-dollar text math would read ordinary
  // prose such as "costs $5 and $7" as one, and swallow both amounts.
  [remarkMath, { singleDollarTextMath: false }],
];
