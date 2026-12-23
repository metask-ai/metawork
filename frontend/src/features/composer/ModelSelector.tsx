import { useLayoutEffect, useState, type CSSProperties, type Ref } from "react";
import type {
  ModelMetadata,
  ReasoningEffort,
  ReasoningEffortChoice,
  VipLock,
} from "../../contracts/contracts.ts";
import { BrandIcon, type Brand } from "../../components/ui/BrandIcon.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { Select } from "../../components/ui/select.tsx";
import { useI18n } from "../../i18n/context.ts";
import { vipLockText } from "../../stores/new-task-model-selection.ts";
import {
  ModelLoad,
  ModelMetrics,
  type ModelPresentation,
} from "./ModelPresentation.tsx";

const detailWidth = 260;
const detailGap = 12;
const edgePadding = 12;
const pickerStyle = {
  "--model-picker-detail-width": `${detailWidth}px`,
  "--model-picker-detail-gap": `${detailGap}px`,
  "--model-picker-padding": `${edgePadding}px`,
} as CSSProperties;

type Placement = "left" | "right" | "inline";

function useDetailPlacement(positioner: HTMLDivElement | null) {
  const [placement, setPlacement] = useState<Placement>("inline");
  const [anchorHidden, setAnchorHidden] = useState(false);
  useLayoutEffect(() => {
    if (!positioner) return;
    const viewport = window.visualViewport;
    const measure = () => {
      // The positioner encloses just the catalog and does not scale with its popup.
      const rect = positioner.getBoundingClientRect();
      if (!rect.width) return;
      const left = viewport?.offsetLeft ?? 0;
      const width = viewport?.width ?? document.documentElement.clientWidth;
      setAnchorHidden(positioner.hasAttribute("data-anchor-hidden"));
      const required = detailWidth + detailGap + edgePadding;
      if (left + width - rect.right >= required) setPlacement("right");
      else if (rect.left - left >= required) setPlacement("left");
      else setPlacement("inline");
    };
    measure();
    // Changing the sidebar can move the anchor without changing its size.
    const movement = new MutationObserver(measure);
    movement.observe(positioner, {
      attributeFilter: ["style", "data-anchor-hidden"],
    });
    const size =
      typeof ResizeObserver === "undefined"
        ? null
        : new ResizeObserver(measure);
    size?.observe(positioner);
    window.addEventListener("resize", measure);
    viewport?.addEventListener("resize", measure);
    viewport?.addEventListener("scroll", measure);
    return () => {
      movement.disconnect();
      size?.disconnect();
      window.removeEventListener("resize", measure);
      viewport?.removeEventListener("resize", measure);
      viewport?.removeEventListener("scroll", measure);
    };
  }, [positioner]);
  return { placement, anchorHidden };
}

export type ModelSelectorOption = {
  selectionId: string;
  displayName: string;
  menuLabel?: string;
  triggerLabel?: string;
  group?: "custom";
  vendor?: Brand;
  metadata?: ModelMetadata | null;
  reasoningEffort?: ReasoningEffortChoice | null;
  /** Set while the account's VIP level is too low to choose the model. */
  vipLock?: VipLock | null;
  /** Optional facts scoped to this source and model. Never inferred from names. */
  presentation?: ModelPresentation;
};

export type ModelMenuActions = {
  add: () => void;
  manage: () => void;
};

/** Opens the page that says what each VIP level brings. */
export type MembershipPage = { disabled: boolean; open: () => void };

