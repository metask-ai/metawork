import { HeaderSearchInput } from "../../components/ui/HeaderSearchInput.tsx";
import {
  McpInstallationCard,
  type McpInstallationActions,
} from "./McpInstallationCard.tsx";
import {
  useEffect,
  useId,
  useMemo,
  useRef,
  useState,
  type ReactNode,
  type RefObject,
} from "react";

import type {
  McpManagementView,
  McpAuthorizationCancelResult,
  McpAuthorizationResult,
  McpConnectionTestResult,
  McpCreateResult,
  McpHttpDraftProbeResult,
  McpHttpDraftAddResult,
  McpHttpDraftHeader,
  McpConfigurationApplyResult,
  McpHttpConnectionInput,
  McpMutationResult,
  McpInstallationOperation,
  McpRefreshResult,
  McpSecretSlot,
  McpStdioConnectionInput,
} from "../../contracts/contracts.ts";
import { Icon } from "../../components/ui/Icon.tsx";
import { Alert } from "../../components/ui/alert.tsx";
import { AlertDialog } from "../../components/ui/alert-dialog.tsx";
import { Button } from "../../components/ui/button.tsx";
import { Checkbox } from "../../components/ui/checkbox.tsx";
import { Dialog } from "../../components/ui/dialog.tsx";
import { HeaderSearch } from "../../components/ui/HeaderSearch.tsx";
import { Input } from "../../components/ui/input.tsx";
import { SelectField } from "../../components/ui/select.tsx";
import { Switch } from "../../components/ui/switch.tsx";
import { useI18n } from "../../i18n/context.ts";
import { isStaleHostCommand } from "../../services/react/settled-value.ts";
import { McpAuthorizationFailureDetail } from "./McpAuthorizationFailure.tsx";
import {
  commandLineToken,
  parseMcpCommandLine,
  validMcpArgv,
  validMcpHttpEndpoint,
} from "./configuration-input.ts";
type McpServer = McpManagementView["servers"][number];
type PaneState =
  | { kind: "add" }
  | { kind: "replace"; id: string; sensitiveEndpoint: boolean }
  | { kind: "server"; id: string }
  | null;
type ConfirmAction = "enable" | "delete" | "allow_all";
type Confirmation = { action: ConfirmAction; serverId: string } | null;
type McpMutationSuccessNotice =
  "mcp.mutation.enabled" | "mcp.mutation.disabled";
type ConnectionTestRequest = {
  serverId: string;
  generation: string;
  outcome: "pending" | Exclude<McpConnectionTestResult["outcome"], "started">;
};

const draftAuthModes = ["oauth", "none"] as const;
const draftOAuthClients = ["automatic", "existing"] as const;
type DraftAuthMode = (typeof draftAuthModes)[number];
type DraftOAuthClient = (typeof draftOAuthClients)[number];
type DraftDetection = Exclude<
  McpHttpDraftProbeResult["outcome"],
  "failed" | "busy" | "rejected" | "unavailable" | "redirected"
>;

const attentionStatuses = new Set<McpServer["runtimeStatus"]>([
  "not_loaded",
  "needs_authentication",
  "unreachable",
  "invalid_catalog",
  "disconnected",
]);

export function filterMcpServers(
  servers: McpServer[],
  query: string,
): McpServer[] {
  const needle = query.trim().toLocaleLowerCase();
  if (!needle) return servers;
  return servers.filter((server) =>
    [
      server.displayName,
      server.namespace,
      server.transport,
      ...server.tools.map((tool) => tool.name),
    ].some((value) => value.toLocaleLowerCase().includes(needle)),
  );
}

function validMcpDisplayName(value: string): boolean {
  const trimmed = value.trim();
  return (
    trimmed.length > 0 &&
    !/[\u0000-\u001f\u007f]/.test(trimmed) &&
    new TextEncoder().encode(trimmed).length <= 256
  );
}

function validMcpPublicText(value: string, required = true): boolean {
  return (
    (!required || value.trim().length > 0) &&
    !/[\u0000-\u001f\u007f]/.test(value) &&
    new TextEncoder().encode(value).length <= 4096
  );
}

function validMcpNames(values: string[]): boolean {
  const normalized = values.map((value) => value.trim().toLocaleLowerCase());
  return (
    normalized.every((value) => validMcpPublicText(value)) &&
    new Set(normalized).size === normalized.length
  );
}

function recoveringAuthorization(server: McpServer) {
  return (
    server.applyStatus === "waiting_auth" ||
    server.authorizationStatus === "refreshing"
  );
}

function serverNeedsAttention(server: McpServer, applying: boolean) {
  if (server.desiredEnabled && server.diagnostic === "process_close_timed_out")
    return true;
  if (!server.desiredEnabled) return false;
  if (server.connection === null) return true;
  if (server.approvalStatus === "unapproved") return true;
  if (applying || recoveringAuthorization(server)) return false;
  return (
    !["not_required", "ready"].includes(server.authorizationStatus) ||
    ["pending", "rejected", "failed", "capacity", "unknown"].includes(
      server.applyStatus,
    ) ||
    attentionStatuses.has(server.runtimeStatus) ||
    server.newTaskAccess === "unavailable"
  );
}

function serverStateKey(server: McpServer, applying: boolean) {
  if (server.diagnostic === "process_close_timed_out")
    return "mcp.diagnostic.process_close_timed_out" as const;
  if (server.connection === null)
    return "mcp.detail.connection_unavailable" as const;
  if (server.approvalStatus === "unapproved")
    return "mcp.approval.required" as const;
  if (!server.desiredEnabled) return null;
  if (!["not_required", "ready"].includes(server.authorizationStatus))
    return `mcp.authorization_status.${server.authorizationStatus}` as const;
  if (server.applyStatus === "waiting_auth")
    return "mcp.apply_status.waiting_auth" as const;
  if (applying) return "mcp.status.connecting" as const;
  if (
    ["pending", "rejected", "failed", "capacity", "unknown"].includes(
      server.applyStatus,
    )
  )
    return `mcp.apply_status.${server.applyStatus}` as const;
  if (server.runtimeStatus !== "ready")
    return `mcp.status.${server.runtimeStatus}` as const;
  return server.newTaskAccess === "available"
    ? null
    : (`mcp.access.${server.newTaskAccess}` as const);
}

function serverVisualStatus(server: McpServer, applying: boolean) {
  if (server.connection === null) return "invalid_catalog" as const;
  if (server.approvalStatus === "unapproved") return "not_loaded" as const;
  if (!server.desiredEnabled) return "disabled" as const;
  if (applying || recoveringAuthorization(server)) return "connecting" as const;
  if (serverNeedsAttention(server, false)) return "attention" as const;
  return server.runtimeStatus;
}

function serverStateIcon(server: McpServer, applying: boolean) {
  if (applying) return "refresh" as const;
  if (serverNeedsAttention(server, false)) return "warning" as const;
  if (server.runtimeStatus === "ready") return "check" as const;
  return "mcp" as const;
}

function McpServerRow({
  server,
  applying,
  selected,
  controlsDisabled,
  onOpen,
  onToggle,
  onEdit,
  onRequestDelete,
}: {
  server: McpServer;
  applying: boolean;
  selected: boolean;
  controlsDisabled: boolean;
  onOpen: (server: McpServer, trigger: HTMLElement) => void;
  onToggle: (server: McpServer, enabled: boolean, trigger: HTMLElement) => void;
  onEdit: (server: McpServer, trigger: HTMLElement) => void;
  onRequestDelete: (server: McpServer, trigger: HTMLElement) => void;
}) {
  const { t } = useI18n();
  const enablementDescriptionId = useId();
  const stateKey = serverStateKey(server, applying);
  const showState = stateKey !== null;
  const enablementUnavailable =
    server.connection === null ||
    (!server.desiredEnabled && server.approvalStatus !== "approved");
  const enablementDescription =
    server.connection === null
      ? t("mcp.enablement.connection_unavailable")
      : server.approvalStatus !== "approved"
        ? t("mcp.enablement.approval_required")
        : null;
  return (
    <li
      className="mcp-server-row"
      data-status={serverVisualStatus(server, applying)}
    >
      <span className="mcp-status-rail" aria-hidden="true" />
      <button
        className="mcp-server-open focus-ring"
        aria-haspopup="dialog"
        aria-expanded={selected}
        onClick={(event) => onOpen(server, event.currentTarget)}
      >
        <span className="mcp-server-icon" aria-hidden="true">
          <Icon name={serverStateIcon(server, applying)} />
        </span>
        <span className="mcp-server-identity">
          <strong title={server.displayName}>{server.displayName}</strong>
          <span>
            {t(`mcp.transport.${server.transport}`)} ·{" "}
            {t(`mcp.auth.${server.authMode}`)}
          </span>
        </span>
        {(showState || server.taskReferenceCount > 0) && (
          <span className="mcp-server-state">
            {showState && <strong>{t(stateKey)}</strong>}
            {server.taskReferenceCount > 0 && (
              <small>
                {t("mcp.tasks.count", { count: server.taskReferenceCount })}
              </small>
            )}
          </span>
        )}
      </button>
      <div
        className="mcp-row-actions"
        role="group"
        aria-label={server.displayName}
      >
        <Button
          variant="ghost"
          size="icon"
          className="size-8 text-base text-(--ui-content-muted) disabled:opacity-50"
          aria-label={t("mcp.edit.action")}
          title={t("mcp.edit.action")}
          disabled={controlsDisabled || server.connection === null}
          onClick={(event) => onEdit(server, event.currentTarget)}
        >
          <Icon name="edit" />
        </Button>
        <Button
          variant="ghost"
          size="icon"
          className="size-8 text-base text-(--ui-content-muted) hover:text-(--ui-content-error) disabled:opacity-50"
          aria-label={t("mcp.delete.action")}
          title={t("mcp.delete.action")}
          disabled={controlsDisabled}
          onClick={(event) => onRequestDelete(server, event.currentTarget)}
        >
          <Icon name="trash" />
        </Button>
        <span
          className="mcp-server-enablement"
          data-enabled={server.desiredEnabled}
        >
          <span className="mcp-server-enablement-label" aria-hidden="true">
            {server.desiredEnabled
              ? t("mcp.desired.enabled")
              : t("mcp.desired.disabled")}
          </span>
          <Switch.Root
            className="h-4 w-7 data-checked:bg-(--metask-state-complete)"
            checked={server.desiredEnabled}
            disabled={controlsDisabled || enablementUnavailable}
            aria-label={t("mcp.enablement.label", {
              server: server.displayName,
            })}
            aria-describedby={
              enablementDescription ? enablementDescriptionId : undefined
            }
            title={t(
              server.desiredEnabled
                ? "mcp.disable.action"
                : "mcp.enable.action",
            )}
            onClick={(event) =>
              onToggle(server, !server.desiredEnabled, event.currentTarget)
            }
          >
            <Switch.Thumb className="size-3 data-checked:translate-x-3" />
          </Switch.Root>
          {enablementDescription && (
            <span id={enablementDescriptionId} className="sr-only">
              {enablementDescription}
            </span>
          )}
        </span>
      </div>
    </li>
  );
}

function McpServiceDialog({
  form,
  closeLocked,
  headingRef,
  onClose,
  children,
}: {
  form: boolean;
  closeLocked: boolean;
  headingRef: RefObject<HTMLHeadingElement | null>;
  onClose: () => void;
  children: ReactNode;
}) {
  return (
    <Dialog.Root
      open
      onOpenChange={(open) => {
        if (!open && !closeLocked) onClose();
      }}
    >
      <Dialog.Portal>
        <Dialog.Backdrop />
        <Dialog.Popup
          className="mcp-service-dialog w-[min(640px,calc(100vw-32px))] gap-0 overflow-hidden p-0"
          data-form={form || undefined}
          initialFocus={() => headingRef.current}
        >
          {children}
        </Dialog.Popup>
      </Dialog.Portal>
    </Dialog.Root>
  );
}

