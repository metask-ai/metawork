import type { FileActionState, FileTarget } from "../../contracts/contracts.ts";
import type {
  WebPageAction,
  WebPageBounds,
  WebPageEvent,
  WebPageOutcome,
  WebPageProblem,
} from "../../contracts/web-page.ts";

/** The Host requests that manage the pages (`client.webPages`). */
export type WebPageHost = {
  open(
    pageId: string,
    url: string,
    bounds: WebPageBounds,
  ): Promise<WebPageOutcome>;
  openFile(
    pageId: string,
    target: FileTarget,
    bounds: WebPageBounds,
  ): Promise<FileActionState>;
  place(pageId: string, bounds: WebPageBounds | null): Promise<WebPageOutcome>;
  act(pageId: string, action: WebPageAction): Promise<WebPageOutcome>;
  close(pageId: string): Promise<WebPageOutcome>;
};

/** Whether a file is an HTML file, shown as the web page it is. */
export function isHtmlFile(path: string): boolean {
  return /\.html?$/i.test(path);
}

/** Whether a file is a PDF, which the system's web component shows by itself. */
export function isPdfFile(path: string): boolean {
  return /\.pdf$/i.test(path);
}

const fileProblems = {
  missing: "missing",
  restricted: "restricted",
  stale_security: "restricted",
  busy: "busy",
  changed: "changed",
} as const satisfies Partial<Record<FileActionState, string>>;
/** Why the Host did not show a file. */
type FileProblem = (typeof fileProblems)[keyof typeof fileProblems];

/** One page as its tab shows it: what the Host said last. */
export type WebPage = {
  /**
   * What the user asked for while it loads, else the address of the page
   * shown or of the one that could not be. Null in a new tab, while the
   * page shows a file, and when the address is too long to report.
   */
  readonly address: string | null;
  /** The Workspace file the page shows, by its path; the Host says which. */
  readonly file: string | null;
  /** The page asked for a file beside that one, which it may not read. */
  readonly incomplete: boolean;
  readonly title: string;
  readonly loading: boolean;
  readonly canGoBack: boolean;
  readonly canGoForward: boolean;
  /** Why the page is not shown; `unavailable` is a request that failed. */
  readonly problem: WebPageProblem | FileProblem | "unavailable" | null;
  /** The page last started a download, which MetaWork does not take. */
  readonly downloadRefused: boolean;
};

/** The part of the panel the page shown now takes up. */
export type WebPageStage = {
  bounds: WebPageBounds;
  /** Something of the interface lies over it, or it is moving. */
  covered: boolean;
};

/** What a page is to show: a web address, or a file of the Workspace. */
type Wanted = { address: string } | { target: FileTarget; path: string };

type Entry = {
  page: WebPage;
  /** The file tab whose file the page was opened for, and that file. */
  source?: { tabId: string; target: FileTarget; path: string };
  /**
   * What to ask the Host for once the page has a place, until the Host has
   * answered. It is what is shown meanwhile.
   */
  wanted: Wanted | null;
  /** What is asked for now, until the Host answers. */
  asking: Wanted | null;
  /** The Host holds the page. */
  held: boolean;
  /** What the Host said the page shows while something else was wanted. */
  told?: Pick<WebPage, "address" | "file">;
};

function shownAs(wanted: Wanted): Pick<WebPage, "address" | "file"> {
  return "address" in wanted
    ? { address: wanted.address, file: null }
    : { address: null, file: wanted.path };
}

const blank: WebPage = {
  address: null,
  file: null,
  incomplete: false,
  title: "",
  loading: false,
  canGoBack: false,
  canGoForward: false,
  problem: null,
  downloadRefused: false,
};

function sameBounds(left: WebPageBounds | null, right: WebPageBounds | null) {
  return (
    left === right ||
    (!!left &&
      !!right &&
      left.x === right.x &&
      left.y === right.y &&
      left.width === right.width &&
      left.height === right.height &&
      left.scale === right.scale)
  );
}

/**
 * The web pages of the Task panel's tabs. The Host owns the pages; this
 * keeps what it reported of each, asks for an address when its tab has a
 * place for it, and is the one place that says where the page shown now
 * stands, or that none does. The panel's components read it as a store.
 */
