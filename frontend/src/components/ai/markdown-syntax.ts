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
// it. Chinese puts none there, so the rules below also accept what it does put.

type Transform = NonNullable<FromMarkdownExtension["transforms"]>[number];

// Punctuation, and the full-width symbols Chinese uses as such: `～`, `｜`. Not
// the middle dot, hyphens and en dash, which article addresses contain, as in
// `/wiki/列奥纳多·达·芬奇`. ASCII is left to GFM, which knows when it ends a URL.
const urlEnd =
  /(?![\0-\x7f\u00b7\u2010-\u2013])\p{P}|(?=[\uff00-\uffef])\p{S}/u;

function endsUrl(code: Code): boolean {
  return code !== null && code > 127 && urlEnd.test(String.fromCharCode(code));
}

const asterisk = 42;
const tilde = 126;

/// Runs a GFM URL construct as if the text ended where a URL in Chinese text
/// does, so GFM's own rules decide the rest: `**` or `.` before that point is
/// not in the URL. That is at what `endsUrl` accepts, and at any non-ASCII
/// character after `*` or `~~`, which close there: `**https://example.com**即可`.
/// Only the construct sees that end. Whatever goes back to micromark gets the
/// real character, which its development build asserts.
function endingInChinese(construct: Construct): Construct {
  return {
    ...construct,
    tokenize(effects, ok, nok) {
      let code: Code = null;
      let left = false;
      let last: Code = null;
      let beforeLast: Code = null;
      const ended = (next: Code) =>
        endsUrl(next) ||
        (next !== null &&
          next > 127 &&
          (last === asterisk || (last === tilde && beforeLast === tilde)));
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
          const next = state(ended(real) ? null : real);
          return left || !next ? next : read(next);
        };
      const nested =
        (run: Effects["check"]): Effects["check"] =>
        (part, onOk, onNok) =>
          leave(
            run(
              endingInChinese(part as Construct),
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
            consume(next) {
              beforeLast = last;
              last = next;
              effects.consume(next);
            },
          },
          leave(ok),
          leave(nok),
        ),
      );
    },
  };
}

// A URL up to white space or to where `endingInChinese` ends it. No two
// alternatives may match the same text, or a long run would backtrack.
const urlRun = new RegExp(
  "(?:https?://|www\\.)(?:" +
    [
      "[!-)+-}]",
      "\\*+(?![*]|[^\\0-\\x7f])",
      "~(?!~)",
      "~~+(?!~|[^\\0-\\x7f])",
      `(?!${urlEnd.source})[^\\0-\\x7f\\s]`,
    ].join("|") +
    ")*",
  "giu",
);

function cutAfterUrls(value: string): string[] {
  const pieces: string[] = [];
  let start = 0;
  for (const match of value.matchAll(urlRun)) {
    let end = match.index + match[0].length;
    const next = value.codePointAt(end);
    // After ASCII, other than a marker that closes, GFM needs no help.
    if (
      next === undefined ||
      (next < 128 && next !== asterisk && next !== tilde)
    )
      continue;
    // GFM's constructs leave these out of a URL that ends here; its second
    // search would not.
    while ("*_~".includes(value[end - 1])) end -= 1;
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

/// GFM, except that a bare URL ends where Chinese text goes on, and one `~` is a
/// character: Chinese writes ranges with it, as in `3~5天`.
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
        ? endingInChinese(construct)
        : construct,
    );
  for (const extension of nodes)
    if (extension.enter?.literalAutolink)
      extension.transforms = extension.transforms?.map(linkingCutText);
}

/// `<br>` is the only way to break a line inside a table cell. No other HTML is
/// shown.
function remarkLineBreaks() {
  function visit(parent: Parent): void {
    parent.children.forEach((node, index) => {
      if (node.type === "html" && /^<br\s*\/?>$/i.test(node.value))
        parent.children[index] = { type: "break" };
      else if ("children" in node) visit(node);
    });
  }
  return (tree: Root) => visit(tree);
}

/// Chat shows a line where one was typed. A file keeps Markdown's own rule: its
/// lines may be wrapped by hand.
export function remarkTypedLines() {
  function visit(parent: Parent): void {
    parent.children = parent.children.flatMap((node) => {
      if ("children" in node) visit(node);
      if (node.type !== "text") return [node];
      const lines = node.value.split(/\r\n|\n|\r/);
      if (lines.length === 1) return [node];
      return lines.flatMap((value, index): RootContent[] => [
        ...(index ? [{ type: "break" } as const] : []),
        { type: "text", value },
      ]);
    });
  }
  return (tree: Root) => visit(tree);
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
  remarkLineBreaks,
];
