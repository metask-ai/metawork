import {
  useCallback,
  useEffect,
  useRef,
  useState,
  type MouseEvent,
  type RefObject,
} from "react";

import {
  createContextMenuAnchor,
  type ContextMenuAnchor,
} from "../../components/ui/context-menu-anchor.ts";
import { Icon } from "../../components/ui/Icon.tsx";
import { Menu } from "../../components/ui/menu.tsx";
import type { MessageQuote } from "../../contracts/message-quotes.ts";
import { useI18n } from "../../i18n/context.ts";
import { writePlainClipboard } from "../../platform/clipboard.ts";
import {
  conversationSelection,
  quotesFromSelection,
  rangeContainsPoint,
  sameRange,
} from "./quote-selection.ts";

const editable =
  'input, textarea, select, [contenteditable=""], [contenteditable="true"], [contenteditable="plaintext-only"]';

/** Selects what the menu was opened on, if its text is still there. */
function selectAgain(document: Document, range: Range, text: string) {
  const selection = document.getSelection();
  // The text may have been rendered again since; what was chosen then goes.
  if (!selection || range.toString() !== text) return false;
  selection.removeAllRanges();
  selection.addRange(range);
  return true;
}

/** The same as the copy shortcut, on the selection the menu was opened on. */
function copySelection(document: Document, range: Range, text: string) {
  if (selectAgain(document, range, text) && document.execCommand("copy"))
    return;
  void writePlainClipboard(text).catch(() => undefined);
}

/**
 * The menu of selected text in the conversation: add it to the message being
 * written, or copy it. Without a selection there is no menu, and an element
 * with a menu of its own keeps it.
 *
 * Which selection it is about is settled as the button goes down: on macOS
 * the press then selects the word under it, and on Windows a press beside
 * the selection clears it. Both leave another selection than the one the
 * user made, so neither opens a menu.
 */
