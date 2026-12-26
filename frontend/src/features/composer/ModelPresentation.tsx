import type { ModelLoadLevel } from "../../contracts/model-menu.ts";
import { useI18n } from "../../i18n/context.ts";

/**
 * A model's load level, or why there is none: its answer has not come, the
 * answer says nothing of this model, or no answer could be had.
 */
export type ModelLoadState = ModelLoadLevel | "pending" | "unknown" | "failed";

/**
 * A model's usage multiplier, or why there is none: its answer has not come,
 * the answer gives this model none, or no answer could be had.
 */
export type ModelMultiplier = number | "pending" | "none" | "failed";

/**
 * A multiplier as the list and the details both show it: the service's own
 * number, with zeros up to two decimals. It is never rounded.
 */
export function multiplierText(multiplier: number) {
  const padded = multiplier.toFixed(2);
  return `${Number(padded) === multiplier ? padded : multiplier}×`;
}

/** Optional display data only. The catalog itself supplies none of it. */
export type ModelPresentation = {
  recommendation?: string;
  description?: string;
  load?: ModelLoadState;
  aaScore?: number;
  multiplier?: ModelMultiplier;
};

const bars = { busy: 2, congested: 3, recovering: 2 } as const;

/** The details always name the load; the list shows only what is not normal. */
export function ModelLoad({
  load,
  compact = false,
}: {
  load: ModelLoadState;
  compact?: boolean;
}) {
  const { t } = useI18n();
  if (load === "pending" || load === "unknown" || load === "failed")
    return compact ? null : (
      <span className="model-picker-load" data-load={load}>
        {/* The line keeps its height while the answer is on its way. */}
        {load === "pending"
          ? "\u00a0"
          : t(
              load === "failed"
                ? "model_picker.check_failed"
                : "model_picker.unknown",
            )}
      </span>
    );
  const label = t(`model_picker.load.${load}`);
  if (!compact)
    return (
      <span className="model-picker-load" data-load={load}>
        <span className="model-picker-load-dot" aria-hidden="true" />
        <span className="model-picker-load-label">{label}</span>
      </span>
    );
  if (load === "normal") return null;
  return (
    <span
      className="model-picker-load"
      data-load={load}
      title={label}
      role="img"
      aria-label={label}
    >
      <svg width="8" height="14" viewBox="0 0 8 14" aria-hidden="true">
        {load === "unavailable" ? (
          <>
            <path
              d="M4 2v6.5"
              stroke="currentColor"
              strokeLinecap="round"
              strokeWidth="1.8"
            />
            <circle cx="4" cy="11.5" r="1" fill="currentColor" />
          </>
        ) : (
          [3, 2, 1].map((threshold, index) => (
            <rect
              key={threshold}
              x="1"
              y={1 + index * 4.5}
              width="6"
              height="3"
              rx="0.6"
              fill={
                bars[load] >= threshold ? "currentColor" : "var(--ui-border)"
              }
            />
          ))
        )}
      </svg>
    </span>
  );
}

export function ModelMetrics({
  presentation,
}: {
  presentation: ModelPresentation;
}) {
  const { t } = useI18n();
  const { aaScore, multiplier } = presentation;
  return (
    <>
      {aaScore != null && (
        <dl className="model-picker-detail-section model-picker-fact">
          <dt>{t("model_picker.score")}</dt>
          <dd className="model-picker-score">{aaScore}</dd>
        </dl>
      )}
      {multiplier !== undefined && multiplier !== "none" && (
        <dl className="model-picker-detail-section model-picker-fact">
          <dt>{t("model_picker.multiplier")}</dt>
          <dd>
            {/* The line keeps its height while the answer is on its way. */}
            {multiplier === "pending" ? (
              "\u00a0"
            ) : multiplier === "failed" ? (
              <span className="model-picker-fact-note">
                {t("model_picker.check_failed")}
              </span>
            ) : (
              multiplierText(multiplier)
            )}
          </dd>
        </dl>
      )}
    </>
  );
}
