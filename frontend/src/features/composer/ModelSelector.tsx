import { useEffect, useState, type CSSProperties, type Ref } from "react";
import type {
  ModelMetadata,
  ReasoningEffort,
  ReasoningEffortChoice,
} from "../../contracts/contracts.ts";
import { BrandIcon, type Brand } from "../../components/ui/BrandIcon.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { Select } from "../../components/ui/select.tsx";
import { useI18n } from "../../i18n/context.ts";

const MODEL_PICKER_CATALOG_WIDTH = 320;

export type ModelSelectorOption = {
  selectionId: string;
  displayName: string;
  menuLabel?: string;
  triggerLabel?: string;
  group?: "custom";
  vendor?: Brand;
  metadata?: ModelMetadata | null;
};

export type ModelMenuActions = {
  add: () => void;
  manage: () => void;
};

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
  modelMenuActions,
  reasoningEffort = null,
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
  modelMenuActions?: ModelMenuActions;
  /** The selected model's efforts as Host offers them; null offers none. */
  reasoningEffort?: ReasoningEffortChoice | null;
  reasoningEffortPending?: boolean;
  onSelectReasoningEffort?: (effort: ReasoningEffort) => void;
}) {
  const { t } = useI18n();
  const [open, setOpen] = useState(false);
  const [sideDetails, setSideDetails] = useState(false);
  useEffect(() => {
    const viewport = window.matchMedia("(min-width: 1101px)");
    const update = () => {
      setSideDetails(viewport.matches);
      setDetailsActive(false);
    };
    update();
    viewport.addEventListener("change", update);
    return () => viewport.removeEventListener("change", update);
  }, []);
  const [previewId, setPreviewId] = useState<string | null>(null);
  const [detailsActive, setDetailsActive] = useState(false);
  const selected = options.find((model) => model.selectionId === selectedId);
  const preview =
    options.find((model) => model.selectionId === previewId) ??
    selected ??
    options[0];
  const showDetails = detailsActive || (sideDetails && selected !== undefined);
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
        }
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
          side="top"
          align="end"
          // Align the catalog, rather than the reserved right-hand detail area.
          alignOffset={({ positioner }) =>
            -Math.max(0, positioner.width - MODEL_PICKER_CATALOG_WIDTH)
          }
          collisionAvoidance={{ side: "flip", align: "shift" }}
          sideOffset={8}
          collisionPadding={12}
        >
          <Select.Popup
            className="composer-model-menu model-picker-popup"
            style={
              {
                "--model-picker-catalog-width": `${MODEL_PICKER_CATALOG_WIDTH}px`,
              } as CSSProperties
            }
            data-details-active={showDetails || undefined}
            onKeyDownCapture={(event) => {
              if (
                sideDetails &&
                ["ArrowDown", "ArrowUp", "Home", "End"].includes(event.key)
              )
                setDetailsActive(true);
            }}
          >
            <div className="model-picker-layout">
              <div
                className="model-picker-catalog"
                onPointerLeave={() => {
                  if (sideDetails && selected) setPreviewId(null);
                }}
              >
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
                        label={
                          model.menuLabel ||
                          model.displayName ||
                          model.selectionId
                        }
                        aria-label={
                          model.menuLabel ||
                          model.displayName ||
                          model.selectionId
                        }
                        onPointerEnter={() => {
                          setPreviewId(model.selectionId);
                          if (sideDetails) setDetailsActive(true);
                        }}
                        onFocus={() => setPreviewId(model.selectionId)}
                      >
                        <Select.ItemText
                          className="model-picker-name"
                          title={model.menuLabel || model.displayName}
                        >
                          {model.menuLabel ||
                            model.displayName ||
                            model.selectionId}
                        </Select.ItemText>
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
                  {preview.selectionId === selectedId &&
                    reasoningEffort &&
                    onSelectReasoningEffort && (
                      <section className="model-picker-detail-section">
                        <h4>{t("model_picker.reasoning_effort")}</h4>
                        <div
                          className="model-picker-effort"
                          role="radiogroup"
                          aria-label={t("model_picker.reasoning_effort")}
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
                              disabled={disabled || reasoningEffortPending}
                              onClick={() => onSelectReasoningEffort(effort)}
                            >
                              {t(`model_picker.effort.${effort}`)}
                            </button>
                          ))}
                        </div>
                      </section>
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
