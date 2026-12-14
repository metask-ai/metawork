import type {
  PendingUi,
  TaskView,
  UiRecord,
} from "../../contracts/contracts.ts";

/**
 * Why MetaWork asks again about a request it asked about before. A
 * remembered choice is MetaWork's own Task grant, which the Host applies
 * before asking; so a repeat is explained by the earlier answer itself
 * (once only) or by a policy change since, never by AgentCore's Session
 * rules.
 */
export type RepeatedPermissionReason =
  "allowed_once" | "denied_once" | "policy_changed";

export type RepeatedPermissionDiagnostic = {
  reason: RepeatedPermissionReason;
  previous: UiRecord;
};

type PermissionDiagnosticTask = Pick<TaskView, "uiHistory">;

function samePermissionFingerprint(
  record: UiRecord,
  pending: PendingUi,
): boolean {
  const permission = record.permission;
  return (
    permission !== null &&
    permission.canonicalArgumentsDigest.length > 0 &&
    permission.canonicalArgumentsDigest === pending.canonicalArgumentsDigest &&
    permission.toolNamespace === pending.toolNamespace &&
    permission.toolName === pending.tool &&
    permission.toolBinding === pending.toolBinding
  );
}

export function diagnoseRepeatedPermission(
  task: PermissionDiagnosticTask,
  pending: PendingUi,
): RepeatedPermissionDiagnostic | null {
  let previous: UiRecord | undefined;
  for (let index = task.uiHistory.length - 1; index >= 0; index -= 1) {
    const record = task.uiHistory[index]!;
    if (!samePermissionFingerprint(record, pending)) continue;
    previous = record;
    break;
  }
  if (!previous?.permission) return null;
  if (previous.state === "allowed_once")
    return { reason: "allowed_once", previous };
  if (previous.state === "denied") return { reason: "denied_once", previous };
  if (previous.permission.policyGeneration !== pending.policyGeneration)
    return { reason: "policy_changed", previous };
  return null;
}
