import { useEffect, useState, type Ref } from "react";
import type { ModelMetadata } from "../../bridge/contracts.ts";
import { BrandIcon, type Brand } from "../../components/ui/BrandIcon.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { Select } from "../../components/ui/select.tsx";
import { modelPresentation } from "./model-presentation.ts";
import { useI18n } from "../../i18n/context.ts";

export type ModelSelectorOption = {
  selectionId: string;
  displayName: string;
  menuLabel?: string;
  triggerLabel?: string;
  group?: "custom";
  vendor?: Brand;
  metadata?: ModelMetadata | null;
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
  const displayOptions = [...options].sort(
    (a, b) =>
      Number(a.group === "custom") - Number(b.group === "custom") ||
      (modelPresentation(a)?.rank ?? 3) - (modelPresentation(b)?.rank ?? 3),
  );
  const [previewId, setPreviewId] = useState<string | null>(null);
  const [detailsActive, setDetailsActive] = useState(false);
  const selected = options.find((model) => model.selectionId === selectedId);
  const preview =
    options.find((model) => model.selectionId === previewId) ??
    selected ??
    options[0];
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
          alignOffset={({ positioner }) => -Math.max(0, positioner.width - 400)}
          collisionAvoidance={{ side: "flip", align: "shift" }}
          sideOffset={8}
          collisionPadding={12}
        >
          <Select.Popup
            className="composer-model-menu model-picker-popup"
            data-details-active={detailsActive || undefined}
            onKeyDownCapture={(event) => {
              if (
                sideDetails &&
                ["ArrowDown", "ArrowUp", "Home", "End"].includes(event.key)
              )
                setDetailsActive(true);
            }}
          >
            <div className="model-picker-layout">
              <div className="model-picker-catalog">
                {contextTitle && (
                  <p className="model-picker-context">{contextTitle}</p>
                )}
                <Select.List className="model-picker-list">
                  {displayOptions.map((model, index) => (
                    <Select.Group key={model.selectionId}>
                      {model.group === "custom" &&
                        displayOptions[index - 1]?.group !== "custom" && (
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
                        <span className="model-picker-row-copy">
                          <Select.ItemText
                            className="model-picker-name"
                            title={model.menuLabel || model.displayName}
                          >
                            {model.menuLabel ||
                              model.displayName ||
                              model.selectionId}
                          </Select.ItemText>
                          {modelPresentation(model) && (
                            <span
                              className="model-picker-tag"
                              data-tone={modelPresentation(model)!.tone}
                            >
                              {t(modelPresentation(model)!.label)}
                            </span>
                          )}
                        </span>
                        <span
                          className="model-picker-metric"
                          aria-label={`${t("model_picker.load")}: ${t("model_picker.no_data")}`}
                        >
                          —
                        </span>
                        <span
                          className="model-picker-metric"
                          aria-label={`${t("model_picker.ratio")}: ${t("model_picker.no_data")}`}
                        >
                          —
                        </span>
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
              </div>
              {preview && detailsActive && (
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
                    <h3 title={preview.displayName}>{preview.displayName}</h3>
                    <button
                      type="button"
                      className="model-picker-close"
                      aria-label={t("model_picker.close")}
                      onClick={() => setOpen(false)}
                    >
                      <Icon name="close" />
                    </button>
                  </div>
                  {modelPresentation(preview) && (
                    <span
                      className="model-picker-tag model-picker-detail-recommendation"
                      data-tone={modelPresentation(preview)!.tone}
                    >
                      {t(modelPresentation(preview)!.label)}
                    </span>
                  )}
                  <p className="model-picker-description">
                    {modelPresentation(preview)
                      ? t(modelPresentation(preview)!.description)
                      : t("model_picker.no_description")}
                  </p>
                  <dl className="model-picker-facts model-picker-load-stat">
                    <div>
                      <dt>{t("model_picker.current_load")}</dt>
                      <dd>{t("model_picker.no_data")}</dd>
                    </div>
                  </dl>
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
                  <dl className="model-picker-facts">
                    <div>
                      <dt>{t("model_picker.score")}</dt>
                      <dd>{t("model_picker.no_data")}</dd>
                    </div>
                    <div>
                      <dt>{t("model_picker.ratio")}</dt>
                      <dd>{t("model_picker.no_data")}</dd>
                    </div>
                  </dl>
                  <p className="model-picker-detail-note">
                    {t("model_picker.data_note")}
                  </p>
                </aside>
              )}
            </div>
          </Select.Popup>
        </Select.Positioner>
      </Select.Portal>
    </Select.Root>
  );
}