function McpTextRows({
  label,
  addLabel,
  values,
  onChange,
}: {
  label: string;
  addLabel: string;
  values: string[];
  onChange: (values: string[]) => void;
}) {
  const { t } = useI18n();
  const labelId = useId();
  return (
    <div className="mcp-text-rows" role="group" aria-labelledby={labelId}>
      <span className="mcp-field-label" id={labelId}>
        {label}
      </span>
      {values.map((value, index) => (
        <div key={index}>
          <Input
            aria-label={`${label} ${index + 1}`}
            value={value}
            onChange={(event) =>
              onChange(
                values.map((candidate, candidateIndex) =>
                  candidateIndex === index ? event.target.value : candidate,
                ),
              )
            }
          />
          <button
            type="button"
            className="icon-button focus-ring"
            aria-label={t("mcp.add.remove_row")}
            onClick={() =>
              onChange(
                values.filter((_, candidateIndex) => candidateIndex !== index),
              )
            }
          >
            <Icon name="trash" />
          </button>
        </div>
      ))}
      <button
        type="button"
        className="mcp-add-row focus-ring"
        onClick={() => onChange([...values, ""])}
      >
        <Icon name="plus" /> {addLabel}
      </button>
    </div>
  );
}

function McpCodeValues({ values, empty }: { values: string[]; empty: string }) {
  if (values.length === 0) return <span>{empty}</span>;
  return (
    <ul className="mcp-config-values">
      {values.map((value, index) => (
        <li key={`${index}:${value}`}>
          <code>{value}</code>
        </li>
      ))}
    </ul>
  );
}

function McpSecretInput({
  label,
  status,
  disabled,
  maxBytes,
  onSave,
}: {
  label: string;
  status: "missing" | "set";
  disabled: boolean;
  maxBytes: number;
  onSave: (secret: string) => Promise<McpMutationResult | null | undefined>;
}) {
  const { t, locale } = useI18n();
  return (
    <form
      key={`${disabled}:${maxBytes}`}
      className="mcp-secret-form"
      onSubmit={(event) => {
        event.preventDefault();
        if (disabled) return;
        const form = event.currentTarget;
        if (!form.reportValidity()) return;
        const secret = new FormData(form).get("secret");
        if (typeof secret !== "string" || secret.length === 0) return;
        form.reset();
        void onSave(secret);
      }}
      onReset={(event) => {
        const input = event.currentTarget.elements.namedItem("secret");
        if (input instanceof HTMLInputElement) input.setCustomValidity("");
      }}
    >
      <label>
        {label} · {t(`mcp.secret.${status}`)}
        <Input
          type="password"
          name="secret"
          aria-label={label}
          autoComplete="new-password"
          spellCheck={false}
          defaultValue=""
          disabled={disabled}
          required
          onChange={(event) => {
            const input = event.currentTarget;
            input.setCustomValidity(
              new TextEncoder().encode(input.value).length > maxBytes
                ? t("mcp.secret.too_long", {
                    maxBytes: maxBytes.toLocaleString(
                      locale === "pseudo" ? "en-US" : locale,
                    ),
                  })
                : "",
            );
          }}
        />
      </label>
      <footer>
        <Button type="submit" variant="secondary" size="sm" disabled={disabled}>
          {t("common.save")}
        </Button>
        <Button type="reset" variant="ghost" size="sm" disabled={disabled}>
          {t("common.cancel")}
        </Button>
      </footer>
    </form>
  );
}

