import { useI18n } from "../../i18n/context.ts";

type Load = "idle" | "normal" | "busy" | "queued";

/** Optional display data only. The catalog currently supplies no such metrics. */
export type ModelPresentation = {
  recommendation?: string;
  description?: string;
  load?: Load;
  aaScore?: number;
  multiplier?: number;
};

const levels = { idle: 1, normal: 2, busy: 3 } as const;

export function ModelLoad({
  load,
  compact = false,
}: {
  load: Load;
  compact?: boolean;
}) {
  const { t } = useI18n();
  const label = t(`model_picker.load.${load}`);
  return (
    <span
      className="model-picker-load"
      data-load={load}
      title={label}
      role={compact ? "img" : undefined}
      aria-label={compact ? label : undefined}
    >
      <svg width="8" height="14" viewBox="0 0 8 14" aria-hidden="true">
        {load === "queued" ? (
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
                levels[load] >= threshold ? "currentColor" : "var(--ui-border)"
              }
            />
          ))
        )}
      </svg>
      {!compact && label}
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
      {multiplier != null && (
        <dl className="model-picker-detail-section model-picker-fact">
          <dt>{t("model_picker.multiplier")}</dt>
          <dd>{multiplier}×</dd>
        </dl>
      )}
    </>
  );
}
