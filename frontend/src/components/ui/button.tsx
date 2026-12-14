import { Button as BaseButton } from "@base-ui/react/button";
import type { ComponentProps } from "react";

import { cn, focusRing } from "./utils.ts";

export type ButtonVariant = "primary" | "secondary" | "ghost" | "danger";
export type ButtonSize = "sm" | "md" | "lg" | "icon";

const variants: Record<ButtonVariant, string> = {
  primary:
    "bg-(--ui-action-primary) text-(--ui-content-on-primary) hover:bg-(--ui-action-primary-hover) active:translate-y-px",
  secondary:
    "border border-(--ui-border) bg-(--ui-surface-panel) text-(--ui-content-primary) hover:bg-(--ui-action-hover-surface)",
  ghost:
    "bg-transparent text-(--ui-content-primary) hover:bg-(--ui-action-hover-surface)",
  danger:
    "border border-(--ui-action-danger-border) bg-(--ui-action-danger-surface) text-(--ui-content-error) hover:bg-(--ui-action-danger-hover-surface) active:translate-y-px",
};

const sizes: Record<ButtonSize, string> = {
  sm: "h-8 px-3",
  md: "h-9 px-4",
  lg: "h-11 px-5",
  icon: "size-9 p-0",
};

export type ButtonProps = ComponentProps<typeof BaseButton> & {
  variant?: ButtonVariant;
  size?: ButtonSize;
};

export function Button({
  className,
  variant = "primary",
  size = "md",
  ...props
}: ButtonProps) {
  return (
    <BaseButton
      className={cn(
        "inline-flex shrink-0 items-center justify-center gap-2 rounded-[7px] font-normal leading-none select-none",
        size !== "icon" && "text-[length:var(--text-control)]",
        focusRing,
        variants[variant],
        sizes[size],
        className,
      )}
      {...props}
    />
  );
}
