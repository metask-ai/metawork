import type { MessageQuote } from "../../contracts/message-quotes.ts";

/**
 * What a selection in the conversation quotes. Text that may be quoted says
 * whose it is with `data-quote-source`: the parts of a reply, the user's own
 * messages, and the quotes a sent message already shows. Everything else, the
 * steps of a Run above all, is not quoted.
 */
const quotable = "[data-quote-source]";
/** Text shown with its own line breaks and spaces. */
const verbatim = "pre, [data-quote-verbatim]";
const blocks = new Set(
  "ADDRESS ARTICLE ASIDE BLOCKQUOTE DD DIV DL DT FIGCAPTION FIGURE FOOTER H1 H2 H3 H4 H5 H6 HEADER HR MAIN NAV OL P PRE SECTION TABLE UL".split(
    " ",
  ),
);

function isElement(node: Node): node is Element {
  return node.nodeType === 1;
}

/** The part of a text node inside the range. */
function selectedText(range: Range, node: Text) {
  if (!range.intersectsNode(node)) return "";
  return node.data.slice(
    node === range.startContainer ? range.startOffset : 0,
    node === range.endContainer ? range.endOffset : node.data.length,
  );
}

function textNodes(root: Node) {
  const nodes: Text[] = [];
  const walker = root.ownerDocument!.createTreeWalker(root, 4);
  while (walker.nextNode()) nodes.push(walker.currentNode as Text);
  return nodes;
}

function selects(range: Range, node: Node) {
  return textNodes(node).some((text) => selectedText(range, text) !== "");
}

/** Whether the selection has the first words of `item`. */
function selectsStart(range: Range, item: Element) {
  const first = textNodes(item).find((text) => text.data.trim());
  return (
    first !== undefined &&
    range.comparePoint(first, first.data.search(/\S/)) === 0
  );
}

function listMarker(item: Element) {
  const list = item.parentElement;
  if (list?.tagName !== "OL") return "- ";
  let number = (list as HTMLOListElement).start;
  for (const sibling of list.children) {
    const value = sibling.getAttribute("value");
    if (value !== null && /^-?\d+$/.test(value)) number = Number(value);
    if (sibling === item) break;
    if (sibling.tagName === "LI") number++;
  }
  return `${number}. `;
}

/** Text built block by block, with the breaks between blocks. */
class QuoteWriter {
  text = "";
  private lineBreaks = 0;
  private marker = "";

  /** At least this many line breaks before whatever comes next. */
  break(count: number) {
    // The first block of a list item reads on the item's own line.
    if (this.marker) return;
    this.lineBreaks = Math.max(this.lineBreaks, count);
  }
  /** Written once the item turns out to hold selected text. */
  mark(marker: string) {
    this.marker = marker;
  }
  unmark() {
    this.marker = "";
  }
  write(value: string, keepSpaces: boolean) {
    let next = value;
    if (!keepSpaces) {
      next = next.replace(/[ \t\r\n]+/g, " ");
      if (this.atLineStart()) next = next.replace(/^ /, "");
    }
    if (!next) return;
    if (this.lineBreaks) {
      this.text = this.text.replace(/[ \t]+$/, "");
      if (this.text) this.text += "\n".repeat(this.lineBreaks);
      this.lineBreaks = 0;
    }
    this.text += this.marker + next;
    this.marker = "";
  }
  private atLineStart() {
    return (
      this.lineBreaks > 0 || this.marker !== "" || /(^|[\n ])$/.test(this.text)
    );
  }
}

function writeChildren(range: Range, node: Node, writer: QuoteWriter) {
  for (const child of node.childNodes) writeNode(range, child, writer);
}

