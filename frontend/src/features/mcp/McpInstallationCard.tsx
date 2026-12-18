import { Check, ChevronDown, Plug } from "lucide-react";
import { useEffect, useId, useState } from "react";
import type {
  McpInstallationOperation,
  McpMutationResult,
} from "../../contracts/contracts.ts";
import { Button } from "../../components/ui/button.tsx";
import { Input } from "../../components/ui/input.tsx";
import { useI18n, type MessageId } from "../../i18n/context.ts";
import { isStaleHostCommand } from "../../services/react/settled-value.ts";
import { McpAuthorizationFailureDetail } from "./McpAuthorizationFailure.tsx";

export type McpInstallationActions = {
  onCancelInstallation?: (
    id: string,
    revision: string,
  ) => Promise<McpMutationResult>;
  onCaptureInstallation?: (
    generation: string,
    id: string,
    slot: string,
    secret: string,
  ) => Promise<McpMutationResult>;
};

function InstallationReceipt({
  operation,
}: {
  operation: McpInstallationOperation;
}) {
  const { t } = useI18n();
  const target = operation.targetOrigin ?? operation.command;
  const result = (
    <>
      <span className="installation-icon" aria-hidden="true">
        <Plug size={22} strokeWidth={1.8} />
        <Check size={18} strokeWidth={3} />
      </span>
      <span className="installation-result">
        <strong>
          {t("mcp.install.installed", { name: operation.displayName })}
        </strong>
        <span>{t("mcp.install.phase.ready")}</span>
      </span>
    </>
  );
  return (
    <section
      className="mcp-installation-card installation-receipt"
      aria-label={t("mcp.install.title")}
      aria-live="polite"
    >
      {target ? (
        <details>
          <summary className="installation-summary focus-ring">
            {result}
            <span className="installation-toggle">
              {t("mcp.install.details")}
              <ChevronDown size={15} aria-hidden="true" />
            </span>
          </summary>
          <dl>
            <dt>
              {t(
                operation.targetOrigin
                  ? "mcp.install.origin"
                  : "mcp.detail.executable",
              )}
            </dt>
            <dd>
              <code>{target}</code>
            </dd>
          </dl>
        </details>
      ) : (
        <div className="installation-summary">{result}</div>
      )}
    </section>
  );
}

export function McpInstallationCard({
  operation,
  disabled = false,
  secretMaxBytes = 2560,
  onCancelInstallation,
  onCaptureInstallation,
}: McpInstallationActions & {
  operation: McpInstallationOperation;
  disabled?: boolean;
  secretMaxBytes?: number;
}) {
  const { t } = useI18n();
  const id = useId();
  const [value, setValue] = useState("");
  const [pending, setPending] = useState(false);
  const [failed, setFailed] = useState(false);
  useEffect(() => {
    setValue("");
    setFailed(false);
  }, [
    operation.serverId,
    operation.revision,
    operation.desiredGeneration,
    operation.phase,
  ]);
  if (operation.phase === "ready" && !operation.canCancel)
    return <InstallationReceipt operation={operation} />;
  const slot =
    operation.phase === "needs_credentials"
      ? operation.missingCredentials[0]
      : undefined;
  const phaseLabel = `mcp.install.phase.${operation.phase}` as MessageId;
  const failureLabel = operation.failure
    ? (`mcp.install.failure.${operation.failure}` as MessageId)
    : null;
  async function submit() {
    if (!slot || !onCaptureInstallation || pending || disabled) return;
    const secret = value;
    setValue("");
    setFailed(false);
    setPending(true);
    try {
      const result = await onCaptureInstallation(
        operation.desiredGeneration,
        operation.serverId,
        slot,
        secret,
      );
      if (
        result.outcome !== "saved" &&
        result.outcome !== "saved_recovery_required"
      )
        setFailed(true);
    } catch (caught) {
      // A result of an older generation: nothing of it is shown.
      if (isStaleHostCommand(caught)) return;
      setFailed(true);
    } finally {
      setPending(false);
    }
  }
  return (
    <section
      className="mcp-installation-card"
      aria-label={t("mcp.install.title")}
      aria-live="polite"
    >
      <strong>{operation.displayName}</strong>
      <p>{t(phaseLabel)}</p>
      {failureLabel && <p>{t(failureLabel)}</p>}
      {operation.authorizationFailure && (
        <McpAuthorizationFailureDetail
          failure={operation.authorizationFailure}
        />
      )}
      {(operation.targetOrigin ?? operation.command) && (
        <p>
          <code>{operation.targetOrigin ?? operation.command}</code>
        </p>
      )}
      {slot && (
        <form
          onSubmit={(event) => {
            event.preventDefault();
            void submit();
          }}
        >
          <label htmlFor={id}>{t("mcp.install.credential", { slot })}</label>
          <Input
            id={id}
            type="password"
            value={value}
            autoComplete="off"
            spellCheck={false}
            disabled={disabled || pending || !onCaptureInstallation}
            onChange={(event) => setValue(event.target.value)}
          />
          <Button
            type="submit"
            disabled={
              disabled ||
              pending ||
              !value ||
              !onCaptureInstallation ||
              new TextEncoder().encode(value).length > secretMaxBytes
            }
          >
            {t("mcp.install.submit")}
          </Button>
        </form>
      )}
      {failed && <p role="alert">{t("mcp.install.action_failed")}</p>}
      {operation.canCancel && (
        <Button
          variant="ghost"
          disabled={disabled || pending || !onCancelInstallation}
          onClick={async () => {
            setPending(true);
            setValue("");
            setFailed(false);
            try {
              const result = await onCancelInstallation?.(
                operation.serverId,
                operation.revision,
              );
              if (
                result &&
                result.outcome !== "saved" &&
                result.outcome !== "unchanged"
              )
                setFailed(true);
            } catch (caught) {
              // A result of an older generation: nothing of it is shown.
              if (isStaleHostCommand(caught)) return;
              setFailed(true);
            } finally {
              setPending(false);
            }
          }}
        >
          {t("mcp.install.cancel")}
        </Button>
      )}
    </section>
  );
}
