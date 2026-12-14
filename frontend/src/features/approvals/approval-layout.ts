export type ApprovalLayout = "compact" | "horizontal" | "vertical";

export function resolveApprovalLayout(input: {
  hasExplanation: boolean;
  availableWidth: number;
  optionWidths: readonly number[];
  gap: number;
}): ApprovalLayout {
  const { hasExplanation, availableWidth, optionWidths, gap } = input;
  const defaultLayout = hasExplanation ? "horizontal" : "compact";

  // Keep the initial layout stable until the action area has been measured.
  if (!Number.isFinite(availableWidth) || availableWidth <= 0) {
    return defaultLayout;
  }
  if (availableWidth <= 420) return "vertical";

  const buttonWidth = hasExplanation
    ? optionWidths.reduce((widest, width) => Math.max(widest, width), 0) *
      optionWidths.length
    : optionWidths.reduce((total, width) => total + width, 0);
  const requiredWidth =
    buttonWidth + gap * Math.max(0, optionWidths.length - 1);

  return requiredWidth > availableWidth ? "vertical" : defaultLayout;
}