function writeNode(range: Range, node: Node, writer: QuoteWriter) {
  if (node.nodeType === 3) {
    const text = selectedText(range, node as Text);
    if (text)
      writer.write(text, node.parentElement?.closest(verbatim) !== null);
    return;
  }
  if (!isElement(node) || !range.intersectsNode(node)) return;
  // A file link reads as its name; every other button acts on the text.
  if (
    node.matches(
      'button:not(.ai-markdown-reference), [aria-hidden="true"], script, style',
    )
  )
    return;
  const tag = node.tagName.toUpperCase();
  if (tag === "BR") {
    writer.write("\n", true);
    return;
  }
  if (tag === "INPUT") {
    const input = node as HTMLInputElement;
    if (input.type === "checkbox")
      writer.write(input.checked ? "[x] " : "[ ] ", true);
    return;
  }
  if (tag === "MATH") {
    // A formula has no text of its own to cut: it is quoted whole, as the
    // source it was written in.
    const source = node.querySelector("annotation")?.textContent;
    if (source && selects(range, node)) writer.write(`$$${source}$$`, true);
    return;
  }
  if (tag === "LI") {
    writer.break(1);
    if (selectsStart(range, node)) {
      const depth = countAncestors(node, "li");
      writer.mark("  ".repeat(depth) + listMarker(node));
    }
    writeChildren(range, node, writer);
    writer.unmark();
    writer.break(1);
    return;
  }
  if (tag === "TR") {
    writer.break(1);
    const cells = [...node.children]
      .filter((cell) => selects(range, cell))
      .map((cell) => {
        const inner = new QuoteWriter();
        writeChildren(range, cell, inner);
        return inner.text.trim();
      });
    if (cells.length) writer.write(cells.join("\t"), true);
    writer.break(1);
    return;
  }
  const block = blocks.has(tag);
  // A list inside an item follows on the next line, not after a blank one.
  const gap = (tag === "UL" || tag === "OL") && node.closest("li") ? 1 : 2;
  if (block) writer.break(gap);
  if (tag === "PRE") {
    const inner = new QuoteWriter();
    writeChildren(range, node, inner);
    writer.write(inner.text.replace(/\n+$/, ""), true);
  } else writeChildren(range, node, writer);
  if (block) writer.break(gap);
}

function countAncestors(node: Element, selector: string) {
  let count = 0;
  for (
    let current = node.parentElement?.closest(selector);
    current;
    current = current.parentElement?.closest(selector)
  )
    count++;
  return count;
}

/** The selected part of one element, as plain text. */
export function selectedQuoteText(range: Range, root: Element) {
  const writer = new QuoteWriter();
  writeChildren(range, root, writer);
  return writer.text.replace(/^\s*\n/, "").trimEnd();
}

/**
 * The quotes a selection makes, in reading order: one for each message it
 * touches. The parts of one reply are one message, whatever steps read
 * between them.
 */
export function quotesFromSelection(
  range: Range,
  conversation: Element,
): MessageQuote[] {
  const quotes: (MessageQuote & { run: Element | null })[] = [];
  for (const element of conversation.querySelectorAll(quotable)) {
    if (!range.intersectsNode(element)) continue;
    const text = selectedQuoteText(range, element);
    if (!text) continue;
    const source = element.getAttribute(
      "data-quote-source",
    ) as MessageQuote["source"];
    const run = element.closest("[data-run-id]");
    const previous = quotes.at(-1);
    if (
      source === "assistant" &&
      previous?.source === "assistant" &&
      run !== null &&
      previous.run === run &&
      !element.closest("[data-quote-card]")
    )
      previous.text += `\n\n${text}`;
    else quotes.push({ source, text, run });
  }
  return quotes.map(({ source, text }) => ({ source, text }));
}

/** The document's selection when it holds text of the conversation. */
export function conversationSelection(conversation: Element): Range | null {
  const selection = conversation.ownerDocument.getSelection();
  if (!selection || selection.isCollapsed || selection.rangeCount === 0)
    return null;
  const range = selection.getRangeAt(0);
  return range.intersectsNode(conversation) && range.toString().trim()
    ? range
    : null;
}

export function sameRange(a: Range, b: Range) {
  return (
    a.startContainer === b.startContainer &&
    a.startOffset === b.startOffset &&
    a.endContainer === b.endContainer &&
    a.endOffset === b.endOffset
  );
}

/** Whether a point lies on the selection, as it is drawn. */
export function rangeContainsPoint(range: Range, x: number, y: number) {
  for (const rect of range.getClientRects())
    if (
      x >= rect.left - 1 &&
      x <= rect.right + 1 &&
      y >= rect.top - 1 &&
      y <= rect.bottom + 1
    )
      return true;
  return false;
}
