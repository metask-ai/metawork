import { arrayValue, enumValue, object } from "./wire-codec.ts";

/** The configurations a damaged file can cost the user, as the Host names them. */
export const recoveredConfigs = [
  "scheduled_tasks",
  "custom_models",
  "reasoning_efforts",
  "connectors",
  "skill_enablement",
  "skill_installations",
  "settings",
  "automatic_workspaces",
  "web_sites",
  "memory",
] as const;
export type RecoveredConfig = (typeof recoveredConfigs)[number];

export function decodeRecoveredConfigs(value: unknown): RecoveredConfig[] {
  const item = object(value, "$", ["configs"]);
  return arrayValue(item.configs, "$.configs", (config, path) =>
    enumValue(config, path, recoveredConfigs),
  );
}
