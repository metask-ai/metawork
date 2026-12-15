import {
  useEffect,
  useLayoutEffect,
  useId,
  useRef,
  useState,
  type RefObject,
} from "react";
import { Autocomplete } from "@base-ui/react/autocomplete";
import { cn, controlBase, controlFocus } from "../../components/ui/utils.ts";
import type { AccountView, ModelsView } from "../../contracts/contracts.ts";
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
import { testedModel, type TestTarget } from "./quick-model.ts";
import "./quick-model.css";

type Stage =
  "draft" | "saving" | "queued" | "starting" | "waiting" | "retry" | "review";

function accountScope(account: AccountView) {
  return JSON.stringify([account.state, account.accountId]);
}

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
  const { generation, securityEpoch, unavailable, retrying, viewSyncFailed } =
    useHostSession();
  const [owner] = useState(() => {
    const view = snapshotStore.get();
    return {
      generation,
      securityEpoch,
      account: view && accountScope(view.account),
    };
  });
  const [epoch, setEpoch] = useState(securityEpoch);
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
  const [suggestionsOpen, setSuggestionsOpen] = useState(false);
  const [modelName, setModelName] = useState("");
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
  const busy =
    configuring ||
    stage === "saving" ||
    stage === "queued" ||
    stage === "starting";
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

  // The security epoch may move while the create is unanswered (a new key
  // moves it); the dialog waits for the receipt rather than judge whose move
  // it was. The receipt names the epoch the Host answered in, and the dialog
  // goes on only in that one, once the session has caught up with it. A
  // connection lost in the dialog's own epoch, or a later move, still ends it.
  const settling =
    (stage === "saving" && securityEpoch !== epoch) ||
    (stage === "queued" &&
      epoch !== owner.securityEpoch &&
      epoch === securityEpoch);
  const revoked =
    owner.generation !== generation ||
    retrying ||
    viewSyncFailed ||
    (!settling && (unavailable || epoch !== securityEpoch));
  useLayoutEffect(() => {
    function verifyOwner() {
      const view = snapshotStore.get();
      if (
        active.current &&
        (revoked || (view && accountScope(view.account) !== owner.account))
      ) {
        active.current = false;
        onClose();
      }
    }
    verifyOwner();
    return snapshotStore.subscribe(verifyOwner);
  }, [revoked, owner, onClose]);

  // Allow the refreshed Host session to become ready before issuing the
  // second command. Its accepted response alone is not a successful test.
  useEffect(() => {
    if (
      stage === "queued" &&
      target &&
      !configuring &&
      !unavailable &&
      active.current
    )
      void test(target);
  }, [stage, target, configuring, unavailable]);

  // An accepted test starts a probe. Only its own verified snapshot closes the dialog.
  useEffect(() => {
    if (!active.current || stage !== "waiting") return;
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
  function currentView(expectedEpoch = epoch) {
    const view = snapshotStore.get();
    if (
      !active.current ||
      !view ||
      accountScope(view.account) !== owner.account ||
      view.securityEpoch !== expectedEpoch ||
      view.models.persistenceHealth !== "ready" ||
      !supportsCustomProviders({
        management: view.capabilities.customProviderManagement,
        secretCapture: view.capabilities.customProviderSecretCapture,
        modelTest: view.capabilities.customModelTest,
      })
    )
      return null;
    return view;
  }
  async function test(next: TestTarget) {
    const view = currentView();
    const model = view && testedModel(view.models, next);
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
    if (!currentView()) {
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
      const receipt = await request;
      if (!active.current) return;
      // Only an accepted create names a source.
      if (!receipt.provider) {
        setRejected(true);
        setStage("draft");
        return;
      }
      // The view must be in the epoch the Host answered in. One that moved
      // since is another change: it asks for a review, in the epoch shown.
      if (!currentView(receipt.securityEpoch)) {
        const shown = snapshotStore.get();
        if (shown) setEpoch(shown.securityEpoch);
        setStage("review");
        return;
      }
      setEpoch(receipt.securityEpoch);
      setTarget({ ...receipt.provider, modelId: name });
      setStage("queued");
    } catch (e) {
      if (apiKey.current) apiKey.current.value = "";
      if (active.current && !isStaleHostCommand(e)) setStage("review");
    }
  }
  if (revoked || unavailable) return null;
  const hasChoices = !!preset?.modelIds.length;
  const modelInput = {
    ...fieldProps("modelId"),
    ref: modelId,
    maxLength: 256,
    placeholder: t(
      hasChoices ? "quick_model.model_choice" : "quick_model.model_entry",
    ),
  };
  function changeModel(value: string) {
    setModelName(value);
    setSuggestionsOpen(false);
    setIssue(null);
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
                    changeModel("");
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
                {preset && hasChoices ? (
                  <Autocomplete.Root
                    key={vendor}
                    items={preset.modelIds}
                    mode="none"
                    disabled={locked}
                    value={modelName}
                    onValueChange={changeModel}
                    open={suggestionsOpen && !locked}
                    openOnInputClick
                    onOpenChange={(open, { reason }) =>
                      setSuggestionsOpen(open && reason !== "input-change")
                    }
                  >
                    <Autocomplete.InputGroup className="quick-model-input">
                      <Autocomplete.Input
                        {...modelInput}
                        className={cn(controlBase, controlFocus)}
                      />
                      <Autocomplete.Trigger
                        type="button"
                        aria-label={t("quick_model.suggestions")}
                      >
                        <Icon name="chevron" />
                      </Autocomplete.Trigger>
                    </Autocomplete.InputGroup>
                    <Autocomplete.Portal>
                      <Autocomplete.Positioner
                        className="quick-model-positioner"
                        sideOffset={6}
                        collisionPadding={12}
                      >
                        <Autocomplete.Popup className="selection-menu-content quick-model-list">
                          <Autocomplete.List className="selection-menu-viewport">
                            {(value: string) => (
                              <Autocomplete.Item
                                className="selection-menu-item"
                                key={value}
                                value={value}
                              >
                                {value}
                              </Autocomplete.Item>
                            )}
                          </Autocomplete.List>
                        </Autocomplete.Popup>
                      </Autocomplete.Positioner>
                    </Autocomplete.Portal>
                  </Autocomplete.Root>
                ) : (
                  <Input
                    {...modelInput}
                    key={vendor}
                    value={modelName}
                    onChange={(e) => changeModel(e.target.value)}
                  />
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
