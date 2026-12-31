export type ApprovalLayout = "compact" | "vertical";

export function resolveApprovalLayout(input: {
  availableWidth: number;
  optionWidths: readonly number[];
  gap: number;
}): ApprovalLayout {
  const { availableWidth, optionWidths, gap } = input;
  // The action area may not have been measured yet.
  if (!Number.isFinite(availableWidth) || availableWidth <= 0) return "compact";
  if (availableWidth <= 420) return "vertical";

  const requiredWidth =
    optionWidths.reduce((total, width) => total + width, 0) +
    gap * Math.max(0, optionWidths.length - 1);
  return requiredWidth > availableWidth ? "vertical" : "compact";
}