export function useSelectionQuoteMenu({
  viewport,
  available,
  onAddQuotes,
}: {
  viewport: RefObject<HTMLElement | null>;
  /** Whether the shown Task's Composer takes quotes now. */
  available: boolean;
  onAddQuotes?: (quotes: MessageQuote[]) => void;
}) {
  const { t } = useI18n();
  const pressed = useRef<Range | null>(null);
  const popup = useRef<HTMLDivElement>(null);
  const trigger = useRef<HTMLElement | null>(null);
  const keyboardOpen = useRef(false);
  /** The Composer takes the focus from "add"; anything else gives it back. */
  const added = useRef(false);
  /** A press beside the menu gives no selection back. */
  const pressedOutside = useRef(false);
  const [open, setOpen] = useState(false);
  const [menu, setMenu] = useState<{
    anchor: ContextMenuAnchor;
    range: Range;
    text: string;
    quotes: MessageQuote[];
  } | null>(null);

  const show = useCallback(
    (range: Range, x: number, y: number, keyboard: boolean) => {
      const root = viewport.current;
      if (!root) return;
      const active = root.ownerDocument.activeElement;
      // A press on text focuses what holds it, which no key can reach; given
      // the focus back, that would pass it on to the first link inside.
      trigger.current =
        active instanceof HTMLElement &&
        root.contains(active) &&
        active.tabIndex >= 0
          ? active
          : root;
      keyboardOpen.current = keyboard;
      added.current = false;
      // Frozen now: a reply still being written goes on under the menu.
      const frozen = range.cloneRange();
      setMenu({
        anchor: createContextMenuAnchor(root, x, y),
        range: frozen,
        text: frozen.toString(),
        quotes: quotesFromSelection(frozen, root),
      });
      setOpen(true);
    },
    [viewport],
  );

  useEffect(() => {
    const document = viewport.current?.ownerDocument;
    if (!document) return;
    // Selecting text moves no focus into it, so the keys arrive anywhere.
    const onKeyDown = (event: KeyboardEvent) => {
      if (
        event.defaultPrevented ||
        !(
          event.key === "ContextMenu" ||
          (event.shiftKey && event.key === "F10")
        ) ||
        (event.target instanceof Element && event.target.matches(editable))
      )
        return;
      const root = viewport.current;
      const range = root && conversationSelection(root);
      if (!range) return;
      event.preventDefault();
      const last = [...range.getClientRects()].at(-1);
      const bounds = root.getBoundingClientRect();
      const clamp = (value: number, from: number, to: number) =>
        Math.min(Math.max(value, from), to);
      show(
        range,
        clamp(last?.right ?? bounds.left, bounds.left, bounds.right),
        clamp(last?.bottom ?? bounds.top, bounds.top, bounds.bottom),
        true,
      );
    };
    document.addEventListener("keydown", onKeyDown);
    return () => document.removeEventListener("keydown", onKeyDown);
  }, [show, viewport]);

  function onMouseDownCapture(event: MouseEvent<HTMLElement>) {
    // The secondary button, or Control and the primary one on macOS.
    if (event.button !== 2 && !(event.button === 0 && event.ctrlKey)) return;
    const range = conversationSelection(event.currentTarget);
    pressed.current =
      range && rangeContainsPoint(range, event.clientX, event.clientY)
        ? range.cloneRange()
        : null;
  }
  function onContextMenu(event: MouseEvent<HTMLElement>) {
    const made = pressed.current;
    pressed.current = null;
    if (!made || event.defaultPrevented) return;
    const range = conversationSelection(event.currentTarget);
    if (!range || !sameRange(range, made)) return;
    event.preventDefault();
    show(range, event.clientX, event.clientY, false);
  }

  /** WebKit clears the selection as the menu takes the focus. */
  function restoreSelection() {
    const document = viewport.current?.ownerDocument;
    if (!menu || !document || pressedOutside.current) return;
    // The focus goes back first: that can clear it too.
    window.requestAnimationFrame(() => {
      if (document.getSelection()?.rangeCount === 0)
        selectAgain(document, menu.range, menu.text);
    });
  }

  const element = (
    <Menu.Root
      open={open}
      onOpenChange={(next, details) => {
        pressedOutside.current = details.reason === "outside-press";
        setOpen(next);
      }}
      onOpenChangeComplete={(opened) => {
        if (opened && keyboardOpen.current)
          // Let the menu register its items before focusing one.
          window.requestAnimationFrame(() => {
            if (popup.current?.hasAttribute("data-open"))
              popup.current
                .querySelector<HTMLElement>(
                  '[role="menuitem"]:not([aria-disabled="true"]):not([data-disabled])',
                )
                ?.focus();
          });
      }}
    >
      <Menu.Portal>
        <Menu.Positioner
          anchor={menu?.anchor}
          positionMethod="fixed"
          sticky
          side="bottom"
          align="start"
          sideOffset={0}
          alignOffset={0}
          arrowPadding={0}
          collisionPadding={8}
        >
          <Menu.Popup
            ref={popup}
            className="selection-quote-menu"
            aria-label={t("quote.menu")}
            finalFocus={() => {
              if (added.current) return false;
              restoreSelection();
              return trigger.current?.isConnected
                ? trigger.current
                : viewport.current;
            }}
          >
            <Menu.Item
              disabled={!available || !onAddQuotes || !menu?.quotes.length}
              onClick={() => {
                if (!menu || !onAddQuotes) return;
                added.current = true;
                onAddQuotes(menu.quotes);
              }}
            >
              <Icon name="quote" />
              {t("quote.add")}
            </Menu.Item>
            <Menu.Item
              onClick={() => {
                if (menu && viewport.current)
                  copySelection(
                    viewport.current.ownerDocument,
                    menu.range,
                    menu.text,
                  );
              }}
            >
              <Icon name="copy" />
              {t("quote.copy")}
            </Menu.Item>
          </Menu.Popup>
        </Menu.Positioner>
      </Menu.Portal>
    </Menu.Root>
  );
  return { element, onMouseDownCapture, onContextMenu };
}
