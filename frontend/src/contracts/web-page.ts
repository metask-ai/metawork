import {
  booleanValue,
  enumValue,
  fail,
  object,
  positiveU64WireId,
  positiveWireId,
  record,
  stringValue,
} from "./wire-codec.ts";

/** Where a page stands: CSS pixels, and device pixels to each of them. */
export type WebPageBounds = {
  x: number;
  y: number;
  width: number;
  height: number;
  scale: number;
};

export type WebPageAction = "back" | "forward" | "reload" | "stop";

const problems = [
  "network",
  "host_not_found",
  "timeout",
  "certificate",
  "other",
  "ended",
] as const;
/** Why a page is not shown; `ended` is a page whose process ended. */
export type WebPageProblem = (typeof problems)[number];

const besides = ["absent", "withheld"] as const;
/**
 * What a page that may read its file alone has asked for beside it, and was
 * refused: only files that are not there, or one that is.
 */
export type WebPageBeside = (typeof besides)[number];

const outcomes = ["accepted", "rejected", "missing", "unavailable"] as const;
export type WebPageOutcome = (typeof outcomes)[number];

export type WebPageState = {
  /**
   * Null while the page shows a file, and when its address is too long to
   * report.
   */
  address: string | null;
  /**
   * The Workspace file the page shows, by its path there. Where the Host
   * serves it from is not told.
   */
  file: string | null;
  /** Null while the page has asked for nothing beside its file. */
  beside: WebPageBeside | null;
  title: string;
  loading: boolean;
  canGoBack: boolean;
  canGoForward: boolean;
  problem: WebPageProblem | null;
};

/** What the Host reports of a page this connection opened. */
export type WebPageEvent = { generation: string; pageId: string } & (
  | { kind: "state"; state: WebPageState }
  /** The page asked for a window of its own at this address. */
  | { kind: "new_window"; address: string }
  /** The page asked for a window of its own on this file of its Workspace. */
  | { kind: "file_window"; file: string }
  | { kind: "download_refused" }
  /**
   * The Host closed the page: to make room for another, or because the file
   * it showed may no longer be read.
   */
  | { kind: "released" }
);

export function decodeWebPageOutcome(value: unknown): WebPageOutcome {
  return enumValue(
    object(value, "$", ["outcome"]).outcome,
    "$.outcome",
    outcomes,
  );
}

export function decodeWebPageEvent(value: unknown): WebPageEvent {
  const item = record(value, "$");
  const identity = ["generation", "pageId", "kind"];
  const page = {
    generation: positiveWireId(item.generation, "$.generation"),
    pageId: positiveU64WireId(item.pageId, "$.pageId"),
  };
  switch (item.kind) {
    case "state": {
      object(value, "$", [
        ...identity,
        "address",
        "file",
        "beside",
        "title",
        "loading",
        "canGoBack",
        "canGoForward",
        "problem",
      ]);
      return {
        ...page,
        kind: "state",
        state: {
          address:
            item.address === null
              ? null
              : stringValue(item.address, "$.address"),
          file: item.file === null ? null : stringValue(item.file, "$.file"),
          beside:
            item.beside === null
              ? null
              : enumValue(item.beside, "$.beside", besides),
          title: stringValue(item.title, "$.title"),
          loading: booleanValue(item.loading, "$.loading"),
          canGoBack: booleanValue(item.canGoBack, "$.canGoBack"),
          canGoForward: booleanValue(item.canGoForward, "$.canGoForward"),
          problem:
            item.problem === null
              ? null
              : enumValue(item.problem, "$.problem", problems),
        },
      };
    }
    case "new_window":
      object(value, "$", [...identity, "address"]);
      return {
        ...page,
        kind: "new_window",
        address: stringValue(item.address, "$.address"),
      };
    case "file_window":
      object(value, "$", [...identity, "file"]);
      return {
        ...page,
        kind: "file_window",
        file: stringValue(item.file, "$.file"),
      };
    case "download_refused":
    case "released":
      object(value, "$", identity);
      return { ...page, kind: item.kind };
    default:
      return fail("$.kind", "unknown web page event");
  }
}
