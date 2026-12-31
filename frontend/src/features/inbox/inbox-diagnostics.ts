import type { InboxView } from "../../contracts/contracts.ts";
import type { MessageId } from "../../i18n/context.ts";

type Diagnostic = NonNullable<InboxView["diagnostic"]>;

// The inbox request evidence is the HTTP execution layer's closed
// vocabulary of typed facts, described with the catalog's request words.
const phases: Record<Diagnostic["phase"], MessageId> = {
  admission: "request.phase.admission",
  resolve: "request.phase.resolve",
  connect: "request.phase.connect",
  tls: "request.phase.tls",
  send: "request.phase.send",
  head: "request.phase.head",
  body: "request.phase.body",
  complete: "request.phase.complete",
};

const causes: Record<Diagnostic["cause"], MessageId> = {
  invalid_request: "request.cause.invalid_request",
  dns_failed: "request.cause.dns_failed",
  connect_failed: "request.cause.connect_failed",
  tls_failed: "request.cause.tls_failed",
  write_failed: "request.cause.write_failed",
  read_failed: "request.cause.read_failed",
  invalid_response: "request.cause.invalid_response",
  response_too_large: "request.cause.response_too_large",
  out_of_memory: "request.cause.out_of_memory",
  resource_limit: "request.cause.resource_limit",
  cancelled: "request.cause.cancelled",
  deadline_exceeded: "request.cause.deadline_exceeded",
};

const elapsed: Record<Diagnostic["elapsed"], MessageId> = {
  under_1s: "request.elapsed.under_1s",
  under_5s: "request.elapsed.under_5s",
  under_15s: "request.elapsed.under_15s",
  over_15s: "request.elapsed.over_15s",
};

/** One line built only from catalog words: no endpoint or address. */
export function inboxDiagnosticText(
  diagnostic: Diagnostic,
  t: (id: MessageId, values?: Record<string, string>) => string,
): string {
  return t("request.diagnostic_line", {
    phase: t(phases[diagnostic.phase]),
    cause: t(causes[diagnostic.cause]),
    elapsed: t(elapsed[diagnostic.elapsed]),
  });
}
