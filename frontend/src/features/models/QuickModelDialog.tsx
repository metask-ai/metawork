import {
  useEffect,
  useLayoutEffect,
  useId,
  useRef,
  useState,
  type RefObject,
} from "react";
import type { ModelsView } from "../../contracts/contracts.ts";
import { BrandIcon } from "../../components/ui/BrandIcon.tsx";
import { Button } from "../../components/ui/button.tsx";
import { Checkbox } from "../../components/ui/checkbox.tsx";
import { Dialog } from "../../components/ui/dialog.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { Input } from "../../components/ui/input.tsx";
import { SelectionMenu } from "../../components/ui/SelectionMenu.tsx";
import { useI18n, type MessageId } from "../../i18n/context.ts";
import { useHostCommandPending } from "../../services/react/host-command.ts";
import { useHostSession } from "../../services/react/host.tsx";
import { isStaleHostCommand } from "../../services/react/settled-value.ts";
import { supportsCustomProviders } from "../../stores/model-setup.ts";
import { snapshotStore } from "../../stores/snapshot.ts";
import type { ModelConfiguration } from "./hooks.ts";
import {
  builtinProviderEndpoint,
  inspectModelEndpoint,
  suggestChatCompletionsEndpoint,
} from "./model-connection.ts";
import { emptyModelMetadata } from "./model-declaration.ts";
import {
  createdModelTarget,
  testedModel,
  type TestTarget,
} from "./quick-model.ts";
import "./quick-model.css";

type Stage = "draft" | "saving" | "starting" | "waiting" | "retry" | "review";
type Field = "address" | "apiKey" | "modelId";