export class WebPages {
  readonly #host: WebPageHost;
  readonly #entries = new Map<string, Entry>();
  readonly #listeners = new Set<() => void>();
  #pages: Readonly<Record<string, WebPage>> = {};
  #next = 1n;
  #shown: { pageId: string; stage: WebPageStage | null } | null = null;
  /** What the Host was last told to show. */
  #placed: { pageId: string; bounds: WebPageBounds } | null = null;
  #placing = false;
  /** A page asked for a window of its own. */
  onNewWindow: (pageId: string, address: string) => void = () => {};
  /** A page asked for a window of its own on a file of its Workspace. */
  onFileWindow: (pageId: string, path: string) => void = () => {};

  constructor(host: WebPageHost) {
    this.#host = host;
  }

  get = () => this.#pages;
  subscribe = (listener: () => void) => {
    this.#listeners.add(listener);
    return () => {
      this.#listeners.delete(listener);
    };
  };

  /** A page for a new tab, at an address or still without one. */
  create(address: string | null): string {
    const pageId = this.#add();
    if (address !== null) this.navigate(pageId, address);
    return pageId;
  }

  #add(): string {
    const pageId = String(this.#next++);
    this.#entries.set(pageId, {
      page: blank,
      wanted: null,
      asking: null,
      held: false,
    });
    this.#publish();
    return pageId;
  }

  navigate(pageId: string, address: string) {
    this.#want(pageId, { address });
  }

  /**
   * Shows the file of a file tab in the tab's page, from the start: opened
   * again, the file is read again, wherever the page had gone.
   */
  openFile(tabId: string, target: FileTarget, path: string) {
    const pageId = this.pageOf(tabId) ?? this.#add();
    this.#entries.get(pageId)!.source = { tabId, target, path };
    this.#want(pageId, { target, path });
  }

  /** The page of a file tab, once its file was opened in one. */
  pageOf(tabId: string): string | undefined {
    for (const [pageId, { source }] of this.#entries)
      if (source?.tabId === tabId) return pageId;
    return undefined;
  }

  #want(pageId: string, wanted: Wanted) {
    const entry = this.#entries.get(pageId);
    if (!entry) return;
    entry.wanted = wanted;
    this.#update(entry, { ...shownAs(wanted), problem: null });
    this.#ask(pageId);
  }

  act(pageId: string, action: WebPageAction) {
    const entry = this.#entries.get(pageId);
    if (!entry) return;
    if (!entry.held) {
      const last = this.#last(entry);
      if (action === "reload" && last) this.#want(pageId, last);
      return;
    }
    void this.#host.act(pageId, action).then(
      (outcome) => {
        if (outcome === "missing") this.#lost(pageId);
        else if (outcome !== "accepted" && entry.page.problem)
          this.#update(entry, { problem: "unavailable" });
      },
      () => {},
    );
  }

  /** The tab of this page is shown, with room for it or not yet. */
  show(pageId: string, stage: WebPageStage | null) {
    this.#shown = { pageId, stage };
    this.#ask(pageId);
    this.#place();
  }

  /** The tab of this page is no longer shown. */
  hide(pageId: string) {
    if (this.#shown?.pageId !== pageId) return;
    this.#shown = null;
    this.#place();
  }

  /**
   * The tab of this page is about to go. The Host hears of it before the
   * next tab asks for a page: it holds only so many, and would release
   * another to make room.
   */
  close(pageId: string) {
    if (this.#close(pageId)) this.#publish();
  }

  /** Closes every page whose tab is gone. */
  retain(pageIds: ReadonlySet<string>) {
    let changed = false;
    for (const pageId of [...this.#entries.keys()])
      if (!pageIds.has(pageId)) changed = this.#close(pageId) || changed;
    if (changed) this.#publish();
  }

  #close(pageId: string): boolean {
    const entry = this.#entries.get(pageId);
    if (!entry) return false;
    this.#entries.delete(pageId);
    if (this.#shown?.pageId === pageId) this.#shown = null;
    if (this.#placed?.pageId === pageId) this.#placed = null;
    if (entry.held || entry.asking !== null)
      void this.#host.close(pageId).catch(() => {});
    return true;
  }

  /** The connection was replaced: the Host closed every page of the old one. */
  reset() {
    this.#entries.clear();
    this.#shown = null;
    this.#placed = null;
    this.#publish();
  }

  receive(event: WebPageEvent) {
    const entry = this.#entries.get(event.pageId);
    if (!entry) return;
    switch (event.kind) {
      case "state": {
        // One sent before the Host took the request speaks of the page
        // before; the last one before its answer is of this request.
        const { address, file } = event.state;
        if (entry.wanted !== null) entry.told = { address, file };
        const starts = event.state.loading && !entry.page.loading;
        this.#update(entry, {
          ...event.state,
          ...(entry.wanted === null ? {} : shownAs(entry.wanted)),
          ...(starts ? { downloadRefused: false } : {}),
        });
        return;
      }
      case "new_window":
        this.onNewWindow(event.pageId, event.address);
        return;
      case "file_window":
        this.onFileWindow(event.pageId, event.file);
        return;
      case "download_refused":
        this.#update(entry, { downloadRefused: true });
        return;
      case "released":
        this.#lost(event.pageId);
    }
  }

  /**
   * What the page showed last, to open again. Of its files the page starts
   * over at the one it was opened for.
   */
  #last({ page, source }: Entry): Wanted | null {
    if (page.file !== null) return source ?? null;
    return page.address === null ? null : { address: page.address };
  }

  #lost(pageId: string) {
    const entry = this.#entries.get(pageId);
    if (!entry) return;
    entry.held = false;
    entry.wanted ??= this.#last(entry);
    if (this.#placed?.pageId === pageId) this.#placed = null;
    this.#update(entry, {
      loading: false,
      canGoBack: false,
      canGoForward: false,
      problem: null,
    });
    this.#ask(pageId);
  }

  #ask(pageId: string) {
    const entry = this.#entries.get(pageId);
    const bounds =
      this.#shown?.pageId === pageId ? this.#shown.stage?.bounds : undefined;
    if (!entry || entry.asking !== null || entry.wanted === null || !bounds)
      return;
    const wanted = entry.wanted;
    entry.asking = wanted;
    delete entry.told;
    const settle = (problem: WebPage["problem"]) => {
      entry.asking = null;
      if (this.#entries.get(pageId) !== entry) return;
      if (!problem) entry.held = true;
      if (entry.wanted === wanted) {
        entry.wanted = null;
        if (!problem) {
          if (entry.told) this.#update(entry, entry.told);
        } else {
          // The page it was to replace does not stay under another address.
          if (entry.held) void this.#host.close(pageId).catch(() => {});
          entry.held = false;
          if (this.#placed?.pageId === pageId) this.#placed = null;
          this.#update(entry, {
            ...shownAs(wanted),
            incomplete: false,
            loading: false,
            canGoBack: false,
            canGoForward: false,
            problem,
          });
        }
      } else this.#ask(pageId);
      this.#place();
    };
    const asked =
      "address" in wanted
        ? this.#host
            .open(pageId, wanted.address, bounds)
            .then((outcome) => (outcome === "accepted" ? null : "unavailable"))
        : this.#host
            .openFile(pageId, wanted.target, bounds)
            .then((state) =>
              state === "opened"
                ? null
                : ((fileProblems as Partial<Record<string, FileProblem>>)[
                    state
                  ] ?? "unavailable"),
            );
    asked.then(settle, () => settle("unavailable"));
  }

  /**
   * Tells the Host where the shown page stands. A page is hidden at once;
   * while it moves, one request is under way at a time and the next carries
   * where it is by then.
   */
  #place() {
    const shown = this.#shown;
    const wanted =
      shown?.stage &&
      !shown.stage.covered &&
      this.#entries.get(shown.pageId)?.held
        ? { pageId: shown.pageId, bounds: shown.stage.bounds }
        : null;
    const placed = this.#placed;
    if (!wanted) {
      if (!placed) return;
      this.#placed = null;
      void this.#host.place(placed.pageId, null).catch(() => {});
      return;
    }
    if (
      this.#placing ||
      (placed?.pageId === wanted.pageId &&
        sameBounds(placed.bounds, wanted.bounds))
    )
      return;
    this.#placed = wanted;
    this.#placing = true;
    this.#host.place(wanted.pageId, wanted.bounds).then(
      (outcome) => {
        this.#placing = false;
        if (outcome === "missing") this.#lost(wanted.pageId);
        this.#place();
      },
      () => {
        this.#placing = false;
      },
    );
  }

  #update(entry: Entry, change: Partial<WebPage>) {
    entry.page = { ...entry.page, ...change };
    this.#publish();
  }

  #publish() {
    this.#pages = Object.fromEntries(
      [...this.#entries].map(([pageId, entry]) => [pageId, entry.page]),
    );
    for (const listener of [...this.#listeners]) listener();
  }
}