export function McpPage({
  management,
  pluginNavigation,
  installationOperations = [],
  onCancelInstallation,
  onCaptureInstallation,
  query,
  disabled,
  onQuery,
  capabilities,
  onProbeHttpDraft,
  onVerifyAndAddHttpDraft,
  onCreateOAuthHttp,
  onUpdateStdio,
  onUpdateHttp,
  onRename,
  onApprove,
  onCaptureSecret,
  onAuthorize,
  onCancelAuthorization,
  onSetEnabled,
  onSetAllowedTools,
  onRemove,
  onTest,
  onApply,
  onRefresh,
}: {
  management: McpManagementView;
  pluginNavigation?: ReactNode;
  installationOperations?: McpInstallationOperation[];
  onCancelInstallation?: McpInstallationActions["onCancelInstallation"];
  onCaptureInstallation?: McpInstallationActions["onCaptureInstallation"];

  capabilities: {
    connectionApproval: boolean;
    secretCapture: boolean;
    secretMaxBytes: number;
    oauth: boolean;
  };
  query: string;
  disabled: boolean;
  onQuery: (query: string) => void;
  onProbeHttpDraft: (
    expectedGeneration: string,
    displayName: string,
    endpoint: string,
  ) => Promise<McpHttpDraftProbeResult>;
  onVerifyAndAddHttpDraft: (
    expectedGeneration: string,
    displayName: string,
    endpoint: string,
    headers: McpHttpDraftHeader[],
  ) => Promise<McpHttpDraftAddResult>;
  onCreateOAuthHttp: (
    expectedGeneration: string,
    input: McpHttpConnectionInput,
  ) => Promise<McpCreateResult>;
  onUpdateStdio: (
    expectedGeneration: string,
    serverId: string,
    input: McpStdioConnectionInput,
  ) => Promise<McpMutationResult>;
  onUpdateHttp: (
    expectedGeneration: string,
    serverId: string,
    input: McpHttpConnectionInput,
  ) => Promise<McpMutationResult>;
  onRename: (
    expectedGeneration: string,
    serverId: string,
    displayName: string,
  ) => Promise<McpMutationResult>;
  onApprove: (
    expectedGeneration: string,
    serverId: string,
  ) => Promise<McpMutationResult>;
  onCaptureSecret: (
    expectedGeneration: string,
    serverId: string,
    slot: McpSecretSlot,
    secret: string,
  ) => Promise<McpMutationResult>;
  onAuthorize: (
    expectedGeneration: string,
    serverId: string,
  ) => Promise<McpAuthorizationResult>;
  onCancelAuthorization: (
    operationId: string,
  ) => Promise<McpAuthorizationCancelResult>;
  onSetEnabled: (
    expectedGeneration: string,
    serverId: string,
    enabled: boolean,
  ) => Promise<McpMutationResult>;
  onSetAllowedTools: (
    expectedGeneration: string,
    serverId: string,
    toolNames: string[],
  ) => Promise<McpMutationResult>;
  onRemove: (
    expectedGeneration: string,
    serverId: string,
  ) => Promise<McpMutationResult>;
  onTest: (
    expectedGeneration: string,
    serverId: string,
  ) => Promise<McpConnectionTestResult>;
  onApply: (serverId?: string) => Promise<McpConfigurationApplyResult>;
  onRefresh: () => Promise<McpRefreshResult>;
}) {
  const { t } = useI18n();
  const title = useRef<HTMLHeadingElement>(null);
  const paneHeading = useRef<HTMLHeadingElement>(null);
  const confirmTrigger = useRef<HTMLElement | null>(null);
  const paneTrigger = useRef<HTMLElement | null>(null);
  const connectionSection = useRef<HTMLElement>(null);
  const toolSection = useRef<HTMLElement>(null);
  const toolPermissionsId = useId();
  const [paneState, setPaneState] = useState<PaneState>(null);
  const [confirmation, setConfirmation] = useState<Confirmation>(null);
  const [serverActionPending, setServerActionPending] = useState(false);
  const [connectionTestRequest, setConnectionTestRequest] =
    useState<ConnectionTestRequest | null>(null);
  const [savePending, setSavePending] = useState(false);
  const [draftProbePending, setDraftProbePending] = useState(false);
  const [verifiedDraft, setVerifiedDraft] = useState<{
    generation: string;
    name: string;
    address: string;
    detection: DraftDetection;
  } | null>(null);
  const [draftAuth, setDraftAuth] = useState<DraftAuthMode | null>(null);
  const [draftOAuthClient, setDraftOAuthClient] =
    useState<DraftOAuthClient | null>(null);
  const [draftHeaders, setDraftHeaders] = useState<McpHttpDraftHeader[]>([]);
  const [refreshPending, setRefreshPending] = useState(false);
  const [applyPending, setApplyPending] = useState(false);
  const [cancelPending, setCancelPending] = useState(false);
  const [displayName, setDisplayName] = useState("");
  const [commandLine, setCommandLine] = useState("");
  const [structuredArgv, setStructuredArgv] = useState<string[] | null>(null);
  const saveOperation = useRef<symbol | null>(null);
  useEffect(
    () => () => {
      saveOperation.current = null;
    },
    [],
  );
  const previousGeneration = useRef(management.desiredGeneration);
  const [cwd, setCwd] = useState("");
  const [environmentNames, setEnvironmentNames] = useState<string[]>([]);
  const [stdioAuthMode, setStdioAuthMode] = useState<"none" | "static">("none");
  const [endpoint, setEndpoint] = useState("");
  const [authMode, setAuthMode] = useState<"none" | "static" | "oauth">("none");
  const [headerNames, setHeaderNames] = useState<string[]>([]);
  const [registrationKind, setRegistrationKind] = useState<
    "automatic" | "pre_registered"
  >("automatic");
  const [clientId, setClientId] = useState("");
  const [tokenEndpointAuthMethod, setTokenEndpointAuthMethod] = useState<
    "none" | "client_secret_basic" | "client_secret_post"
  >("none");
  const [renameDraft, setRenameDraft] = useState("");
  const [notice, setNotice] = useState<{
    tone: "quiet" | "attention";
    text: string;
  } | null>(null);
  const seenCloseWarning = useRef<string | null>(null);
  const closeWarningServer = useRef<string | null>(null);

  useEffect(() => {
    const warning = management.closeWarning;
    if (warning === null || warning.serial === seenCloseWarning.current) return;
    seenCloseWarning.current = warning.serial;
    closeWarningServer.current = warning.serverId;
    setNotice({
      tone: "attention",
      text: t("mcp.diagnostic.process_close_timed_out"),
    });
  }, [management.closeWarning, t]);

  const visibleServers = useMemo(
    () => filterMcpServers(management.servers, query),
    [management.servers, query],
  );
  const selected =
    paneState && paneState.kind !== "add"
      ? (management.servers.find((server) => server.id === paneState.id) ??
        null)
      : null;
  const confirmationServer = confirmation
    ? (management.servers.find(
        (server) => server.id === confirmation.serverId,
      ) ?? null)
    : null;
  const isServerApplying = (server: McpServer) =>
    server.applyStatus === "applying";
  const attention: McpServer[] = [];
  const available: McpServer[] = [];
  const disabledServers: McpServer[] = [];
  for (const server of visibleServers) {
    if (serverNeedsAttention(server, isServerApplying(server))) {
      attention.push(server);
    } else if (server.desiredEnabled) {
      available.push(server);
    } else {
      disabledServers.push(server);
    }
  }
  const managementReady = management.managementHealth === "ready";
  const mutationLocked =
    disabled ||
    !managementReady ||
    management.operation !== "idle" ||
    management.configurationApply === "applying" ||
    management.desiredGeneration === null ||
    management.runtimeAlignment === "unknown" ||
    refreshPending;
  const serverActionsLocked = mutationLocked || serverActionPending;
  const refreshLocked =
    disabled ||
    management.runtimeUncertain ||
    !managementReady ||
    management.operation !== "idle" ||
    management.configurationApply === "applying" ||
    refreshPending ||
    savePending ||
    draftProbePending ||
    serverActionPending ||
    management.authorizationOperation.kind !== "idle";
  const testRequestOutcome =
    connectionTestRequest &&
    connectionTestRequest.serverId === selected?.id &&
    connectionTestRequest.generation === management.desiredGeneration
      ? connectionTestRequest.outcome
      : null;
  const connectionTest = selected?.connectionTest;
  const testInProgress =
    testRequestOutcome === "pending" || connectionTest?.status === "testing";
  const authorizationTarget =
    management.authorizationOperation.kind === "idle"
      ? null
      : management.authorizationOperation.serverId;
  const selectedOperationBusy =
    selected !== null &&
    (authorizationTarget === selected.id || testInProgress);
  const selectedActionsLocked = serverActionsLocked || selectedOperationBusy;
  let testFeedback: {
    icon: "refresh" | "check" | "warning";
    text: string;
  } | null = null;
  if (testInProgress) {
    testFeedback = { icon: "refresh", text: t("mcp.test.summary.testing") };
  } else if (testRequestOutcome !== null) {
    testFeedback = {
      icon: "warning",
      text: t(`mcp.test.${testRequestOutcome}`),
    };
  } else if (connectionTest?.status === "connected") {
    testFeedback = {
      icon: "check",
      text:
        connectionTest.issueCount === 0
          ? t("mcp.test.summary.connected", {
              tools: connectionTest.toolCount,
            })
          : t("mcp.test.summary.connected_with_issues", {
              tools: connectionTest.toolCount,
              issues: connectionTest.issueCount,
            }),
    };
  } else if (
    connectionTest?.status === "failed" &&
    connectionTest.diagnostic !== null
  ) {
    // The same sentence a row gives the same cause, with the failing
    // HTTP status when the Host observed one.
    const reason = t(`mcp.diagnostic.${connectionTest.diagnostic}`);
    testFeedback = {
      icon: "warning",
      text:
        connectionTest.httpStatus === null
          ? t("mcp.test.summary.failed", { reason })
          : t("mcp.test.summary.failed_http", {
              status: connectionTest.httpStatus,
              reason,
            }),
    };
  } else if (connectionTest?.status === "unavailable") {
    testFeedback = { icon: "warning", text: t("mcp.test.unavailable") };
  }
  const paneCloseLocked =
    savePending || serverActionPending || selectedOperationBusy;
  const adding = paneState?.kind === "add";
  const replacing = paneState?.kind === "replace";
  const editConnection = replacing ? selected?.connection : null;
  const editingStdio = editConnection?.kind === "stdio";
  // Keep the input masked for this edit if the saved connection changes.
  const sensitiveEndpoint = replacing && paneState.sensitiveEndpoint;
  const existingOAuthClientAuthMethod =
    editConnection?.kind === "streamable_http" && selected?.authMode === "oauth"
      ? editConnection.tokenEndpointAuthMethod
      : null;
  const staticAuthLocked =
    !capabilities.secretCapture && selected?.authMode !== "static";
  const editArgv = editingStdio
    ? (structuredArgv ?? parseMcpCommandLine(commandLine))
    : null;
  const address = endpoint.trim();
  const addressValid = validMcpHttpEndpoint(address);
  const serviceName = displayName.trim();
  const draftVerified =
    verifiedDraft !== null &&
    verifiedDraft.generation === management.desiredGeneration &&
    verifiedDraft.name === serviceName &&
    verifiedDraft.address === address;
  const reviewingDraft = adding && (draftVerified || savePending);
  const draftDetection = verifiedDraft?.detection;
  const detectedAuth =
    draftDetection === "connected"
      ? "none"
      : draftDetection?.startsWith("oauth_")
        ? "oauth"
        : null;
  const draftOAuthAvailable = capabilities.oauth && detectedAuth === "oauth";
  const finalDraftValid =
    draftAuth === "oauth"
      ? draftOAuthAvailable &&
        (draftOAuthClient === "automatic"
          ? draftDetection === "oauth_automatic"
          : draftOAuthClient === "existing" &&
            validMcpPublicText(clientId.trim()) &&
            (tokenEndpointAuthMethod === "none" || capabilities.secretCapture))
      : draftAuth === "none" &&
        (draftHeaders.length === 0 || capabilities.secretCapture) &&
        validMcpNames(draftHeaders.map(({ name }) => name)) &&
        draftHeaders.every(
          ({ value }) =>
            value.length > 0 &&
            !/[\u0000-\u0008\u000a-\u001f\u007f]/.test(value) &&
            new TextEncoder().encode(value).length <=
              capabilities.secretMaxBytes,
        );
  const displayNameField = (
    <label>
      <span>{t("mcp.add.name")}</span>
      <Input
        autoComplete="off"
        value={displayName}
        required
        maxLength={256}
        disabled={savePending || draftProbePending}
        onChange={(event) => setDisplayName(event.target.value)}
      />
    </label>
  );
  const nameValid = validMcpDisplayName(serviceName);
  const addDetailsValid = nameValid && addressValid;
  const replacementValid =
    !!editConnection &&
    nameValid &&
    (editingStdio
      ? editArgv !== null &&
        validMcpArgv(editArgv) &&
        validMcpPublicText(cwd, false) &&
        validMcpNames(environmentNames) &&
        ((stdioAuthMode === "none" && environmentNames.length === 0) ||
          (stdioAuthMode === "static" && environmentNames.length > 0))
      : addressValid &&
        validMcpNames(headerNames) &&
        ((authMode === "none" && headerNames.length === 0) ||
          (authMode === "static" && headerNames.length > 0) ||
          (authMode === "oauth" &&
            headerNames.length === 0 &&
            (registrationKind === "automatic" ||
              validMcpPublicText(clientId.trim())))));

  useEffect(() => {
    const generationChanged =
      previousGeneration.current !== management.desiredGeneration;
    previousGeneration.current = management.desiredGeneration;
    const unavailable = management.managementHealth !== "ready" || disabled;
    if (generationChanged || unavailable) {
      if (sensitiveEndpoint) setEndpoint("");
      setDraftHeaders([]);
    }
    if (unavailable) {
      saveOperation.current = null;
      setSavePending(false);
      setDraftProbePending(false);
      setVerifiedDraft(null);
    }
  }, [
    management.desiredGeneration,
    management.managementHealth,
    disabled,
    sensitiveEndpoint,
  ]);

  useEffect(() => title.current?.focus(), []);

  useEffect(() => {
    if (!paneState) return;
    const frame = window.requestAnimationFrame(() =>
      paneHeading.current?.focus(),
    );
    return () => window.cancelAnimationFrame(frame);
  }, [paneState?.kind, selected?.id, reviewingDraft]);

  useEffect(() => {
    if (paneState && paneState.kind !== "add" && !selected) closePane();
    // closePane restores focus to the surviving list context when the
    // authoritative projection removes the open server.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [paneState, selected]);

  useEffect(() => {
    if (selected) setRenameDraft(selected.displayName);
  }, [selected?.id, selected?.displayName]);

  function openServer(server: McpServer, trigger: HTMLElement) {
    paneTrigger.current = trigger;
    setConfirmation(null);
    setNotice(null);
    setConnectionTestRequest(null);
    setPaneState({ kind: "server", id: server.id });
  }

  function openAdd(trigger: HTMLElement) {
    paneTrigger.current = trigger;
    setDisplayName("");
    setVerifiedDraft(null);
    setDraftHeaders([]);
    setDraftAuth(null);
    setDraftOAuthClient(null);
    setEndpoint("");
    setClientId("");
    setTokenEndpointAuthMethod("none");
    setNotice(null);
    setPaneState({ kind: "add" });
  }

  function openReplacement(server: McpServer, trigger?: HTMLElement) {
    const connection = server.connection;
    if (connection === null) return;
    if (trigger) paneTrigger.current = trigger;
    setConnectionTestRequest(null);
    setDisplayName(server.displayName);
    const sensitiveEndpoint =
      connection.kind === "streamable_http" &&
      connection.sensitiveEndpoint === true;
    setEndpoint(
      connection.kind === "streamable_http" && !sensitiveEndpoint
        ? connection.endpoint
        : "",
    );
    if (connection.kind === "stdio") {
      setCommandLine("");
      setStructuredArgv([connection.command, ...connection.arguments]);
      setCwd(connection.cwd ?? "");
      setEnvironmentNames(connection.environment.map((slot) => slot.name));
      setStdioAuthMode(connection.environment.length ? "static" : "none");
    } else {
      setAuthMode(server.authMode);
      setHeaderNames(connection.headers.map((slot) => slot.name));
      setRegistrationKind(
        connection.registrationKind === "pre_registered"
          ? "pre_registered"
          : "automatic",
      );
      setClientId(connection.clientId ?? "");
      setTokenEndpointAuthMethod(connection.tokenEndpointAuthMethod ?? "none");
    }
    setNotice(null);
    setPaneState({
      kind: "replace",
      id: server.id,
      sensitiveEndpoint,
    });
  }

  const savedServer = useRef<{ id: string } | null>(null);

  useEffect(() => {
    // After the canonical projection includes a saved server, move from the
    // form to its detail. Testing remains an explicit next action.
    const pending = savedServer.current;
    if (!pending || !management.desiredGeneration) return;
    const server = management.servers.find((entry) => entry.id === pending.id);
    if (!server) return;
    savedServer.current = null;
    setPaneState({ kind: "server", id: server.id });
  });

  function closePane() {
    setEndpoint("");
    saveOperation.current = null;
    setSavePending(false);
    setDraftProbePending(false);
    setVerifiedDraft(null);
    setDraftHeaders([]);
    setConnectionTestRequest(null);
    const trigger = paneTrigger.current;
    setPaneState(null);
    setConfirmation(null);
    confirmTrigger.current = null;
    window.requestAnimationFrame(() => {
      if (trigger?.isConnected) trigger.focus();
      else
        (
          document.querySelector<HTMLElement>(".mcp-server-open") ??
          title.current
        )?.focus();
    });
  }

  function openConfirmation(
    action: ConfirmAction,
    server: McpServer,
    trigger: HTMLElement,
  ) {
    confirmTrigger.current = trigger;
    setConfirmation({ action, serverId: server.id });
  }

  function closeConfirmation() {
    const trigger = confirmTrigger.current;
    setConfirmation(null);
    confirmTrigger.current = null;
    window.requestAnimationFrame(() => {
      if (trigger?.isConnected) trigger.focus();
    });
  }

  function acceptConfirmation(serverId: string) {
    const trigger = confirmTrigger.current;
    setConfirmation(null);
    confirmTrigger.current = null;
    window.requestAnimationFrame(() => {
      if (paneState?.kind !== "add" && paneState?.id === serverId)
        paneHeading.current?.focus();
      else if (trigger?.isConnected) trigger.focus();
      else title.current?.focus();
    });
  }

  function mutationNotice(
    result: McpMutationResult,
    successNotice?: McpMutationSuccessNotice,
  ) {
    const attention = [
      "saved_recovery_required",
      "stale_generation",
      "rejected",
      "indeterminate",
      "busy",
      "capability_unavailable",
    ].includes(result.outcome);
    setNotice({
      tone: attention ? "attention" : "quiet",
      text:
        result.outcome === "saved" && successNotice
          ? t(successNotice)
          : t(`mcp.mutation.${result.outcome}`),
    });
  }

  async function verifyDraft() {
    const generation = management.desiredGeneration;
    if (
      !generation ||
      mutationLocked ||
      !addDetailsValid ||
      saveOperation.current
    )
      return;
    const operation = Symbol();
    saveOperation.current = operation;
    setDraftProbePending(true);
    setNotice(null);
    try {
      let detectedAddress = address;
      let probe = await onProbeHttpDraft(generation, serviceName, address);
      if (saveOperation.current !== operation) return;
      if (probe.outcome === "redirected") {
        detectedAddress = probe.endpoint;
        probe = await onProbeHttpDraft(
          generation,
          serviceName,
          detectedAddress,
        );
        if (saveOperation.current !== operation) return;
      }
      const detection = probe.outcome;
      if (
        detection === "failed" ||
        detection === "redirected" ||
        detection === "busy" ||
        detection === "rejected" ||
        detection === "unavailable"
      ) {
        const reason = detection === "redirected" ? "failed" : detection;
        setNotice({ tone: "attention", text: t(`mcp.add.probe.${reason}`) });
        return;
      }
      if (detectedAddress !== address) setEndpoint(detectedAddress);
      setVerifiedDraft({
        generation,
        name: serviceName,
        address: detectedAddress,
        detection,
      });
      setDraftAuth(
        detection === "connected"
          ? "none"
          : detection.startsWith("oauth_")
            ? "oauth"
            : null,
      );
      setDraftOAuthClient(
        detection === "oauth_automatic"
          ? "automatic"
          : detection === "oauth_existing"
            ? "existing"
            : null,
      );
    } catch (caught) {
      // A result of an older generation: nothing of it is shown.
      if (isStaleHostCommand(caught)) return;
      if (saveOperation.current !== operation) return;
      setNotice({ tone: "attention", text: t("mcp.add.probe.unavailable") });
    } finally {
      if (saveOperation.current === operation) {
        saveOperation.current = null;
        setDraftProbePending(false);
      }
    }
  }

  async function saveConnection() {
    const generation = management.desiredGeneration;
    if (
      !generation ||
      mutationLocked ||
      saveOperation.current ||
      (adding
        ? !addDetailsValid || !draftVerified || !finalDraftValid
        : !replacementValid || !selected)
    )
      return;
    const operation = Symbol();
    saveOperation.current = operation;
    setSavePending(true);
    setNotice(null);
    try {
      const shared = {
        displayName: serviceName,
        negotiation: selected?.negotiation ?? "automatic",
        timeoutMs: selected?.timeoutMs ?? 30_000,
      };
      const existingClient = {
        kind: "pre_registered" as const,
        clientId: clientId.trim(),
        tokenEndpointAuthMethod,
      };
      let result: McpMutationResult;
      let savedId: string | null;
      if (adding) {
        let creation: McpHttpDraftAddResult;
        if (draftAuth === "oauth") {
          setDraftHeaders([]);
          creation = await onCreateOAuthHttp(generation, {
            ...shared,
            endpoint: address,
            authMode: "oauth",
            headerNames: [],
            registration:
              draftOAuthClient === "automatic"
                ? { kind: "automatic" }
                : existingClient,
          });
        } else {
          const headers = draftHeaders.map(({ name, value }) => ({
            name: name.trim(),
            value,
          }));
          setDraftHeaders(
            draftHeaders.map(({ name }) => ({ name, value: "" })),
          );
          creation = await onVerifyAndAddHttpDraft(
            generation,
            serviceName,
            address,
            headers,
          );
        }
        if (saveOperation.current !== operation) return;
        if (!("desiredGeneration" in creation)) {
          setNotice({
            tone: "attention",
            text: t(`mcp.add.final.${creation.outcome}`),
          });
          return;
        }
        result = creation;
        savedId = creation.serverId;
      } else if (selected) {
        if (sensitiveEndpoint) setEndpoint("");
        result = editArgv
          ? await onUpdateStdio(generation, selected.id, {
              ...shared,
              command: editArgv[0],
              arguments: editArgv.slice(1),
              cwd: cwd.trim() || null,
              environmentNames: environmentNames.map((name) => name.trim()),
            })
          : await onUpdateHttp(generation, selected.id, {
              ...shared,
              endpoint: address,
              ...(sensitiveEndpoint ? { sensitiveEndpoint: true } : {}),
              authMode,
              headerNames: headerNames.map((name) => name.trim()),
              registration:
                authMode !== "oauth"
                  ? null
                  : registrationKind === "automatic"
                    ? { kind: "automatic" }
                    : existingClient,
            });
        savedId = selected.id;
      } else {
        return;
      }

      if (saveOperation.current !== operation) return;
      mutationNotice(result);
      if (result.outcome === "saved" && savedId) {
        savedServer.current = { id: savedId };
      } else if (result.outcome === "saved_recovery_required") {
        closePane();
      }
    } catch (caught) {
      // A result of an older generation: nothing of it is shown.
      if (isStaleHostCommand(caught)) return;
      if (saveOperation.current !== operation) return;
      setNotice({
        tone: "attention",
        text: t("mcp.mutation.failed"),
      });
    } finally {
      if (saveOperation.current === operation) {
        saveOperation.current = null;
        setSavePending(false);
      }
    }
  }

  async function mutateServer(
    mutation: (generation: string) => Promise<McpMutationResult>,
    successNotice?: McpMutationSuccessNotice,
  ) {
    const generation = management.desiredGeneration;
    if (!generation || serverActionsLocked) return;
    setServerActionPending(true);
    setNotice(null);
    try {
      const result = await mutation(generation);
      mutationNotice(result, successNotice);
      return result;
    } catch (caught) {
      // A result of an older generation: nothing of it is shown, and the
      // caller goes on as for a mutation that did not start.
      if (isStaleHostCommand(caught)) return undefined;
      setNotice({ tone: "attention", text: t("mcp.mutation.failed") });
      return null;
    } finally {
      setServerActionPending(false);
    }
  }

  function requestServerEnablement(
    server: McpServer,
    enabled: boolean,
    trigger: HTMLElement,
  ) {
    const restoresToolAccess =
      enabled && server.tools.some((tool) => tool.desiredAllowed);
    if (restoresToolAccess) {
      openConfirmation("enable", server, trigger);
      return;
    }
    void mutateServer(
      (generation) => onSetEnabled(generation, server.id, enabled),
      enabled ? "mcp.mutation.enabled" : "mcp.mutation.disabled",
    );
  }

  async function authorizeServer(server: McpServer) {
    const generation = management.desiredGeneration;
    if (!generation || serverActionsLocked) return;
    setServerActionPending(true);
    try {
      const result = await onAuthorize(generation, server.id);
      setNotice({
        tone: result.outcome === "started" ? "quiet" : "attention",
        text: t(`mcp.authorization.${result.outcome}`),
      });
    } catch (caught) {
      // A result of an older generation: nothing of it is shown.
      if (isStaleHostCommand(caught)) return;
      setNotice({ tone: "attention", text: t("mcp.mutation.failed") });
    } finally {
      setServerActionPending(false);
    }
  }

  async function testConnection(server: McpServer) {
    const generation = management.desiredGeneration;
    if (!generation || serverActionsLocked || testInProgress) return;
    const request = { serverId: server.id, generation };
    setServerActionPending(true);
    setConnectionTestRequest({ ...request, outcome: "pending" });
    setNotice(null);
    try {
      const result = await onTest(generation, server.id);
      setConnectionTestRequest(
        result.outcome === "started"
          ? null
          : { ...request, outcome: result.outcome },
      );
    } catch (caught) {
      // A result of an older generation: nothing of it is shown, and the
      // request is no longer in flight.
      if (isStaleHostCommand(caught)) {
        setConnectionTestRequest(null);
        return;
      }
      setConnectionTestRequest({ ...request, outcome: "unavailable" });
    } finally {
      setServerActionPending(false);
    }
  }

  async function cancelAuthorization() {
    const operation = management.authorizationOperation;
    if (operation.kind === "idle" || cancelPending) return;
    setCancelPending(true);
    try {
      const result = await onCancelAuthorization(operation.operationId);
      setNotice({
        tone: result.outcome === "cancelled" ? "quiet" : "attention",
        text: t(`mcp.cancel.${result.outcome}`),
      });
    } catch (caught) {
      // A result of an older generation: nothing of it is shown.
      if (isStaleHostCommand(caught)) return;
      setNotice({ tone: "attention", text: t("mcp.mutation.failed") });
    } finally {
      setCancelPending(false);
    }
  }

  async function refreshCatalog() {
    if (refreshLocked) return;
    setRefreshPending(true);
    setNotice(null);
    try {
      const result = await onRefresh();
      setNotice({
        tone: result.outcome === "started" ? "quiet" : "attention",
        text: t(`mcp.refresh.${result.outcome}`),
      });
    } catch (caught) {
      // A result of an older generation: nothing of it is shown.
      if (isStaleHostCommand(caught)) return;
      setNotice({ tone: "attention", text: t("mcp.refresh.failed") });
    } finally {
      setRefreshPending(false);
    }
  }

  async function applyConfiguration(serverId?: string) {
    if (
      applyPending ||
      management.runtimeUncertain ||
      management.configurationApply === "applying"
    )
      return;
    setApplyPending(true);
    setNotice(null);
    try {
      const result = await onApply(serverId);
      if (!serverId || result.outcome !== "started")
        setNotice({
          tone: result.outcome === "started" ? "quiet" : "attention",
          text: t(`mcp.apply.${result.outcome}`),
        });
    } catch (caught) {
      // A result of an older generation: nothing of it is shown.
      if (isStaleHostCommand(caught)) return;
      setNotice({ tone: "attention", text: t("mcp.apply.unavailable") });
    } finally {
      setApplyPending(false);
    }
  }

  function renderGroup(
    label: string,
    servers: McpServer[],
    showHeading = true,
  ) {
    if (servers.length === 0) return null;
    return (
      <section
        className={showHeading ? "mcp-group" : "mcp-group mcp-group-unlabelled"}
        aria-label={label}
      >
        {showHeading && (
          <header>
            <h2>{label}</h2>
            <span>{servers.length}</span>
          </header>
        )}
        <ul className="mcp-server-list">
          {servers.map((server) => (
            <McpServerRow
              key={server.id}
              server={server}
              applying={isServerApplying(server)}
              selected={selected?.id === server.id}
              controlsDisabled={
                serverActionsLocked ||
                authorizationTarget === server.id ||
                server.connectionTest.status === "testing"
              }
              onOpen={openServer}
              onToggle={requestServerEnablement}
              onEdit={openReplacement}
              onRequestDelete={(server, trigger) =>
                openConfirmation("delete", server, trigger)
              }
            />
          ))}
        </ul>
      </section>
    );
  }

  function renderBanner() {
    if (management.managementHealth === "outcome_unknown")
      return (
        <Alert variant="danger" className="mcp-state-banner">
          <Icon name="warning" />
          <div>
            <strong>{t("mcp.banner.outcome_unknown.title")}</strong>
            <p>{t("mcp.banner.outcome_unknown.body")}</p>
          </div>
        </Alert>
      );
    if (management.runtimeUncertain)
      return (
        <Alert variant="warning" className="mcp-state-banner">
          <Icon name="warning" />
          <div>
            <strong>{t("mcp.banner.runtime_unknown.title")}</strong>
            <p>{t("mcp.banner.runtime_unknown.body")}</p>
          </div>
        </Alert>
      );
    if (management.managementHealth === "recovery_required")
      return (
        <Alert variant="warning" className="mcp-state-banner">
          <Icon name="warning" />
          <div>
            <strong>
              {t(
                // Without a list to show, the saved one was not read.
                management.desiredGeneration === null
                  ? "mcp.unavailable_title"
                  : "mcp.banner.recovery.title",
              )}
            </strong>
            <p>
              {t(
                management.desiredGeneration === null
                  ? "mcp.banner.read_failed.body"
                  : "mcp.banner.recovery.body",
              )}
            </p>
          </div>
        </Alert>
      );
    if (management.configurationApply === "applying")
      return (
        <Alert variant="neutral" className="mcp-state-banner">
          <Icon name="refresh" />
          <div>
            <strong>{t("mcp.banner.applying.title")}</strong>
            <p>{t("mcp.banner.applying.body")}</p>
          </div>
        </Alert>
      );
    if (management.authorizationOperation.kind !== "idle")
      return (
        <Alert variant="neutral" className="mcp-state-banner">
          <Icon name="refresh" />
          <div>
            <strong>
              {t(
                management.servers.some(
                  (server) => server.authorizationStatus === "refreshing",
                )
                  ? "mcp.authorization_status.refreshing"
                  : "mcp.banner.authorization.title",
              )}
            </strong>
            <p>{t("mcp.banner.authorization.body")}</p>
          </div>
        </Alert>
      );
    if (
      management.configurationApply === "failed" ||
      management.applyFailureCount > 0
    )
      return (
        <Alert variant="warning" className="mcp-state-banner">
          <Icon name="warning" />
          <div>
            <strong>{t("mcp.banner.apply_failed.title")}</strong>
            <p>{t("mcp.banner.apply_failed.body")}</p>
          </div>
          <Button
            variant="secondary"
            size="sm"
            disabled={disabled || applyPending}
            onClick={() => void applyConfiguration()}
          >
            {t("mcp.apply.action")}
          </Button>
        </Alert>
      );
    if (management.runtimeAlignment === "restart_required")
      return (
        <Alert variant="warning" className="mcp-state-banner">
          <Icon name="warning" />
          <div>
            <strong>{t("mcp.banner.apply_failed.title")}</strong>
            <p>{t("mcp.banner.apply_failed.body")}</p>
          </div>
          <Button
            variant="secondary"
            size="sm"
            disabled={disabled || applyPending}
            onClick={() => void applyConfiguration()}
          >
            {t("mcp.apply.action")}
          </Button>
        </Alert>
      );
    if (management.runtimeAlignment === "unknown" && managementReady)
      return (
        <Alert variant="warning" className="mcp-state-banner">
          <Icon name="warning" />
          <div>
            <strong>{t("mcp.banner.alignment_unknown.title")}</strong>
            <p>{t("mcp.banner.alignment_unknown.body")}</p>
          </div>
        </Alert>
      );
    if (management.availability === "unavailable" && managementReady)
      return (
        <Alert variant="neutral" className="mcp-state-banner">
          <Icon name="mcp" />
          <div>
            <strong>{t("mcp.banner.runtime_unavailable.title")}</strong>
            <p>{t("mcp.banner.runtime_unavailable.body")}</p>
          </div>
        </Alert>
      );
    return null;
  }

  function nextActionCard(
    titleText: string,
    bodyText: string,
    action?: ReactNode,
    detail?: ReactNode,
  ) {
    return (
      <section className="mcp-next-action" aria-labelledby="mcp-next-action">
        <div>
          <Icon name="warning" />
          <span>
            <strong id="mcp-next-action">{titleText}</strong>
            <p>{bodyText}</p>
            {detail}
          </span>
        </div>
        {action}
      </section>
    );
  }

  function renderNextAction(server: McpServer) {
    const serverBusy = selectedActionsLocked;
    if (server.connection === null)
      return nextActionCard(
        t("mcp.detail.connection_unavailable"),
        t("mcp.detail.connection_unavailable_help"),
      );

    if (isServerApplying(server))
      return nextActionCard(
        t("mcp.banner.applying.title"),
        t("mcp.banner.applying.body"),
      );

    if (server.approvalStatus === "unapproved")
      return nextActionCard(
        t("mcp.approval.required"),
        t("mcp.approval.help"),
        capabilities.connectionApproval ? (
          <Button
            variant="primary"
            size="sm"
            disabled={serverBusy}
            onClick={() =>
              void mutateServer((generation) =>
                onApprove(generation, server.id),
              )
            }
          >
            {t("mcp.approval.action")}
          </Button>
        ) : undefined,
      );

    if (!server.desiredEnabled) return null;

    if (
      server.authorizationStatus === "refreshing" ||
      server.applyStatus === "waiting_auth"
    )
      return nextActionCard(
        t(
          server.authorizationStatus === "refreshing"
            ? "mcp.authorization_status.refreshing"
            : "mcp.apply_status.waiting_auth",
        ),
        t("mcp.next.authorization_recovery.body"),
      );

    if (!["not_required", "ready"].includes(server.authorizationStatus)) {
      const operation = management.authorizationOperation;
      if (operation.kind !== "idle" && operation.serverId === server.id)
        return nextActionCard(
          t("mcp.next.authorization.title"),
          t(`mcp.authorization_phase.${operation.kind}`),
          <Button
            variant="secondary"
            size="sm"
            disabled={disabled || cancelPending}
            onClick={() => void cancelAuthorization()}
          >
            {t("mcp.authorization.cancel")}
          </Button>,
        );

      if (server.authMode === "oauth") {
        const clientSecretMissing =
          server.connection?.kind === "streamable_http" &&
          server.connection.registrationKind === "pre_registered" &&
          server.connection.clientSecretStatus === "missing";
        return nextActionCard(
          t(`mcp.authorization_status.${server.authorizationStatus}`),
          operation.kind !== "idle"
            ? t("mcp.authorization.busy")
            : clientSecretMissing &&
                (!capabilities.secretCapture ||
                  server.authorizationStatus === "capability_unavailable")
              ? t("mcp.capability.capture_unavailable")
              : t("mcp.next.authorization.body"),
          operation.kind === "idle" &&
            capabilities.oauth &&
            server.canAuthorize &&
            server.authorizationStatus !== "capability_unavailable" &&
            !clientSecretMissing ? (
            <Button
              variant="primary"
              size="sm"
              disabled={serverBusy}
              onClick={() => void authorizeServer(server)}
            >
              {server.authorizationStatus === "reauth_required"
                ? t("mcp.authorization.again")
                : t("mcp.authorization.action")}
            </Button>
          ) : clientSecretMissing &&
            capabilities.secretCapture &&
            server.authorizationStatus !== "capability_unavailable" ? (
            <Button
              variant="primary"
              size="sm"
              onClick={() =>
                connectionSection.current?.scrollIntoView({ block: "start" })
              }
            >
              {t("mcp.next.configure_credentials")}
            </Button>
          ) : undefined,
          operation.kind === "idle" && server.authorizationFailure ? (
            <McpAuthorizationFailureDetail
              failure={server.authorizationFailure}
            />
          ) : undefined,
        );
      }

      return nextActionCard(
        t(`mcp.authorization_status.${server.authorizationStatus}`),
        capabilities.secretCapture
          ? t("mcp.next.credentials.body")
          : t("mcp.capability.capture_unavailable"),
        capabilities.secretCapture ? (
          <Button
            variant="primary"
            size="sm"
            onClick={() =>
              connectionSection.current?.scrollIntoView({ block: "start" })
            }
          >
            {t("mcp.next.configure_credentials")}
          </Button>
        ) : undefined,
      );
    }

    if (server.applyStatus === "capacity")
      return nextActionCard(
        t("mcp.apply_status.capacity"),
        t("mcp.next.capacity.body"),
        <Button
          variant="primary"
          size="sm"
          disabled={applyPending || mutationLocked}
          onClick={() => void applyConfiguration(server.id)}
        >
          {t("mcp.next.retry_connection.action")}
        </Button>,
      );

    if (server.runtimeStatus === "disconnected")
      return nextActionCard(
        t("mcp.status.disconnected"),
        t(
          server.connectionRecovery === "stopped"
            ? "mcp.next.disconnected.stopped.body"
            : "mcp.next.disconnected.reconnecting.body",
        ),
        <Button
          variant="primary"
          size="sm"
          disabled={refreshLocked}
          onClick={() => void refreshCatalog()}
        >
          {t("mcp.next.disconnected.action")}
        </Button>,
        server.diagnostic ? (
          <p>{t(`mcp.diagnostic.${server.diagnostic}`)}</p>
        ) : undefined,
      );

    if (server.runtimeStatus !== "ready") {
      const needsApply =
        server.runtimeStatus === "not_loaded" &&
        ["pending", "rejected", "failed"].includes(server.applyStatus);
      const diagnostic =
        server.diagnostic && t(`mcp.diagnostic.${server.diagnostic}`);
      return nextActionCard(
        t(`mcp.status.${server.runtimeStatus}`),
        server.runtimeStatus === "invalid_catalog"
          ? t("mcp.next.invalid_catalog.body")
          : diagnostic || t("mcp.next.retry_connection.body"),
        server.runtimeStatus === "invalid_catalog" ? undefined : (
          <>
            <Button
              variant="primary"
              size="sm"
              disabled={
                needsApply ? applyPending || mutationLocked : refreshLocked
              }
              onClick={() =>
                void (needsApply
                  ? applyConfiguration(server.id)
                  : refreshCatalog())
              }
            >
              {t("mcp.next.retry_connection.action")}
            </Button>
            {server.authMode === "oauth" &&
              capabilities.oauth &&
              server.canAuthorize && (
                <Button
                  variant="secondary"
                  size="sm"
                  disabled={serverBusy}
                  onClick={() => void authorizeServer(server)}
                >
                  {t("mcp.authorization.again")}
                </Button>
              )}
          </>
        ),
      );
    }

    const discoveredTools = server.tools.filter((tool) => tool.discovered);
    if (discoveredTools.length > 0 && server.newTaskAccess === "not_allowed")
      return nextActionCard(
        t("mcp.next.choose_tools.title"),
        t("mcp.next.choose_tools.body", { count: discoveredTools.length }),
        <Button
          variant="primary"
          size="sm"
          disabled={serverBusy}
          onClick={() =>
            toolSection.current?.scrollIntoView({ block: "start" })
          }
        >
          {t("mcp.next.choose_tools.action")}
        </Button>,
      );

    return null;
  }

  const empty = management.servers.length === 0;
  const noResults = !empty && visibleServers.length === 0;
  const unavailable = management.managementHealth === "unavailable";
  const frozenWithoutDesired =
    management.desiredGeneration === null && !unavailable;
  const refreshing = refreshPending || management.operation === "refreshing";
  const refreshLabel = t(
    refreshing ? "mcp.refresh.refreshing" : "mcp.refresh.action",
  );
  const showAddressHelp =
    sensitiveEndpoint || (endpoint.length > 0 && !addressValid);
  const connectionSourceChanged =
    editConnection &&
    (editConnection.kind === "streamable_http"
      ? address !== editConnection.endpoint
      : editArgv?.[0] !== editConnection.command);
  const nextAction =
    paneState?.kind === "server" && selected
      ? renderNextAction(selected)
      : null;
  const oauthClientFields = (
    <>
      <label>
        <span>{t("mcp.add.client_id")}</span>
        <Input
          autoComplete="off"
          value={clientId}
          onChange={(event) => setClientId(event.target.value)}
        />
      </label>
      <label>
        <span>{t("mcp.add.client_auth_method")}</span>
        <SelectField
          value={tokenEndpointAuthMethod}
          onValueChange={(value) =>
            setTokenEndpointAuthMethod(value as typeof tokenEndpointAuthMethod)
          }
          options={[
            {
              value: "none",
              label: t("mcp.client_auth.none"),
            },
            {
              value: "client_secret_basic",
              label: t("mcp.client_auth.client_secret_basic"),
              disabled:
                !capabilities.secretCapture &&
                existingOAuthClientAuthMethod !== "client_secret_basic",
            },
            {
              value: "client_secret_post",
              label: t("mcp.client_auth.client_secret_post"),
              disabled:
                !capabilities.secretCapture &&
                existingOAuthClientAuthMethod !== "client_secret_post",
            },
          ]}
          aria-label={t("mcp.add.client_auth_method")}
        />
        {!capabilities.secretCapture && (
          <small>{t("mcp.auth.oauth_secret_locked")}</small>
        )}
      </label>
    </>
  );
  const authenticationFields = editingStdio ? (
    <>
      <fieldset className="mcp-draft-options" disabled={savePending}>
        <legend>{t("mcp.add.authentication")}</legend>
        {(["none", "static"] as const).map((mode) => (
          <label className="mcp-draft-option" key={mode}>
            <input
              type="radio"
              name="mcp-stdio-auth-mode"
              checked={stdioAuthMode === mode}
              disabled={mode === "static" && staticAuthLocked}
              onChange={() => {
                setStdioAuthMode(mode);
                if (mode === "none") setEnvironmentNames([]);
                else if (environmentNames.length === 0)
                  setEnvironmentNames([""]);
              }}
            />
            <span>
              {t(`mcp.auth.${mode}`)}
              {mode === "static" && staticAuthLocked && (
                <small>{t("mcp.auth.static_locked")}</small>
              )}
            </span>
          </label>
        ))}
      </fieldset>
      {stdioAuthMode === "static" && (
        <>
          <McpTextRows
            label={t("mcp.add.environment")}
            addLabel={t("mcp.add.environment_name")}
            values={environmentNames}
            onChange={setEnvironmentNames}
          />
          <p className="mcp-form-intro">{t("mcp.edit.secret_help")}</p>
        </>
      )}
    </>
  ) : (
    <>
      <fieldset className="mcp-draft-options" disabled={savePending}>
        <legend>{t("mcp.add.authentication")}</legend>
        {(["none", "static", "oauth"] as const).map((mode) => (
          <label className="mcp-draft-option" key={mode}>
            <input
              type="radio"
              name="mcp-auth-mode"
              checked={authMode === mode}
              disabled={
                (mode === "oauth" && !capabilities.oauth) ||
                (mode === "static" && staticAuthLocked)
              }
              onChange={() => {
                setAuthMode(mode);
                if (mode !== "static") setHeaderNames([]);
              }}
            />
            <span>
              {t(`mcp.auth.${mode}`)}
              {mode === "static" && staticAuthLocked && (
                <small>{t("mcp.auth.static_locked")}</small>
              )}
            </span>
          </label>
        ))}
      </fieldset>
      {authMode === "static" && (
        <>
          <McpTextRows
            label={t("mcp.add.headers")}
            addLabel={t("mcp.add.header_name")}
            values={headerNames}
            onChange={setHeaderNames}
          />
          <p className="mcp-form-intro">{t("mcp.edit.secret_help")}</p>
        </>
      )}
      {authMode === "oauth" && (
        <fieldset className="mcp-draft-options" disabled={savePending}>
          <legend>{t("mcp.add.oauth_client")}</legend>
          {(["automatic", "pre_registered"] as const).map((kind) => (
            <label className="mcp-draft-option" key={kind}>
              <input
                type="radio"
                name="mcp-edit-oauth-client"
                checked={registrationKind === kind}
                onChange={() => setRegistrationKind(kind)}
              />
              <span>
                {t(
                  kind === "automatic"
                    ? "mcp.add.oauth_client.automatic"
                    : "mcp.add.oauth_client.existing",
                )}
              </span>
            </label>
          ))}
          {registrationKind === "pre_registered" && oauthClientFields}
        </fieldset>
      )}
    </>
  );
  const operationNotice = notice && (
    <p
      className="mcp-operation-notice"
      data-tone={notice.tone}
      aria-live="polite"
    >
      {notice.text}
    </p>
  );

  return (
    <section
      className="mcp-page"
      data-plugins={pluginNavigation ? "true" : undefined}
      aria-labelledby="mcp-title"
    >
      <>
        <div className="mcp-page-inner">
          <header className="mcp-header">
            <div>
              <h1 id="mcp-title" ref={title} tabIndex={-1}>
                {t("mcp.title")}
              </h1>
              <p>{t("mcp.subtitle")}</p>
            </div>
            {!unavailable && !frozenWithoutDesired && (
              <div className="mcp-header-actions">
                {pluginNavigation && (
                  <HeaderSearchInput
                    label={t("plugins.search")}
                    clearLabel={t("mcp.clear_search")}
                    value={query}
                    onChange={onQuery}
                  />
                )}

                {!empty && (
                  <>
                    <Button
                      variant="ghost"
                      size="icon"
                      className="mcp-refresh-button aria-busy:[&_svg]:animate-spin motion-reduce:[&_svg]:animate-none"
                      aria-label={refreshLabel}
                      aria-busy={refreshing}
                      title={refreshLabel}
                      disabled={refreshLocked}
                      onClick={() => void refreshCatalog()}
                    >
                      <Icon name="refresh" />
                    </Button>
                    {!pluginNavigation && (
                      <HeaderSearch
                        label={t("mcp.search_placeholder")}
                        clearLabel={t("mcp.clear_search")}
                        value={query}
                        onChange={onQuery}
                      />
                    )}
                  </>
                )}
                <Button
                  className="mcp-create-button"
                  variant="primary"
                  size="sm"
                  aria-haspopup="dialog"
                  disabled={mutationLocked}
                  onClick={(event) => openAdd(event.currentTarget)}
                >
                  <Icon name="plus" />
                  {t(pluginNavigation ? "plugins.add" : "mcp.add.action")}
                </Button>
              </div>
            )}
          </header>
          {pluginNavigation}

          {installationOperations
            .filter(
              (operation) =>
                operation.phase !== "ready" && operation.phase !== "cancelled",
            )
            .map((operation) => (
              <McpInstallationCard
                key={operation.serverId}
                operation={operation}
                disabled={disabled}
                secretMaxBytes={capabilities.secretMaxBytes}
                onCancelInstallation={onCancelInstallation}
                onCaptureInstallation={onCaptureInstallation}
              />
            ))}
          {renderBanner()}
          {management.retainedMemberCount > 0 && (
            <p className="mcp-operation-notice" aria-live="polite">
              {t("mcp.retained.summary", {
                count: management.retainedMemberCount,
              })}
            </p>
          )}

          {paneState === null && operationNotice}

          {unavailable ? (
            <div className="mcp-placeholder">
              <span>
                <Icon name="warning" />
              </span>
              <h2>{t("mcp.unavailable_title")}</h2>
              <p>{t("mcp.unavailable_body")}</p>
            </div>
          ) : frozenWithoutDesired ? null : empty ? (
            <div className="mcp-empty-state">
              <p>{t("mcp.empty_title")}</p>
              <p>{t("mcp.empty_agent_hint")}</p>
            </div>
          ) : noResults ? (
            <div className="mcp-placeholder">
              <span>
                <Icon name="search" />
              </span>
              <h2>{t("mcp.no_results_title")}</h2>
              <p>{t("mcp.no_results_body", { query: query.trim() })}</p>
            </div>
          ) : (
            <div className="mcp-groups">
              {renderGroup(t("mcp.section.attention"), attention)}
              {renderGroup(t("mcp.section.available"), available, false)}
              {renderGroup(t("mcp.section.disabled"), disabledServers, false)}
            </div>
          )}
        </div>

        {paneState !== null && (
          <McpServiceDialog
            form={adding || paneState.kind === "replace"}
            closeLocked={paneCloseLocked}
            headingRef={paneHeading}
            onClose={closePane}
          >
            <header>
              <div>
                <Dialog.Title ref={paneHeading} tabIndex={-1}>
                  {paneState.kind === "add"
                    ? t(
                        reviewingDraft
                          ? "mcp.add.confirm_title"
                          : "mcp.add.title",
                      )
                    : paneState.kind === "replace"
                      ? t("mcp.edit.title")
                      : selected?.displayName}
                </Dialog.Title>
                {selected && !nextAction && (
                  <Dialog.Description
                    className={
                      paneState.kind === "replace" ? "sr-only" : undefined
                    }
                  >
                    {paneState.kind === "replace"
                      ? selected.displayName
                      : t(
                          selected.desiredEnabled
                            ? "mcp.desired.enabled"
                            : "mcp.desired.disabled",
                        )}
                  </Dialog.Description>
                )}
              </div>
              <button
                type="button"
                className="icon-button focus-ring"
                aria-label={t("common.close")}
                disabled={paneCloseLocked}
                onClick={closePane}
              >
                <Icon name="close" />
              </button>
            </header>

            {reviewingDraft ? (
              <form
                key="confirm-draft"
                className="mcp-add-form"
                onSubmit={(event) => {
                  event.preventDefault();
                  void saveConnection();
                }}
              >
                <div className="mcp-add-fields">
                  {operationNotice}
                  <Dialog.Description className="mcp-form-intro">
                    {draftDetection && t(`mcp.add.detected.${draftDetection}`)}
                  </Dialog.Description>
                  <dl className="mcp-connection-summary">
                    <div>
                      <dt>{t("mcp.add.name")}</dt>
                      <dd>{serviceName}</dd>
                    </div>
                    <div>
                      <dt>{t("mcp.add.endpoint")}</dt>
                      <dd>
                        <code>{address}</code>
                      </dd>
                    </div>
                  </dl>
                  <fieldset
                    className="mcp-draft-options"
                    disabled={savePending}
                  >
                    <legend>{t("mcp.add.authentication")}</legend>
                    {draftAuthModes.map((mode) => (
                      <label className="mcp-draft-option" key={mode}>
                        <input
                          type="radio"
                          name="mcp-draft-auth"
                          checked={draftAuth === mode}
                          disabled={mode === "oauth" && !draftOAuthAvailable}
                          onChange={() => setDraftAuth(mode)}
                        />
                        <span>
                          {t(`mcp.add.auth_mode.${mode}`)}{" "}
                          {detectedAuth === mode && (
                            <small>{t("mcp.add.detected_label")}</small>
                          )}
                        </span>
                      </label>
                    ))}
                  </fieldset>
                  {draftAuth === "oauth" ? (
                    <>
                      <fieldset
                        className="mcp-draft-options"
                        disabled={savePending || !draftOAuthAvailable}
                      >
                        <legend>{t("mcp.add.oauth_client")}</legend>
                        {draftOAuthClients.map((client) => (
                          <label className="mcp-draft-option" key={client}>
                            <input
                              type="radio"
                              name="mcp-draft-oauth"
                              checked={draftOAuthClient === client}
                              disabled={
                                client === "automatic" &&
                                draftDetection !== "oauth_automatic"
                              }
                              onChange={() => setDraftOAuthClient(client)}
                            />
                            <span>
                              {t(`mcp.add.oauth_client.${client}`)}{" "}
                              {client === "automatic" &&
                                draftDetection === "oauth_automatic" && (
                                  <small>{t("mcp.add.detected_label")}</small>
                                )}
                            </span>
                          </label>
                        ))}
                      </fieldset>
                      {draftOAuthClient === "existing" && (
                        <fieldset
                          className="mcp-draft-options"
                          disabled={savePending || !draftOAuthAvailable}
                        >
                          {oauthClientFields}
                        </fieldset>
                      )}
                      <p className="mcp-form-intro">
                        {t(
                          draftOAuthAvailable
                            ? "mcp.add.oauth_after_save"
                            : "mcp.add.oauth_unavailable",
                        )}
                      </p>
                    </>
                  ) : (
                    <details className="mcp-advanced mcp-form-advanced">
                      <summary>
                        <span>{t("mcp.add.request_headers")}</span>
                        <Icon name="chevron" />
                      </summary>
                      <fieldset
                        className="mcp-draft-headers"
                        disabled={savePending || !capabilities.secretCapture}
                      >
                        {draftHeaders.map((header, index) => (
                          <div className="mcp-draft-header" key={index}>
                            <label>
                              <span>{t("mcp.add.request_header_name")}</span>
                              <Input
                                value={header.name}
                                autoComplete="off"
                                onChange={(event) => {
                                  const name = event.target.value;
                                  setDraftHeaders(
                                    draftHeaders.map((row, i) =>
                                      i === index ? { ...row, name } : row,
                                    ),
                                  );
                                }}
                              />
                            </label>
                            <label>
                              <span>{t("mcp.add.request_header_value")}</span>
                              <Input
                                type="password"
                                value={header.value}
                                autoComplete="off"
                                onChange={(event) => {
                                  const value = event.target.value;
                                  setDraftHeaders(
                                    draftHeaders.map((row, i) =>
                                      i === index ? { ...row, value } : row,
                                    ),
                                  );
                                }}
                              />
                            </label>
                            <Button
                              type="button"
                              variant="secondary"
                              size="sm"
                              aria-label={t("mcp.add.remove_row")}
                              onClick={() =>
                                setDraftHeaders(
                                  draftHeaders.filter((_, i) => i !== index),
                                )
                              }
                            >
                              <Icon name="close" />
                            </Button>
                          </div>
                        ))}
                        <Button
                          type="button"
                          variant="secondary"
                          size="sm"
                          disabled={draftHeaders.length >= 4}
                          onClick={() =>
                            setDraftHeaders([
                              ...draftHeaders,
                              { name: "", value: "" },
                            ])
                          }
                        >
                          {t("mcp.add.request_header_add")}
                        </Button>
                      </fieldset>
                    </details>
                  )}
                </div>
                <footer>
                  <Button
                    type="button"
                    variant="secondary"
                    size="sm"
                    className="min-w-24"
                    disabled={paneCloseLocked}
                    onClick={() => {
                      setVerifiedDraft(null);
                      setDraftHeaders([]);
                      setClientId("");
                      setTokenEndpointAuthMethod("none");
                      setNotice(null);
                    }}
                  >
                    {t("mcp.add.back")}
                  </Button>
                  <Button
                    type="submit"
                    variant="primary"
                    size="sm"
                    className="min-w-24"
                    disabled={
                      !draftVerified ||
                      !finalDraftValid ||
                      mutationLocked ||
                      savePending
                    }
                  >
                    {t(savePending ? "mcp.add.adding" : "mcp.add.submit")}
                  </Button>
                </footer>
              </form>
            ) : paneState?.kind === "add" || paneState?.kind === "replace" ? (
              <form
                key="connection-fields"
                className="mcp-add-form"
                onSubmit={(event) => {
                  event.preventDefault();
                  void (adding ? verifyDraft() : saveConnection());
                }}
              >
                <div className="mcp-add-fields">
                  {operationNotice}
                  {displayNameField}
                  {editingStdio ? (
                    <>
                      {structuredArgv === null ? (
                        <label>
                          <span>{t("mcp.add.command")}</span>
                          <Input
                            autoComplete="off"
                            value={commandLine}
                            placeholder="npx -y @modelcontextprotocol/server-filesystem /workspace"
                            onChange={(event) =>
                              setCommandLine(event.target.value)
                            }
                          />
                          <small>{t("mcp.add.command_help")}</small>
                        </label>
                      ) : (
                        <fieldset className="mcp-structured-command">
                          <legend>{t("mcp.add.structured_command")}</legend>
                          <label>
                            <span>{t("mcp.add.executable")}</span>
                            <Input
                              autoComplete="off"
                              value={structuredArgv[0]}
                              onChange={(event) =>
                                setStructuredArgv([
                                  event.target.value,
                                  ...structuredArgv.slice(1),
                                ])
                              }
                            />
                          </label>
                          {structuredArgv.slice(1).map((argument, index) => (
                            <div className="mcp-argument-row" key={index}>
                              <label>
                                <span>
                                  {t("mcp.add.argument")} {index + 1}
                                </span>
                                <Input
                                  autoComplete="off"
                                  value={argument}
                                  onChange={(event) =>
                                    setStructuredArgv(
                                      structuredArgv.map((value, position) =>
                                        position === index + 1
                                          ? event.target.value
                                          : value,
                                      ),
                                    )
                                  }
                                />
                              </label>
                              <Button
                                type="button"
                                variant="ghost"
                                size="icon"
                                aria-label={t("mcp.add.remove_argument", {
                                  index: index + 1,
                                })}
                                title={t("mcp.add.remove_argument", {
                                  index: index + 1,
                                })}
                                disabled={savePending}
                                onClick={() =>
                                  setStructuredArgv(
                                    structuredArgv.filter(
                                      (_, position) => position !== index + 1,
                                    ),
                                  )
                                }
                              >
                                <Icon name="trash" />
                              </Button>
                            </div>
                          ))}
                          <button
                            type="button"
                            className="mcp-add-row focus-ring"
                            disabled={
                              savePending || structuredArgv.length > 128
                            }
                            onClick={() =>
                              setStructuredArgv([...structuredArgv, ""])
                            }
                          >
                            <Icon name="plus" /> {t("mcp.add.add_argument")}
                          </button>
                          <Button
                            type="button"
                            variant="ghost"
                            onClick={() => {
                              setCommandLine(
                                structuredArgv
                                  .map((value) => commandLineToken(value))
                                  .join(" "),
                              );
                              setStructuredArgv(null);
                            }}
                          >
                            {t("mcp.add.edit_command_line")}
                          </Button>
                        </fieldset>
                      )}
                      <label>
                        <span>{t("mcp.add.cwd")}</span>
                        <Input
                          autoComplete="off"
                          value={cwd}
                          onChange={(event) => setCwd(event.target.value)}
                        />
                      </label>
                    </>
                  ) : (
                    <label>
                      <span id="mcp-add-endpoint-label">
                        {t("mcp.add.endpoint")}
                      </span>
                      <Input
                        autoComplete="off"
                        type={sensitiveEndpoint ? "password" : "text"}
                        inputMode="url"
                        placeholder="https://mcp.example.com"
                        value={endpoint}
                        maxLength={4096}
                        disabled={savePending || draftProbePending}
                        aria-labelledby="mcp-add-endpoint-label"
                        aria-describedby={
                          showAddressHelp ? "mcp-add-endpoint-help" : undefined
                        }
                        aria-invalid={endpoint.length > 0 && !addressValid}
                        onChange={(event) => setEndpoint(event.target.value)}
                      />
                      {showAddressHelp && (
                        <small id="mcp-add-endpoint-help">
                          {sensitiveEndpoint
                            ? t("mcp.add.sensitive_endpoint_replace")
                            : t("mcp.add.endpoint_help")}
                        </small>
                      )}
                    </label>
                  )}
                  {!adding && authenticationFields}
                  {!adding &&
                    connectionSourceChanged &&
                    selected?.authMode !== "none" && (
                      <p className="mcp-form-intro">
                        {t("mcp.edit.reauthenticate")}
                      </p>
                    )}
                </div>
                <footer>
                  <Button
                    type="button"
                    variant="secondary"
                    size="sm"
                    className="min-w-24"
                    disabled={paneCloseLocked}
                    onClick={closePane}
                  >
                    {t("common.cancel")}
                  </Button>
                  <Button
                    type="submit"
                    variant="primary"
                    size="sm"
                    className="min-w-24"
                    disabled={
                      !(adding ? addDetailsValid : replacementValid) ||
                      mutationLocked ||
                      savePending ||
                      draftProbePending
                    }
                  >
                    {draftProbePending
                      ? t("mcp.add.probing")
                      : savePending
                        ? t("mcp.add.adding")
                        : paneState?.kind === "replace"
                          ? t("mcp.edit.submit")
                          : t("mcp.add.continue")}
                  </Button>
                </footer>
              </form>
            ) : selected ? (
              <div className="mcp-detail-body">
                {operationNotice}
                {nextAction}
                {!selected.desiredEnabled &&
                  selected.taskReferenceCount > 0 && (
                    <p className="mcp-operation-notice">
                      {t("mcp.retained.disabled_body")}
                    </p>
                  )}

                {!nextAction && selected.diagnostic && (
                  <section className="mcp-diagnostic">
                    <h3>{t("mcp.detail.diagnostic")}</h3>
                    <p>{t(`mcp.diagnostic.${selected.diagnostic}`)}</p>
                  </section>
                )}
                {management.redacted && (
                  <p className="mcp-redaction-notice">
                    <Icon name="warning" />
                    {t("mcp.redacted")}
                  </p>
                )}

                {(selected.tools.length > 0 ||
                  selected.runtimeStatus === "ready") && (
                  <section className="mcp-tool-catalog" ref={toolSection}>
                    <header>
                      <div>
                        <h3 id={toolPermissionsId}>
                          {t("mcp.detail.tool_permissions")}
                        </h3>
                        <p>{t("mcp.detail.tool_help")}</p>
                      </div>
                      <span>
                        {t("mcp.detail.allowed_count", {
                          allowed: selected.tools.filter(
                            (tool) => tool.desiredAllowed,
                          ).length,
                          total: selected.tools.length,
                        })}
                      </span>
                    </header>
                    {selected.tools.length === 0 ? (
                      <p className="mcp-no-tools">{t("mcp.detail.no_tools")}</p>
                    ) : (
                      <ul
                        className="mcp-tool-list"
                        aria-labelledby={toolPermissionsId}
                        role="list"
                        tabIndex={0}
                      >
                        {selected.tools.map((tool, index) => {
                          const status = !tool.discovered
                            ? "mcp.tool.not_discovered"
                            : tool.desiredAllowed && !tool.availableToNewTasks
                              ? "mcp.tool.allowed_not_available"
                              : null;
                          const statusId = `${toolPermissionsId}-${index}`;
                          return (
                            <li key={tool.name}>
                              <div className="mcp-tool-info">
                                <code>{tool.name}</code>
                                {status && (
                                  <span
                                    className="mcp-tool-status"
                                    id={statusId}
                                  >
                                    {t(status)}
                                  </span>
                                )}
                              </div>
                              <label className="mcp-tool-toggle">
                                <span className="sr-only">
                                  {t("mcp.tool.toggle", { name: tool.name })}
                                </span>
                                <Checkbox.Root
                                  className="size-[18px] rounded-[5px]"
                                  aria-describedby={
                                    status ? statusId : undefined
                                  }
                                  checked={tool.desiredAllowed}
                                  disabled={
                                    selectedActionsLocked ||
                                    selected.connection === null
                                  }
                                  onCheckedChange={() => {
                                    const names = selected.tools
                                      .filter((candidate) =>
                                        candidate.name === tool.name
                                          ? !tool.desiredAllowed
                                          : candidate.desiredAllowed,
                                      )
                                      .map((candidate) => candidate.name);
                                    void mutateServer((generation) =>
                                      onSetAllowedTools(
                                        generation,
                                        selected.id,
                                        names,
                                      ),
                                    );
                                  }}
                                >
                                  <Checkbox.Indicator>✓</Checkbox.Indicator>
                                </Checkbox.Root>
                              </label>
                            </li>
                          );
                        })}
                      </ul>
                    )}
                    {selected.tools.some(
                      (tool) => tool.discovered && !tool.desiredAllowed,
                    ) && (
                      <div className="mcp-tool-actions">
                        <Button
                          variant="secondary"
                          size="sm"
                          disabled={
                            selectedActionsLocked ||
                            selected.connection === null
                          }
                          onClick={(event) =>
                            openConfirmation(
                              "allow_all",
                              selected,
                              event.currentTarget,
                            )
                          }
                        >
                          {t("mcp.detail.allow_all", {
                            count: selected.tools.filter(
                              (tool) => tool.discovered && !tool.desiredAllowed,
                            ).length,
                          })}
                        </Button>
                      </div>
                    )}
                  </section>
                )}

                <section className="mcp-detail-section" ref={connectionSection}>
                  <header>
                    <div>
                      <h3>{t("mcp.detail.connection_and_auth")}</h3>
                      <p>
                        {t(`mcp.transport.${selected.transport}`)} ·{" "}
                        {selected.authMode === "none"
                          ? t("mcp.authorization_status.not_required")
                          : t(`mcp.auth.${selected.authMode}`)}
                      </p>
                    </div>
                    <div className="mcp-connection-actions">
                      {selected.connection !== null &&
                        ["not_required", "ready"].includes(
                          selected.authorizationStatus,
                        ) && (
                          <Button
                            variant="ghost"
                            size="icon"
                            className="size-8 text-base text-(--ui-content-muted) disabled:opacity-50"
                            aria-label={t("mcp.test.action")}
                            title={t("mcp.test.action")}
                            disabled={selectedActionsLocked}
                            onClick={() => void testConnection(selected)}
                          >
                            <Icon name="test" />
                          </Button>
                        )}
                      <Button
                        variant="ghost"
                        size="icon"
                        className="size-8 text-base text-(--ui-content-muted) disabled:opacity-50"
                        aria-label={t("mcp.edit.action")}
                        title={t("mcp.edit.action")}
                        disabled={
                          selectedActionsLocked || selected.connection === null
                        }
                        onClick={() => openReplacement(selected)}
                      >
                        <Icon name="edit" />
                      </Button>
                    </div>
                  </header>

                  <div className="mcp-connection-overview">
                    {selected.connection?.kind === "stdio" ? (
                      <div>
                        <Icon name="mcp" />
                        <span>
                          <strong>{t("mcp.detail.executable")}</strong>
                          <code>{selected.connection.command}</code>
                        </span>
                      </div>
                    ) : selected.connection?.kind === "streamable_http" ? (
                      <div>
                        <Icon name="mcp" />
                        <span>
                          <strong>{t("mcp.add.endpoint")}</strong>
                          <code>{selected.connection.endpoint}</code>
                        </span>
                      </div>
                    ) : null}
                    {selected.connection !== null &&
                      selected.authMode !== "none" && (
                        <div
                          data-tone={
                            ["not_required", "ready"].includes(
                              selected.authorizationStatus,
                            )
                              ? "ready"
                              : "attention"
                          }
                        >
                          <Icon
                            name={
                              ["not_required", "ready"].includes(
                                selected.authorizationStatus,
                              )
                                ? "check"
                                : "warning"
                            }
                          />
                          <span>
                            <strong>{t("mcp.detail.authorization")}</strong>
                            <small>
                              {t(
                                `mcp.authorization_status.${selected.authorizationStatus}`,
                              )}
                            </small>
                          </span>
                        </div>
                      )}
                    {testFeedback && (
                      <div
                        data-tone={
                          testFeedback.icon === "check"
                            ? "ready"
                            : testFeedback.icon === "warning"
                              ? "attention"
                              : undefined
                        }
                        role="status"
                      >
                        <Icon name={testFeedback.icon} />
                        <span>
                          <strong>{t("mcp.detail.connection_test")}</strong>
                          <small>{testFeedback.text}</small>
                        </span>
                      </div>
                    )}
                  </div>

                  {selected.authMode === "static" && (
                    <ul className="mcp-secret-slots">
                      {(selected.connection?.kind === "stdio"
                        ? selected.connection.environment
                        : selected.connection?.kind === "streamable_http"
                          ? selected.connection.headers
                          : []
                      ).map((slot) => (
                        <li key={slot.name}>
                          <McpSecretInput
                            key={JSON.stringify([
                              selected.id,
                              management.desiredGeneration,
                              slot.name,
                            ])}
                            label={slot.name}
                            status={slot.status}
                            maxBytes={capabilities.secretMaxBytes}
                            disabled={
                              !capabilities.secretCapture ||
                              selectedActionsLocked ||
                              selected.approvalStatus !== "approved"
                            }
                            onSave={(secret) =>
                              mutateServer((generation) =>
                                onCaptureSecret(
                                  generation,
                                  selected.id,
                                  {
                                    kind:
                                      selected.transport === "stdio"
                                        ? "stdio_environment"
                                        : "http_header",
                                    name: slot.name,
                                  },
                                  secret,
                                ),
                              )
                            }
                          />
                        </li>
                      ))}
                    </ul>
                  )}

                  {selected.authMode === "oauth" &&
                    selected.connection?.kind === "streamable_http" &&
                    selected.connection.registrationKind === "pre_registered" &&
                    selected.connection.clientSecretStatus !==
                      "not_required" && (
                      <McpSecretInput
                        key={JSON.stringify([
                          selected.id,
                          management.desiredGeneration,
                          "oauth_client_secret",
                        ])}
                        label={t("mcp.secret.client_secret")}
                        status={selected.connection.clientSecretStatus}
                        maxBytes={capabilities.secretMaxBytes}
                        disabled={
                          !capabilities.secretCapture ||
                          selectedActionsLocked ||
                          selected.approvalStatus !== "approved"
                        }
                        onSave={(secret) =>
                          mutateServer((generation) =>
                            onCaptureSecret(
                              generation,
                              selected.id,
                              { kind: "oauth_client_secret" },
                              secret,
                            ),
                          )
                        }
                      />
                    )}

                  <details className="mcp-advanced">
                    <summary>
                      <span>{t("mcp.detail.advanced")}</span>
                      <Icon name="chevron" />
                    </summary>
                    <div className="mcp-advanced-content">
                      <form
                        className="mcp-rename-form"
                        onSubmit={(event) => {
                          event.preventDefault();
                          if (
                            !validMcpDisplayName(renameDraft) ||
                            renameDraft.trim() === selected.displayName
                          )
                            return;
                          void mutateServer((generation) =>
                            onRename(
                              generation,
                              selected.id,
                              renameDraft.trim(),
                            ),
                          );
                        }}
                      >
                        <label>
                          <span>{t("mcp.detail.display_name")}</span>
                          <Input
                            value={renameDraft}
                            maxLength={256}
                            disabled={
                              selectedActionsLocked ||
                              selected.connection === null
                            }
                            onChange={(event) =>
                              setRenameDraft(event.target.value)
                            }
                          />
                        </label>
                        <Button
                          type="submit"
                          variant="secondary"
                          size="sm"
                          disabled={
                            selectedActionsLocked ||
                            selected.connection === null ||
                            !validMcpDisplayName(renameDraft) ||
                            renameDraft.trim() === selected.displayName
                          }
                        >
                          {t("mcp.rename.action")}
                        </Button>
                      </form>
                      <dl className="mcp-connection-summary">
                        <div>
                          <dt>{t("mcp.detail.protocol")}</dt>
                          <dd>
                            {t(`mcp.negotiation.${selected.negotiation}`)}
                          </dd>
                        </div>
                        <div>
                          <dt>{t("mcp.add.timeout")}</dt>
                          <dd>
                            {selected.timeoutMs}
                            {selected.timeoutMs >
                              management.runtimeTimeoutLimitMs && (
                              <small>
                                {t("mcp.add.timeoutHelp", {
                                  limit: management.runtimeTimeoutLimitMs,
                                })}
                              </small>
                            )}
                          </dd>
                        </div>
                        <div>
                          <dt>{t("mcp.detail.authentication")}</dt>
                          <dd>{t(`mcp.auth.${selected.authMode}`)}</dd>
                        </div>
                        {selected.connection?.kind === "stdio" ? (
                          <>
                            <div>
                              <dt>{t("mcp.detail.arguments")}</dt>
                              <dd>
                                <McpCodeValues
                                  values={selected.connection.arguments}
                                  empty={t("mcp.summary.not_configured")}
                                />
                              </dd>
                            </div>
                            <div>
                              <dt>{t("mcp.detail.cwd")}</dt>
                              <dd>
                                {selected.connection.cwd === null ? (
                                  t("mcp.summary.not_configured")
                                ) : (
                                  <code>{selected.connection.cwd}</code>
                                )}
                              </dd>
                            </div>
                            <div>
                              <dt>{t("mcp.detail.environment_names")}</dt>
                              <dd>
                                <McpCodeValues
                                  values={selected.connection.environment.map(
                                    (slot) => slot.name,
                                  )}
                                  empty={t("mcp.summary.not_configured")}
                                />
                              </dd>
                            </div>
                          </>
                        ) : selected.connection?.kind === "streamable_http" ? (
                          <>
                            <div>
                              <dt>{t("mcp.detail.header_names")}</dt>
                              <dd>
                                <McpCodeValues
                                  values={selected.connection.headers.map(
                                    (slot) => slot.name,
                                  )}
                                  empty={t("mcp.summary.not_configured")}
                                />
                              </dd>
                            </div>
                            {selected.authMode === "oauth" && (
                              <>
                                <div>
                                  <dt>{t("mcp.detail.registration")}</dt>
                                  <dd>
                                    {t(
                                      `mcp.registration.${selected.connection.registrationKind}`,
                                    )}
                                  </dd>
                                </div>
                                {selected.connection.clientId !== null && (
                                  <div>
                                    <dt>{t("mcp.add.client_id")}</dt>
                                    <dd>
                                      <code>
                                        {selected.connection.clientId}
                                      </code>
                                    </dd>
                                  </div>
                                )}
                              </>
                            )}
                          </>
                        ) : null}
                      </dl>
                      <p className="mcp-existing-task-note">
                        {t("mcp.existing_tasks_note")}
                      </p>
                    </div>
                  </details>
                </section>

                <section className="mcp-server-controls">
                  {!selected.desiredEnabled &&
                    selected.approvalStatus === "approved" &&
                    selected.connection !== null && (
                      <Button
                        variant="secondary"
                        size="sm"
                        disabled={selectedActionsLocked}
                        onClick={(event) =>
                          requestServerEnablement(
                            selected,
                            true,
                            event.currentTarget,
                          )
                        }
                      >
                        {t("mcp.enable.action")}
                      </Button>
                    )}
                  {selected.desiredEnabled && selected.connection !== null && (
                    <Button
                      variant="secondary"
                      size="sm"
                      disabled={selectedActionsLocked}
                      onClick={(event) =>
                        requestServerEnablement(
                          selected,
                          false,
                          event.currentTarget,
                        )
                      }
                    >
                      {t("mcp.disable.action")}
                    </Button>
                  )}
                  <Button
                    variant="danger"
                    size="sm"
                    disabled={selectedActionsLocked}
                    onClick={(event) =>
                      openConfirmation("delete", selected, event.currentTarget)
                    }
                  >
                    <Icon name="trash" />
                    {t("mcp.delete.action")}
                  </Button>
                </section>
              </div>
            ) : null}
          </McpServiceDialog>
        )}
      </>
      {confirmationServer && confirmation && (
        <AlertDialog.Root
          open
          onOpenChange={(open) => {
            if (!open) closeConfirmation();
          }}
        >
          <AlertDialog.Portal>
            <AlertDialog.Backdrop />
            <AlertDialog.Popup>
              <AlertDialog.Title>
                {t(`mcp.confirm.${confirmation.action}.title`)}
              </AlertDialog.Title>
              <AlertDialog.Description>
                {confirmation.action === "enable"
                  ? t("mcp.confirm.enable.body", {
                      count: confirmationServer.tools.filter(
                        (tool) => tool.desiredAllowed,
                      ).length,
                    })
                  : t(`mcp.confirm.${confirmation.action}.body`)}
                {confirmation.action === "delete" &&
                  confirmationServer.authMode === "oauth" && (
                    <> {t("mcp.confirm.delete.oauth_body")}</>
                  )}
              </AlertDialog.Description>
              <div className="mcp-confirm-actions">
                <Button
                  autoFocus
                  variant="secondary"
                  size="sm"
                  onClick={closeConfirmation}
                >
                  {t("common.cancel")}
                </Button>
                <Button
                  variant={
                    confirmation.action === "delete" ? "danger" : "primary"
                  }
                  size="sm"
                  onClick={() => {
                    const { action } = confirmation;
                    const target = confirmationServer;
                    acceptConfirmation(target.id);
                    void mutateServer(
                      (generation) =>
                        action === "delete"
                          ? onRemove(generation, target.id)
                          : action === "allow_all"
                            ? onSetAllowedTools(
                                generation,
                                target.id,
                                target.tools
                                  .filter(
                                    (tool) =>
                                      tool.desiredAllowed || tool.discovered,
                                  )
                                  .map((tool) => tool.name),
                              )
                            : onSetEnabled(generation, target.id, true),
                      action === "enable" ? "mcp.mutation.enabled" : undefined,
                    ).then((result) => {
                      if (
                        action === "delete" &&
                        (result?.outcome === "saved" ||
                          result?.outcome === "saved_recovery_required")
                      ) {
                        if (closeWarningServer.current === target.id)
                          setNotice({
                            tone: "attention",
                            text: t("mcp.diagnostic.process_close_timed_out"),
                          });
                        if (selected?.id === target.id) closePane();
                        else
                          window.requestAnimationFrame(() =>
                            title.current?.focus(),
                          );
                      }
                    });
                  }}
                >
                  {t(`mcp.confirm.${confirmation.action}.action`)}
                </Button>
              </div>
            </AlertDialog.Popup>
          </AlertDialog.Portal>
        </AlertDialog.Root>
      )}
    </section>
  );
}
