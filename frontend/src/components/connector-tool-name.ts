import { useMemo } from "react";

import type { McpConnector, ToolView } from "../contracts/contracts.ts";
import type { I18nValue } from "../i18n/context.ts";

/** The display name of each connector the Host knows, by MCP namespace. */
export type ConnectorNames = ReadonlyMap<string, string>;

export const noConnectorNames: ConnectorNames = new Map();

/**
 * The connectors' names as render data, not a lookup behind a stable
 * callback: a renamed or removed connector reaches rows already on screen.
 * The store keeps an unchanged list's identity, so nothing else does.
 */
export function useConnectorNames(connectors: McpConnector[]): ConnectorNames {
  return useMemo(
    () =>
      new Map(
        connectors.map(({ namespace, displayName }) => [
          namespace,
          displayName,
        ]),
      ),
    [connectors],
  );
}

/** What names a tool call: its record's own fields. */
export type ToolIdentity = Pick<
  ToolView,
  "name" | "mcpToolName" | "connectorNamespace"
>;

/** Whether the call went to a connector's tool, whose `name` is the alias
 * the model calls it by and never something to show. */
export function isConnectorTool(tool: ToolIdentity): boolean {
  return Boolean(tool.connectorNamespace) || tool.name.startsWith("mcp__");
}

/** A connector's tool as the user reads it, from what is known of it. */
export function connectorToolName(
  toolName: string | null,
  namespace: string | null,
  names: ConnectorNames,
  t: I18nValue["t"],
): string {
  const connector = namespace && names.get(namespace);
  return (
    [connector, toolName].filter(Boolean).join(" · ") ||
    t("process.connector_tool")
  );
}

/** The name a tool call is shown under. */
export function toolDisplayName(
  tool: ToolIdentity,
  names: ConnectorNames,
  t: I18nValue["t"],
): string {
  return isConnectorTool(tool)
    ? connectorToolName(tool.mcpToolName, tool.connectorNamespace, names, t)
    : tool.name;
}