export function ModelSelector({
  label,
  triggerRef,
  options,
  selectedId,
  editable,
  disabled,
  pending,
  contextTitle,
  onSelect,
  onMenuShownChange,
  modelMenuActions,
  membership,
  reasoningEffortPending = false,
  onSelectReasoningEffort,
}: {
  label: string;
  triggerRef?: Ref<HTMLButtonElement>;
  options: ModelSelectorOption[];
  selectedId: string;
  editable: boolean;
  disabled: boolean;
  pending: boolean;
  contextTitle?: string;
  onSelect: (id: string) => void;
  /** The menu opens (true), or has left the screen after closing (false). */
  onMenuShownChange?: (shown: boolean) => void;
  modelMenuActions?: ModelMenuActions;
  membership?: MembershipPage;
  reasoningEffortPending?: boolean;
  onSelectReasoningEffort?: (effort: ReasoningEffort) => void;
}) {
  const { t } = useI18n();
  const [open, setOpen] = useState(false);
  const [positioner, setPositioner] = useState<HTMLDivElement | null>(null);
  const { placement, anchorHidden } = useDetailPlacement(positioner);
  const sideDetails = placement !== "inline";
  const hasLoad = options.some((model) => model.presentation?.load != null);
  const hasMultiplier = options.some(
    (model) => model.presentation?.multiplier !== undefined,
  );
  const [previewId, setPreviewId] = useState<string | null>(null);
  const [detailsActive, setDetailsActive] = useState(false);
  useLayoutEffect(() => {
    // A hover preview must never take over the list when the window shrinks.
    setDetailsActive(false);
  }, [sideDetails]);
  const selected = options.find((model) => model.selectionId === selectedId);
  const preview =
    options.find((model) => model.selectionId === previewId) ??
    selected ??
    options[0];
  const reasoningEffort = preview?.reasoningEffort;
  const selectPreviewEffort =
    preview?.selectionId === selectedId ? onSelectReasoningEffort : undefined;
  const showDetails = detailsActive || (sideDetails && selected !== undefined);
  const lockText = (model: ModelSelectorOption) =>
    model.vipLock ? vipLockText(model.vipLock, t) : null;
  const inputCapabilities = (model: ModelSelectorOption) => {
    const caps = model.metadata?.capabilities;
    return (
      [
        [caps?.textInput, "model_picker.text"],
        [caps?.imageInput, "model_picker.image"],
        [caps?.audioInput, "model_picker.audio"],
        [caps?.videoInput, "model_picker.video"],
        [caps?.pdfInput, "model_picker.pdf"],
      ] as const
    )
      .filter(([supported]) => supported === true)
      .map(([, key]) => t(key));
  };
  if (!editable)
    return (
      <strong className="composer-model-readonly" title={contextTitle}>
        <BrandIcon brand={selected?.vendor} />
        <span>{label}</span>
      </strong>
    );
  return (
    <Select.Root
      open={open}
      value={selectedId}
      disabled={disabled}
      onOpenChange={(open) => {
        setOpen(open);
        if (open) {
          setPreviewId(selectedId);
          setDetailsActive(false);
          onMenuShownChange?.(true);
        }
      }}
      onOpenChangeComplete={(open) => {
        if (!open) onMenuShownChange?.(false);
      }}
      onValueChange={(id) => {
        if (id !== null) onSelect(id);
      }}
    >
      <Select.Trigger
        ref={triggerRef}
        className="selection-trigger composer-model-trigger w-auto"
        aria-label={t("account.model")}
        aria-busy={pending || undefined}
        data-busy={pending || undefined}
        title={contextTitle}
      >
        <span className="selection-trigger-leading">
          <BrandIcon brand={selected?.vendor} />
        </span>
        <span className="selection-trigger-value-slot">
          <Select.Value>
            <span className="selection-trigger-value">
              {label || t("account.choose_model")}
            </span>
          </Select.Value>
        </span>
        {pending ? (
          <span className="selection-trigger-busy" aria-hidden="true" />
        ) : (
          <Select.Icon className="selection-trigger-chevron">
            <Icon name="chevron" />
          </Select.Icon>
        )}
      </Select.Trigger>
      <Select.Portal>
        <Select.Positioner
          ref={setPositioner}
          className="model-picker-positioner"
          side="top"
          align="end"
          sticky={anchorHidden}
          collisionAvoidance={{
            side: "flip",
            align: "shift",
            fallbackAxisSide: "none",
          }}
          sideOffset={8}
          collisionPadding={edgePadding}
        >
          <Select.Popup
            className="composer-model-menu model-picker-popup"
            style={pickerStyle}
            data-detail-placement={placement}
            data-metrics={hasMultiplier || undefined}
            data-details-active={showDetails || undefined}
            onKeyDownCapture={(event) => {
              if (
                sideDetails &&
                ["ArrowDown", "ArrowUp", "Home", "End"].includes(event.key)
              )
                setDetailsActive(true);
            }}
          >
            {/* The details keep the model in view while the pointer is over
                them, or their buttons could not be reached. */}
            <div
              className="model-picker-layout"
              onPointerLeave={() => {
                if (sideDetails && selected) setPreviewId(null);
              }}
            >
              <div className="model-picker-catalog">
                {contextTitle && (
                  <p className="model-picker-context">{contextTitle}</p>
                )}
                <Select.List className="model-picker-list">
                  {options.map((model, index) => (
                    <Select.Group key={model.selectionId}>
                      {model.group === "custom" &&
                        options[index - 1]?.group !== "custom" && (
                          <Select.GroupLabel className="model-picker-group">
                            {t("settings.custom_models")}
                          </Select.GroupLabel>
                        )}
                      <Select.Item
                        className="model-picker-row"
                        value={model.selectionId}
                        disabled={Boolean(model.vipLock)}
                        label={
                          model.menuLabel ||
                          model.displayName ||
                          model.selectionId
                        }
                        aria-label={[
                          model.menuLabel ||
                            model.displayName ||
                            model.selectionId,
                          lockText(model),
                        ]
                          .filter(Boolean)
                          .join(" · ")}
                        onPointerEnter={() => {
                          setPreviewId(model.selectionId);
                          if (sideDetails) setDetailsActive(true);
                        }}
                        onFocus={() => setPreviewId(model.selectionId)}
                      >
                        <span className="model-picker-row-copy">
                          <BrandIcon brand={model.vendor} />
                          <Select.ItemText
                            className="model-picker-name"
                            title={model.menuLabel || model.displayName}
                          >
                            {model.menuLabel ||
                              model.displayName ||
                              model.selectionId}
                          </Select.ItemText>
                          {model.vipLock && (
                            <span className="model-picker-tag" data-muted>
                              {lockText(model)}
                            </span>
                          )}
                          {model.presentation?.recommendation && (
                            <span className="model-picker-tag">
                              {model.presentation.recommendation}
                            </span>
                          )}
                        </span>
                        {hasLoad && (
                          <span className="model-picker-load-slot">
                            {model.presentation?.load && (
                              <ModelLoad
                                load={model.presentation.load}
                                compact
                              />
                            )}
                          </span>
                        )}
                        {hasMultiplier && (
                          <span
                            className="model-picker-multiplier"
                            title={
                              typeof model.presentation?.multiplier === "number"
                                ? t("model_picker.multiplier")
                                : undefined
                            }
                          >
                            {typeof model.presentation?.multiplier ===
                              "number" && `${model.presentation.multiplier}×`}
                          </span>
                        )}
                      </Select.Item>
                    </Select.Group>
                  ))}
                </Select.List>
                <button
                  className="model-picker-details-toggle"
                  type="button"
                  onClick={() => setDetailsActive(true)}
                >
                  {t("model_picker.details")}
                </button>
                {modelMenuActions && (
                  <div className="model-picker-actions">
                    <button
                      type="button"
                      aria-haspopup="dialog"
                      onClick={() => {
                        setOpen(false);
                        modelMenuActions.add();
                      }}
                    >
                      <Icon name="edit" />
                      {t("quick_model.configure")}
                    </button>
                    <button
                      type="button"
                      onClick={() => {
                        setOpen(false);
                        modelMenuActions.manage();
                      }}
                    >
                      {t("quick_model.manage")}
                      <Icon name="arrow-right" />
                    </button>
                  </div>
                )}
              </div>
              {preview && showDetails && (
                <aside
                  className="model-picker-detail"
                  aria-label={t("model_picker.details")}
                >
                  <button
                    className="model-picker-details-back"
                    type="button"
                    onClick={() => setDetailsActive(false)}
                  >
                    {t("model_picker.back")}
                  </button>
                  <div className="model-picker-detail-title">
                    <BrandIcon brand={preview.vendor} />
                    <h3 title={preview.menuLabel || preview.displayName}>
                      {preview.menuLabel ||
                        preview.displayName ||
                        preview.selectionId}
                    </h3>
                    <button
                      type="button"
                      className="model-picker-close"
                      aria-label={t("model_picker.close")}
                      onClick={() => setOpen(false)}
                    >
                      <Icon name="close" />
                    </button>
                  </div>
                  {preview.vipLock && (
                    <div className="model-picker-lock">
                      <span>{lockText(preview)}</span>
                      {membership && (
                        <button
                          type="button"
                          className="focus-ring"
                          disabled={membership.disabled}
                          title={t("account.membership_browser_hint")}
                          onClick={() => {
                            setOpen(false);
                            membership.open();
                          }}
                        >
                          {t("account.view_membership")}
                          <Icon name="external-link" />
                        </button>
                      )}
                    </div>
                  )}
                  {preview.presentation?.recommendation && (
                    <span className="model-picker-tag">
                      {preview.presentation.recommendation}
                    </span>
                  )}
                  {preview.presentation?.description && (
                    <p className="model-picker-description">
                      {preview.presentation.description}
                    </p>
                  )}
                  {preview.presentation?.load && (
                    <dl className="model-picker-detail-section model-picker-fact">
                      <dt>{t("model_picker.current_load")}</dt>
                      <dd>
                        <ModelLoad load={preview.presentation.load} />
                      </dd>
                    </dl>
                  )}
                  <section className="model-picker-detail-section">
                    <h4>{t("model_picker.inputs")}</h4>
                    <div className="model-picker-capabilities">
                      {inputCapabilities(preview).length ? (
                        inputCapabilities(preview).map((cap) => (
                          <span key={cap}>{cap}</span>
                        ))
                      ) : (
                        <span>{t("model_picker.unknown")}</span>
                      )}
                    </div>
                  </section>
                  {reasoningEffort && (
                    <section className="model-picker-detail-section">
                      <h4>{t("model_picker.reasoning_effort")}</h4>
                      <div
                        className="model-picker-effort"
                        role="radiogroup"
                        aria-label={t("model_picker.reasoning_effort")}
                        aria-readonly={!selectPreviewEffort || undefined}
                      >
                        {reasoningEffort.efforts.map((effort) => (
                          <button
                            key={effort}
                            type="button"
                            role="radio"
                            className="model-picker-effort-option"
                            aria-checked={effort === reasoningEffort.selected}
                            data-selected={
                              effort === reasoningEffort.selected || undefined
                            }
                            disabled={
                              !selectPreviewEffort ||
                              disabled ||
                              reasoningEffortPending
                            }
                            onClick={() => selectPreviewEffort?.(effort)}
                          >
                            {t(`model_picker.effort.${effort}`)}
                          </button>
                        ))}
                      </div>
                    </section>
                  )}
                  {preview.presentation && (
                    <ModelMetrics presentation={preview.presentation} />
                  )}
                </aside>
              )}
            </div>
          </Select.Popup>
        </Select.Positioner>
      </Select.Portal>
    </Select.Root>
  );
}
