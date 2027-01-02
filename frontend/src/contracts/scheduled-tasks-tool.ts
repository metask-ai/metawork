// ManageScheduledTasks as the Host presents it: the approval card's
// preview of a call, and the tool card's reading of its result. Product
// writes both from its own records; the Renderer only shows them.
import {
  arrayValue,
  booleanValue,
  enumValue,
  exactKeys,
  fail,
  numberValue,
  record,
  stringValue,
} from "./wire-codec.ts";

export const scheduledTaskRuleKinds = [
  "once",
  "daily",
  "weekly",
  "monthly",
  "interval",
  "hourly",
  "yearly",
] as const;
export const scheduledTaskApprovalModes = [
  "manual",
  "auto_review",
  "full_access",
] as const;
export const scheduledTaskStates = [
  "active",
  "paused",
  "attention",
  "finished",
] as const;
export const scheduledTasksActions = [
  "list",
  "create",
  "update",
  "delete",
] as const;

export type ScheduledTaskRule = {
  kind: (typeof scheduledTaskRuleKinds)[number];
  date: string | null;
  time: string | null;
  weekdays: number[];
  days: number[];
  everySeconds: number | null;
};

/** A plan as an approval card shows it. */
export type ScheduledTaskPreview = {
  id: string | null;
  title: string;
  instruction: string;
  instructionCut: boolean;
  schedule: ScheduledTaskRule;
  timezone: string;
  nextRun: string | null;
  model: string;
  approvalMode: (typeof scheduledTaskApprovalModes)[number];
};

export type ScheduledTaskChange = {
  title: string | null;
  instruction: string | null;
  instructionCut: boolean;
  schedule: ScheduledTaskRule | null;
  timezone: string | null;
  nextRun: string | null;
};

export type ScheduledTasksPermissionPresentation =
  | { kind: "scheduled_tasks"; action: "list" }
  | {
      kind: "scheduled_tasks";
      action: "create" | "pause" | "resume" | "delete";
      task: ScheduledTaskPreview;
    }
  | {
      kind: "scheduled_tasks";
      action: "update";
      task: ScheduledTaskPreview;
      after: ScheduledTaskChange;
    }
  | {
      kind: "scheduled_tasks";
      action: (typeof scheduledTasksActions)[number] | null;
      /** The call will be refused: a Host refusal, or `invalid`. */
      refusal: string;
    };

/** What a separate Task starts with, in full. */
export type SeparateTaskPermissionPresentation = {
  kind: "separate_task";
  title: string;
  instruction: string;
  /** Null: a new folder is made for it. */
  folder: string | null;
};

/** A plan as a tool result names it. */
export type ScheduledTaskResultItem = {
  id: string;
  title: string;
  schedule: ScheduledTaskRule;
  timezone: string | null;
  nextRun: string | null;
  state: (typeof scheduledTaskStates)[number];
  approvalMode: (typeof scheduledTaskApprovalModes)[number];
  model: string;
};

export type ScheduledTasksToolResult =
  | { status: "listed"; tasks: ScheduledTaskResultItem[] }
  | { status: "created"; task: ScheduledTaskResultItem }
  | {
      status: "updated";
      changed: string[];
      beforeSchedule: ScheduledTaskRule | null;
      task: ScheduledTaskResultItem;
    }
  | { status: "deleted"; id: string; title: string }
  | { status: "refused"; reason: string; message: string }
  | { status: "invalid"; message: string };

export type ScheduledTasksToolPresentation = {
  kind: "scheduled_tasks";
  action: (typeof scheduledTasksActions)[number];
  paused: boolean | null;
  result: ScheduledTasksToolResult | null;
};

type JsonObject = Record<string, unknown>;

/** Exactly `required` and any of `optional`, nothing else. */
function fields(
  value: unknown,
  path: string,
  required: readonly string[],
  optional: readonly string[],
): JsonObject {
  const item = record(value, path);
  exactKeys(
    item,
    path,
    required.concat(optional.filter((key) => Object.hasOwn(item, key))),
  );
  return item;
}

function optionalString(item: JsonObject, key: string, path: string) {
  return Object.hasOwn(item, key)
    ? stringValue(item[key], `${path}.${key}`)
    : null;
}

function dayList(value: unknown, path: string, limit: number) {
  return arrayValue(value, path, (entry, at) => {
    const day = numberValue(entry, at);
    if (!Number.isInteger(day) || day < 1 || day > limit)
      fail(at, "day out of range");
    return day;
  });
}

