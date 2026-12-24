import {
  useEffect,
  useRef,
  type HTMLAttributes,
  type ReactNode,
  type RefObject,
  type SyntheticEvent,
} from "react";

import { Button } from "../ui/button.tsx";
import { Icon } from "../ui/Icon.tsx";
import { Tooltip } from "../ui/tooltip.tsx";
import { cn } from "../ui/utils.ts";

/** React bubbles a menu of the content up to here, which is not inside it. */
function inside<E extends SyntheticEvent<HTMLDivElement>>(
  handler: ((event: E) => void) | undefined,
) {
  return (
    handler &&
    ((event: E) => {
      if (event.currentTarget.contains(event.target as Node)) handler(event);
    })
  );
}

export function Conversation({
  className,
  viewportRef,
  onViewportScroll,
  onViewportScrollEnd,
  onViewportWheel,
  onViewportKeyDown,
  onViewportPointerDown,
  onViewportTouchStart,
  onViewportClickCapture,
  onViewportClick,
  onViewportMouseDownCapture,
  onViewportContextMenu,
  children,
  jumpToLatest,
  rail,
  ...props
}: HTMLAttributes<HTMLElement> & {
  viewportRef?: RefObject<HTMLDivElement | null>;
  onViewportScroll?: () => void;
  onViewportScrollEnd?: () => void;
  onViewportWheel?: HTMLAttributes<HTMLDivElement>["onWheel"];
  onViewportKeyDown?: HTMLAttributes<HTMLDivElement>["onKeyDown"];
  onViewportPointerDown?: HTMLAttributes<HTMLDivElement>["onPointerDown"];
  onViewportTouchStart?: HTMLAttributes<HTMLDivElement>["onTouchStart"];
  onViewportClickCapture?: HTMLAttributes<HTMLDivElement>["onClickCapture"];
  onViewportClick?: HTMLAttributes<HTMLDivElement>["onClick"];
  onViewportMouseDownCapture?: HTMLAttributes<HTMLDivElement>["onMouseDownCapture"];
  onViewportContextMenu?: HTMLAttributes<HTMLDivElement>["onContextMenu"];
  children: ReactNode;
  jumpToLatest?: {
    label: string;
    onClick: () => void;
  };
  /** Navigation overlaid on the left edge, outside the scrolling content. */
  rail?: ReactNode;
}) {
  const pointerFocus = useRef(false);
  const pointerFocusTimer = useRef<ReturnType<typeof setTimeout> | null>(null);
  const clearPointerFocus = () => {
    pointerFocus.current = false;
    if (pointerFocusTimer.current !== null) {
      clearTimeout(pointerFocusTimer.current);
      pointerFocusTimer.current = null;
    }
  };
  useEffect(() => clearPointerFocus, []);
  return (
    <section className={cn("ai-conversation", className)} {...props}>
      <div
        ref={viewportRef}
        className="ai-conversation-viewport"
        onScroll={onViewportScroll}
        onScrollEnd={onViewportScrollEnd}
        onWheel={inside(onViewportWheel)}
        onKeyDown={inside((event) => {
          clearPointerFocus();
          onViewportKeyDown?.(event);
        })}
        onPointerDown={inside((event) => {
          if (document.activeElement === event.currentTarget) {
            event.currentTarget.dataset.pointerFocus = "true";
            clearPointerFocus();
          } else {
            clearPointerFocus();
            pointerFocus.current = true;
            pointerFocusTimer.current = setTimeout(() => {
              pointerFocus.current = false;
              pointerFocusTimer.current = null;
            }, 0);
          }
          onViewportPointerDown?.(event);
        })}
        onFocus={inside((event) => {
          const fromPointer = pointerFocus.current;
          clearPointerFocus();
          if (event.target === event.currentTarget) {
            if (fromPointer) event.currentTarget.dataset.pointerFocus = "true";
            else delete event.currentTarget.dataset.pointerFocus;
          }
        })}
        onBlur={(event) => {
          if (event.target === event.currentTarget) {
            delete event.currentTarget.dataset.pointerFocus;
            clearPointerFocus();
          }
        }}
        onTouchStart={inside(onViewportTouchStart)}
        onClickCapture={inside(onViewportClickCapture)}
        onClick={inside(onViewportClick)}
        onMouseDownCapture={inside(onViewportMouseDownCapture)}
        onContextMenu={inside(onViewportContextMenu)}
        tabIndex={0}
      >
        <div className="ai-conversation-content">{children}</div>
      </div>
      {rail}
      {jumpToLatest && (
        <Tooltip.Root>
          <Tooltip.Trigger
            render={
              <Button
                type="button"
                variant="ghost"
                size="icon"
                className="ai-conversation-jump"
                aria-label={jumpToLatest.label}
                onClick={jumpToLatest.onClick}
              />
            }
          >
            <Icon name="arrow-down" />
          </Tooltip.Trigger>
          <Tooltip.Portal>
            <Tooltip.Positioner side="top">
              <Tooltip.Popup>{jumpToLatest.label}</Tooltip.Popup>
            </Tooltip.Positioner>
          </Tooltip.Portal>
        </Tooltip.Root>
      )}
    </section>
  );
}
