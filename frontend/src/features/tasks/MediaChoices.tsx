import { useLayoutEffect, useRef, type ReactNode } from "react";
import type { FileTarget } from "../../contracts/contracts.ts";
import { fileName } from "./FileCard.tsx";

export function MediaChoices({
  items,
  selected,
  render,
  select,
  onRailChange,
  disabled,
}: {
  items: { target: FileTarget; displayPath: string }[];
  selected: number;
  render: (id: string, index: number) => ReactNode;
  select: (index: number) => void;
  onRailChange?: (element: HTMLDivElement | null) => void;
  disabled: boolean;
}) {
  const rail = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    if (!onRailChange) return;
    onRailChange(rail.current);
    return () => onRailChange(null);
  }, [onRailChange]);
  useLayoutEffect(() => {
    const list = rail.current;
    const button = list?.children[selected] as HTMLElement | undefined;
    if (!list || !button) return;
    const top = button.offsetTop;
    const bottom = top + button.offsetHeight;
    if (top < list.scrollTop) list.scrollTop = top;
    else if (bottom > list.scrollTop + list.clientHeight)
      list.scrollTop = bottom - list.clientHeight;
  }, [selected]);
  return (
    <div className="reply-image-choices" ref={rail}>
      {items.map(({ target, displayPath }, index) => {
        const id = JSON.stringify(target);
        return (
          <button
            key={id}
            type="button"
            className="reply-image-choice"
            disabled={disabled}
            aria-pressed={selected === index}
            aria-label={`${index + 1} / ${items.length} · ${fileName(displayPath)}`}
            title={displayPath}
            onClick={() => select(index)}
            onKeyDown={(event) => {
              if (!["ArrowDown", "ArrowUp", "Home", "End"].includes(event.key))
                return;
              event.preventDefault();
              event.stopPropagation();
              const next =
                event.key === "Home"
                  ? 0
                  : event.key === "End"
                    ? items.length - 1
                    : (index +
                        (event.key === "ArrowDown" ? 1 : -1) +
                        items.length) %
                      items.length;
              select(next);
              (rail.current?.children[next] as HTMLElement | undefined)?.focus({
                preventScroll: true,
              });
            }}
          >
            {render(id, index) ?? <span>{index + 1}</span>}
          </button>
        );
      })}
    </div>
  );
}