export function decodeScheduledTaskRule(
  value: unknown,
  path: string,
): ScheduledTaskRule {
  const item = fields(
    value,
    path,
    ["kind"],
    ["date", "time", "weekdays", "days", "everySeconds"],
  );
  return {
    kind: enumValue(item.kind, `${path}.kind`, scheduledTaskRuleKinds),
    date: optionalString(item, "date", path),
    time: optionalString(item, "time", path),
    weekdays: Object.hasOwn(item, "weekdays")
      ? dayList(item.weekdays, `${path}.weekdays`, 7)
      : [],
    days: Object.hasOwn(item, "days")
      ? dayList(item.days, `${path}.days`, 31)
      : [],
    everySeconds: Object.hasOwn(item, "everySeconds")
      ? numberValue(item.everySeconds, `${path}.everySeconds`)
      : null,
  };
}

function decodePreview(value: unknown, path: string): ScheduledTaskPreview {
  const item = fields(
    value,
    path,
    [
      "title",
      "instruction",
      "schedule",
      "timezone",
      "nextRun",
      "model",
      "approvalMode",
    ],
    ["id", "instructionCut"],
  );
  return {
    id: optionalString(item, "id", path),
    title: stringValue(item.title, `${path}.title`),
    instruction: stringValue(item.instruction, `${path}.instruction`),
    instructionCut: Object.hasOwn(item, "instructionCut")
      ? booleanValue(item.instructionCut, `${path}.instructionCut`)
      : false,
    schedule: decodeScheduledTaskRule(item.schedule, `${path}.schedule`),
    timezone: stringValue(item.timezone, `${path}.timezone`),
    nextRun:
      item.nextRun === null
        ? null
        : stringValue(item.nextRun, `${path}.nextRun`),
    model: stringValue(item.model, `${path}.model`),
    approvalMode: enumValue(
      item.approvalMode,
      `${path}.approvalMode`,
      scheduledTaskApprovalModes,
    ),
  };
}

function decodeChange(value: unknown, path: string): ScheduledTaskChange {
  const item = fields(
    value,
    path,
    [],
    [
      "title",
      "instruction",
      "instructionCut",
      "schedule",
      "timezone",
      "nextRun",
    ],
  );
  return {
    title: optionalString(item, "title", path),
    instruction: optionalString(item, "instruction", path),
    instructionCut: Object.hasOwn(item, "instructionCut")
      ? booleanValue(item.instructionCut, `${path}.instructionCut`)
      : false,
    schedule: Object.hasOwn(item, "schedule")
      ? decodeScheduledTaskRule(item.schedule, `${path}.schedule`)
      : null,
    timezone: optionalString(item, "timezone", path),
    nextRun: optionalString(item, "nextRun", path),
  };
}

/** The approval card's preview, which only a ManageScheduledTasks request
 * of the Host's own namespace carries. */
export function decodeScheduledTasksPermissionPresentation(
  value: unknown,
  path: string,
  namespace: unknown,
  tool: unknown,
): ScheduledTasksPermissionPresentation {
  if (namespace !== "host" || tool !== "ManageScheduledTasks")
    fail(path, "presentation must match the Host request identity");
  const item = record(value, path);
  if (Object.hasOwn(item, "refusal")) {
    exactKeys(item, path, ["kind", "action", "refusal"]);
    return {
      kind: "scheduled_tasks",
      action:
        item.action === null
          ? null
          : enumValue(item.action, `${path}.action`, scheduledTasksActions),
      refusal: stringValue(item.refusal, `${path}.refusal`),
    };
  }
  const action = enumValue(item.action, `${path}.action`, [
    "list",
    "create",
    "update",
    "pause",
    "resume",
    "delete",
  ] as const);
  if (action === "list") {
    exactKeys(item, path, ["kind", "action"]);
    return { kind: "scheduled_tasks", action };
  }
  if (action === "update") {
    exactKeys(item, path, ["kind", "action", "task", "after"]);
    return {
      kind: "scheduled_tasks",
      action,
      task: decodePreview(item.task, `${path}.task`),
      after: decodeChange(item.after, `${path}.after`),
    };
  }
  exactKeys(item, path, ["kind", "action", "task"]);
  return {
    kind: "scheduled_tasks",
    action,
    task: decodePreview(item.task, `${path}.task`),
  };
}