export function QuickModelDialog({
  models,
  configuration,
  returnFocus,
  onClose,
  onManage,
}: {
  models: ModelsView;
  configuration: Pick<
    ModelConfiguration,
    "createBuiltinProvider" | "createCustomProvider" | "testCustomModel"
  >;
  returnFocus: RefObject<HTMLButtonElement | null>;
  onClose: () => void;
  onManage: () => void;
}) {
  const { t } = useI18n();
  const { securityEpoch } = useHostSession();
  const configuring = useHostCommandPending("models.configuration");
  const [vendor, setVendor] = useState<string>(
    () =>
      models.builtinProviderPresets.find((p) => p.id === "glm")?.id ??
      models.builtinProviderPresets[0]?.id ??
      "custom",
  );
  const preset = models.builtinProviderPresets.find((p) => p.id === vendor);
  const [address, setAddress] = useState("");
  const [gemini, setGemini] = useState(false);
  const [revealed, setRevealed] = useState(false);
  const [stage, setStage] = useState<Stage>("draft");
  const [target, setTarget] = useState<TestTarget | null>(null);
  const [issue, setIssue] = useState<{
    field: Field;
    message: MessageId;
  } | null>(null);
  const [rejected, setRejected] = useState(false);
  const url = useRef<HTMLInputElement>(null);
  const apiKey = useRef<HTMLInputElement>(null);
  const modelId = useRef<HTMLInputElement>(null);
  const id = useId();
  const active = useRef(false);
  const endpoint = inspectModelEndpoint(address);
  const suggestion = suggestChatCompletionsEndpoint(address);
  const current = target && testedModel(models, target);
  const busy = configuring || stage === "saving" || stage === "starting";
  const saved = stage !== "draft" && stage !== "saving";
  const locked = busy || saved;
  const retry =
    stage === "retry" && current && current.testStatus !== "testing";
  const review = stage === "review" || (target && !current);
  useLayoutEffect(() => {
    active.current = true;
    return () => {
      active.current = false;
    };
  }, []);

  // An accepted test starts a probe. Only its own verified snapshot closes the dialog.
  useEffect(() => {
    if (stage !== "waiting") return;
    if (!current || current.testStatus === "untested") setStage("review");
    else if (current.testStatus === "failed") setStage("retry");
    else if (current.testStatus === "connected") {
      if (current.ready) onClose();
      else setStage("review");
    }
  }, [stage, current, onClose]);

  function report(field: Field, message: MessageId) {
    setIssue({ field, message });
    ({ address: url, apiKey, modelId })[field].current?.focus();
  }
  function error(field: Field) {
    return (
      issue?.field === field && (
        <p role="alert" className="quick-model-error" id={id + "error"}>
          {t(issue.message)}
        </p>
      )
    );
  }
  function fieldProps(field: Field) {
    return {
      id: id + field,
      "aria-invalid": issue?.field === field || undefined,
      "aria-describedby": issue?.field === field ? id + "error" : undefined,
      disabled: locked,
      autoComplete: "off",
      spellCheck: false,
    };
  }
  function changeAddress(value: string) {
    setAddress(value);
    setGemini(false);
    setIssue(null);
    setRejected(false);
  }
  function currentModels() {
    const view = snapshotStore.get();
    if (
      !active.current ||
      !view ||
      view.securityEpoch !== securityEpoch ||
      view.models.persistenceHealth !== "ready" ||
      !supportsCustomProviders({
        management: view.capabilities.customProviderManagement,
        secretCapture: view.capabilities.customProviderSecretCapture,
        modelTest: view.capabilities.customModelTest,
      })
    )
      return null;
    return view.models;
  }
  async function test(next: TestTarget) {
    const view = currentModels();
    const model = view && testedModel(view, next);
    if (
      !model ||
      (model.testStatus !== "untested" && model.testStatus !== "failed")
    ) {
      setStage("review");
      return;
    }
    setStage("starting");
    try {
      const accepted = await configuration.testCustomModel(
        next.id,
        next.providerRevision,
        next.modelId,
        next.sourceGeneration,
        next.catalogGeneration,
      );
      if (active.current) setStage(accepted ? "waiting" : "retry");
    } catch (e) {
      if (active.current && !isStaleHostCommand(e)) setStage("review");
    }
  }
  async function submit() {
    if (busy) return;
    if (target && retry) return test(target);
    if (stage !== "draft") return;
    const protocol =
      preset?.protocol ??
      (endpoint.root && gemini ? "gemini_native" : endpoint.protocol);
    if (!protocol)
      return report(
        "address",
        !address.trim()
          ? "settings.model_form_error.address"
          : endpoint.root
            ? "settings.custom_model_root_help"
            : `settings.custom_model_address_error.${endpoint.issue ?? "address"}`,
      );
    if (!apiKey.current?.value.trim())
      return report("apiKey", "settings.model_form_error.api_key");
    if (new TextEncoder().encode(apiKey.current.value).length > 4096) {
      apiKey.current.value = "";
      setRevealed(false);
      return report("apiKey", "quick_model.long_key");
    }
    const name = modelId.current?.value.trim();
    if (!name) return report("modelId", "settings.model_form_error.model_id");
    if (new TextEncoder().encode(name).length > 256)
      return report("modelId", "quick_model.long_id");
    const before = currentModels();
    if (!before) {
      setStage("review");
      return;
    }
    setRejected(false);
    setIssue(null);
    setRevealed(false);
    setStage("saving");
    const model = { id: name, metadata: emptyModelMetadata() };
    const destination = preset
      ? builtinProviderEndpoint(preset)
      : address.trim();
    try {
      // The raw key lives only in the input and in the single creation request.
      const request = preset
        ? configuration.createBuiltinProvider({
            providerId: preset.id,
            baseUrl: preset.defaultBaseUrl,
            apiKey: apiKey.current.value,
            model,
          })
        : configuration.createCustomProvider({
            displayName: new URL(destination).host,
            protocol,
            normalizedBaseUrl: destination,
            apiKey: apiKey.current.value,
            model,
          });
      apiKey.current.value = "";
      const accepted = await request;
      if (!active.current) return;
      if (!accepted) {
        setRejected(true);
        setStage("draft");
        return;
      }
      const after = currentModels();
      const next =
        after &&
        createdModelTarget(before, after, {
          provider: preset?.id ?? null,
          protocol,
          endpoint: destination,
          modelId: name,
        });
      if (!next) {
        setStage("review");
        return;
      }
      setTarget(next);
      await test(next);
    } catch (e) {
      if (apiKey.current) apiKey.current.value = "";
      if (active.current && !isStaleHostCommand(e)) setStage("review");
    }
  }
  return (
    <Dialog.Root
      open
      onOpenChange={(open) => {
        if (!open && !busy) onClose();
      }}
    >
      <Dialog.Portal>
        <Dialog.Backdrop className="settings-model-dialog-backdrop" />
        <Dialog.Popup
          className="settings-model-dialog quick-model"
          finalFocus={returnFocus}
        >
          <header>
            <Dialog.Title>{t("quick_model.add")}</Dialog.Title>
            <Dialog.Close disabled={busy} aria-label={t("common.close")}>
              <Icon name="close" />
            </Dialog.Close>
          </header>
          <form
            noValidate
            onSubmit={(e) => {
              e.preventDefault();
              void submit();
            }}
          >
            <div className="quick-model-fields">
              <label className="settings-model-form-field">
                <span>{t("quick_model.provider")}</span>
                <SelectionMenu
                  triggerClassName="settings-control"
                  value={vendor}
                  placeholder={t("settings.model_connection_choose_provider")}
                  ariaLabel={t("quick_model.provider")}
                  leading={<BrandIcon brand={preset?.id} />}
                  options={[
                    ...models.builtinProviderPresets.map((p) => ({
                      value: p.id,
                      label: p.displayName,
                      leading: <BrandIcon brand={p.id} />,
                    })),
                    {
                      value: "custom",
                      label: t("settings.model_connection_custom"),
                      leading: <BrandIcon />,
                    },
                  ]}
                  disabled={locked}
                  onValueChange={(choice) => {
                    setVendor(choice);
                    changeAddress("");
                    setRevealed(false);
                  }}
                />
              </label>
              {!preset && (
                <div className="settings-model-form-field">
                  <label htmlFor={id + "address"}>
                    {t("quick_model.endpoint")}
                  </label>
                  <Input
                    {...fieldProps("address")}
                    ref={url}
                    type="url"
                    value={address}
                    maxLength={2048}
                    placeholder="https://api.example.com/v1/chat/completions"
                    onChange={(e) => changeAddress(e.target.value)}
                  />
                  {endpoint.root && (
                    <label className="quick-model-confirm">
                      <Checkbox.Root
                        disabled={locked}
                        checked={gemini}
                        onCheckedChange={(checked) => {
                          setGemini(checked);
                          setIssue(null);
                        }}
                      >
                        <Checkbox.Indicator aria-hidden="true">
                          ✓
                        </Checkbox.Indicator>
                      </Checkbox.Root>
                      {t("settings.custom_model_gemini_confirm")}
                    </label>
                  )}
                  {gemini && (
                    <small>
                      {t("settings.custom_model_gemini_address_help")}
                    </small>
                  )}
                  {error("address")}
                  {suggestion && (
                    <button
                      type="button"
                      disabled={locked}
                      className="quick-model-suggestion"
                      onClick={() => changeAddress(suggestion)}
                    >
                      {t("settings.custom_model_address_suggestion", {
                        endpoint: suggestion,
                      })}
                    </button>
                  )}
                  {address.trim() && !endpoint.issue && (
                    <small>
                      {t("settings.builtin_provider_address_warning", {
                        host: new URL(address.trim()).host,
                      })}
                    </small>
                  )}
                </div>
              )}
              {!saved && (
                <div className="settings-model-form-field">
                  <label htmlFor={id + "apiKey"}>{t("settings.api_key")}</label>
                  <div className="quick-model-key">
                    <Input
                      {...fieldProps("apiKey")}
                      key={vendor}
                      ref={apiKey}
                      type={revealed ? "text" : "password"}
                      placeholder={t("quick_model.key_placeholder")}
                      maxLength={8192}
                      onChange={() => {
                        setIssue(null);
                        setRejected(false);
                      }}
                    />
                    <button
                      type="button"
                      disabled={locked}
                      aria-label={t(
                        revealed
                          ? "quick_model.hide_key"
                          : "quick_model.show_key",
                      )}
                      onClick={() => setRevealed(!revealed)}
                    >
                      <Icon name={revealed ? "eye-off" : "eye"} />
                    </button>
                  </div>
                  {error("apiKey")}
                </div>
              )}
              <div className="settings-model-form-field">
                <label htmlFor={id + "modelId"}>
                  {t("settings.custom_model_id")}
                </label>
                <Input
                  {...fieldProps("modelId")}
                  key={vendor}
                  ref={modelId}
                  list={preset ? id + "ids" : undefined}
                  maxLength={256}
                  placeholder={t(
                    preset
                      ? "quick_model.model_choice"
                      : "quick_model.model_entry",
                  )}
                  onChange={() => setIssue(null)}
                />
                {preset && (
                  <datalist id={id + "ids"}>
                    {preset.modelIds.map((value) => (
                      <option key={value} value={value} />
                    ))}
                  </datalist>
                )}
                {error("modelId")}
              </div>
              {(review || rejected || retry) && (
                <p role="alert" className="quick-model-error">
                  {t(
                    review
                      ? "quick_model.review"
                      : rejected
                        ? "quick_model.rejected"
                        : "quick_model.failed",
                  )}
                </p>
              )}
            </div>
            <footer>
              <Button
                type="button"
                variant="ghost"
                disabled={busy}
                onClick={onClose}
              >
                {t(saved ? "common.close" : "common.cancel")}
              </Button>
              {(retry || review) && (
                <Button
                  type="button"
                  variant="secondary"
                  disabled={busy}
                  onClick={onManage}
                >
                  {t("quick_model.manage")}
                </Button>
              )}
              {!review && (
                <Button type="submit" disabled={busy || (saved && !retry)}>
                  {t(
                    retry
                      ? "quick_model.retry"
                      : stage === "saving"
                        ? "common.saving"
                        : saved
                          ? "settings.custom_model_testing"
                          : "quick_model.submit",
                  )}
                </Button>
              )}
            </footer>
          </form>
        </Dialog.Popup>
      </Dialog.Portal>
    </Dialog.Root>
  );
}