export function decodeSeparateTaskPermissionPresentation(
  value: unknown,
  path: string,
  namespace: unknown,
  tool: unknown,
): SeparateTaskPermissionPresentation {
  if (namespace !== "host" || tool !== "SeparateTask")
    fail(path, "presentation must match the Host request identity");
  const item = fields(
    value,
    path,
    ["kind", "title", "instruction", "folder"],
    [],
  );
  return {
    kind: "separate_task",
    title: stringValue(item.title, `${path}.title`),
    instruction: stringValue(item.instruction, `${path}.instruction`),
    folder:
      item.folder === null ? null : stringValue(item.folder, `${path}.folder`),
  };
}

function decodeResultItem(
  value: unknown,
  path: string,
): ScheduledTaskResultItem {
  const item = fields(
    value,
    path,
    [
      "id",
      "revision",
      "title",
      "instruction",
      "schedule",
      "nextRun",
      "state",
      "approvalMode",
      "model",
      "editableHere",
    ],
    ["instructionCut", "timezone", "attention"],
  );
  return {
    id: stringValue(item.id, `${path}.id`),
    title: stringValue(item.title, `${path}.title`),
    schedule: decodeScheduledTaskRule(item.schedule, `${path}.schedule`),
    timezone: optionalString(item, "timezone", path),
    nextRun:
      item.nextRun === null
        ? null
        : stringValue(item.nextRun, `${path}.nextRun`),
    state: enumValue(item.state, `${path}.state`, scheduledTaskStates),
    approvalMode: enumValue(
      item.approvalMode,
      `${path}.approvalMode`,
      scheduledTaskApprovalModes,
    ),
    model: stringValue(item.model, `${path}.model`),
  };
}

/** The Host's result text for one call, as the model read it. A text that
 * is not the Host's result shape shows no card. */
export function decodeScheduledTasksToolResult(
  text: string,
  path: string,
): ScheduledTasksToolResult | null {
  let value: unknown;
  try {
    value = JSON.parse(text);
  } catch {
    return null;
  }
  const item = record(value, path);
  const status = stringValue(item.status, `${path}.status`);
  switch (status) {
    case "listed": {
      exactKeys(item, path, ["status", "tasks"]);
      return {
        status,
        tasks: arrayValue(item.tasks, `${path}.tasks`, decodeResultItem),
      };
    }
    case "created": {
      exactKeys(item, path, ["status", "task", "message"]);
      return { status, task: decodeResultItem(item.task, `${path}.task`) };
    }
    case "updated": {
      const updated = fields(
        value,
        path,
        ["status", "changed", "task", "message"],
        ["before"],
      );
      const before = Object.hasOwn(updated, "before")
        ? fields(
            updated.before,
            `${path}.before`,
            [],
            ["title", "schedule", "timezone"],
          )
        : null;
      return {
        status,
        changed: arrayValue(updated.changed, `${path}.changed`, (entry, at) =>
          enumValue(entry, at, [
            "title",
            "instruction",
            "schedule",
            "paused",
          ] as const),
        ),
        beforeSchedule:
          before !== null && Object.hasOwn(before, "schedule")
            ? decodeScheduledTaskRule(
                before.schedule,
                `${path}.before.schedule`,
              )
            : null,
        task: decodeResultItem(updated.task, `${path}.task`),
      };
    }
    case "deleted": {
      exactKeys(item, path, ["status", "id", "title", "message"]);
      return {
        status,
        id: stringValue(item.id, `${path}.id`),
        title: stringValue(item.title, `${path}.title`),
      };
    }
    case "refused": {
      const refused = fields(
        value,
        path,
        ["status", "reason", "message"],
        ["attention"],
      );
      return {
        status,
        reason: stringValue(refused.reason, `${path}.reason`),
        message: stringValue(refused.message, `${path}.message`),
      };
    }
    case "invalid": {
      exactKeys(item, path, ["status", "message"]);
      return {
        status,
        message: stringValue(item.message, `${path}.message`),
      };
    }
    default:
      return null;
  }
}

export function decodeScheduledTasksToolPresentation(
  value: unknown,
  path: string,
): ScheduledTasksToolPresentation {
  const item = record(value, path);
  exactKeys(item, path, ["kind", "action", "paused", "result"]);
  return {
    kind: "scheduled_tasks",
    action: enumValue(item.action, `${path}.action`, scheduledTasksActions),
    paused:
      item.paused === null ? null : booleanValue(item.paused, `${path}.paused`),
    result:
      item.result === null
        ? null
        : decodeScheduledTasksToolResult(
            stringValue(item.result, `${path}.result`),
            `${path}.result`,
          ),
  };
}
