/**
 * The one module that names the component which draws Office documents
 * (`@silurus/ooxml`; scripts/test-support/frontend-boundaries.mjs, R13). It is
 * loaded with the first document shown, never with the interface.
 *
 * The component parses a document in a worker and paints what it holds on a
 * canvas: nothing of the document becomes markup or runs, and it asks no
 * network for anything. It calculates nothing, so a formula shows the result
 * the file was saved with.
 */
import type { LoadOptions as WordLoadOptions } from "@silurus/ooxml/docx";
import type { XlsxWorkbook } from "@silurus/ooxml/xlsx";
import type {
  DocumentFormat,
  FilePreviewDocument,
} from "../../contracts/contracts.ts";
import { webPageAddress } from "./web-page-address.ts";

/** What of a shown document is missing from it. */
export type OfficeNotice =
  "formulas" | "cell_pictures" | "pictures" | "equations" | "damaged_part";
/** Why a document is not shown at all. */
export type OfficeFailure = "encrypted" | "too_large" | "damaged";
/** Where the reader was, to come back to in the same or a newer content. */
export type OfficePosition =
  | { page: number }
  /** Sheets by their names, each at about its offset at 100%. */
  | { sheet: string; offsets: ReadonlyMap<string, { x: number; y: number }> };

export type OfficeEvents = {
  /** The first of it can be seen. */
  onShown: () => void;
  onNotices: (notices: readonly OfficeNotice[]) => void;
  /** Nothing of it is shown any more. */
  onFailure: (reason: OfficeFailure) => void;
  /** A web address in the document was pressed. */
  onWebLink: (address: string) => void;
};

/** The languages of what the component writes in place of a broken part. */
type Words = { damagedPart: string };

type Shown = { position: () => OfficePosition; close: () => void };

type Session = {
  host: HTMLElement;
  data: ArrayBuffer;
  position: OfficePosition | null;
  words: Words;
  closed: () => boolean;
  notice: (notice: OfficeNotice, present?: boolean) => void;
  fail: (error: unknown) => void;
  openWebLink: (address: string) => void;
};

/**
 * One sheet, in memory. Excel's own row limit, and as many cells as still
 * open within a second; past them the component shows no sheet of the file.
 */
const sheetLimits = {
  maxRows: 1_048_576,
  maxCells: 1_000_000,
  maxOwnedUtf8Bytes: 128 * 1024 * 1024,
  maxJsonBytes: 256 * 1024 * 1024,
};

/** The faces index.css maps to a Simplified Chinese one. */
const mappedFaces = ["MS Gothic", "Microsoft JhengHei"];

/** Stands where an equation is: the engine that sets one is left out. */
const blankEquation = {
  svg: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 2 1" width="2" height="1"/>',
  widthEm: 2,
  ascentEm: 0.8,
  descentEm: 0.2,
};

/**
 * What the component draws only when it is given the part that does. Without
 * these two it leaves a blank or a line in English in their place, and reports
 * nothing a notice could say.
 */
async function loadOptions(session: Session) {
  const [{ chartEx }, { tiff, isTiffDecodeError }] = await Promise.all([
    // The charts Excel has had since 2016: waterfall, funnel, treemap, ...
    import("@silurus/ooxml/chart-ex"),
    // WebView2 decodes no TIFF of its own.
    import("@silurus/ooxml/tiff"),
  ]);
  return {
    cjkFallback: "sc",
    chartEx,
    tiff: {
      // It knows some ways of saving one and not others, JPEG and Deflate among
      // them. The failure would take the whole page the picture is on.
      render: (bytes, options) =>
        tiff.render(bytes, options).catch((error: unknown) => {
          if (!isTiffDecodeError(error)) throw error;
          session.notice("pictures");
          return createImageBitmap(new ImageData(1, 1));
        }),
    },
    // Asked for only where the document has an equation.
    math: {
      loadMathJax: async () => session.notice("equations"),
      mathMLToSvg: async () => blankEquation,
    },
  } satisfies WordLoadOptions;
}

function failureOf(error: unknown): OfficeFailure {
  const code = (error as { code?: unknown } | null)?.code;
  if (code === "encrypted" || code === "unsupported-encryption")
    return "encrypted";
  return code === "ooxml-resource-limit" ? "too_large" : "damaged";
}

/** A picture or page that could not be drawn leaves the rest as it is. */
function partError(session: Session) {
  return (error: Error) =>
    failureOf(error) === "too_large"
      ? session.fail(error)
      : session.notice("damaged_part");
}

function followLink(
  session: Session,
  target: { kind: "external"; url: string } | { kind: "internal" },
  within: () => void,
) {
  if (target.kind === "internal") return within();
  const address = webPageAddress(target.url);
  if (address) session.openWebLink(address);
}

async function showWord(session: Session): Promise<Shown | null> {
  const { DocxDocument, DocxScrollViewer } =
    await import("@silurus/ooxml/docx");
  const document = await DocxDocument.load(session.data, {
    ...(await loadOptions(session)),
    progressiveLayout: true,
  });
  if (session.closed()) {
    document.destroy();
    return null;
  }
  // Pages are laid out one after another, for seconds in a long document. The
  // reader is back as soon as theirs is, unless they have moved on by then.
  let awaited = pageOf(session.position);
  function comeBack(laidOut: boolean) {
    if (awaited === 0 || session.closed()) return;
    if (viewer.topVisiblePage > 0) awaited = 0;
    else if (laidOut || awaited < viewer.pageCount) {
      const page = Math.min(awaited, viewer.pageCount - 1);
      awaited = 0;
      viewer.scrollToPage(page);
    }
  }
  const viewer = DocxScrollViewer.fromDocument(session.host, document, {
    enableTextSelection: true,
    onError: partError(session),
    onPartFailure: () => session.notice("damaged_part"),
    // Called while the viewer places its pages, the first time by its making.
    onVisiblePageChange: () => queueMicrotask(() => comeBack(false)),
    onHyperlinkClick: (target) =>
      followLink(session, target, () => {
        if (target.kind !== "internal") return;
        void document.waitUntilLayoutComplete().then(() => {
          const page = document.getBookmarkPage(target.ref);
          if (page !== undefined && !session.closed())
            viewer.scrollToPage(page);
        }, partError(session));
      }),
  });
  if (awaited > 0)
    void document
      .waitUntilLayoutComplete()
      .then(() => comeBack(true), partError(session));
  return {
    position: () => ({ page: viewer.topVisiblePage || awaited }),
    close: () => {
      viewer.destroy();
      document.destroy();
    },
  };
}

async function showPowerPoint(session: Session): Promise<Shown | null> {
  const { PptxPresentation, PptxScrollViewer } =
    await import("@silurus/ooxml/pptx");
  const presentation = await PptxPresentation.load(
    session.data,
    await loadOptions(session),
  );
  if (session.closed()) {
    presentation.destroy();
    return null;
  }
  const viewer = PptxScrollViewer.fromPresentation(session.host, presentation, {
    enableTextSelection: true,
    hiddenSlideMode: "dim",
    errorPlaceholder: { title: session.words.damagedPart, detail: null },
    onError: partError(session),
    onPartFailure: () => session.notice("damaged_part"),
    onHyperlinkClick: (target) =>
      followLink(session, target, () => {
        if (target.kind === "internal" && target.slideIndex !== undefined)
          viewer.scrollToSlide(target.slideIndex);
      }),
  });
  const page = pageOf(session.position);
  if (page > 0) viewer.scrollToSlide(Math.min(page, viewer.slideCount - 1));
  return {
    position: () => ({ page: viewer.topVisibleSlide }),
    close: () => {
      viewer.destroy();
      presentation.destroy();
    },
  };
}

function pageOf(position: OfficePosition | null): number {
  return position && "page" in position ? position.page : 0;
}

/** Says of the sheet shown whether formulas have no result, or a picture. */
async function inspectSheet(
  session: Session,
  workbook: XlsxWorkbook,
  sheet: number,
  current: () => boolean,
) {
  const { rows } = await workbook.getWorksheet(sheet);
  if (session.closed() || !current()) return;
  let formulas = false;
  let pictures = false;
  for (const { cells } of rows)
    for (const { formula, value } of cells) {
      if (!formula) continue;
      // WPS keeps a picture in a cell as this formula, which only it knows.
      if (formula.includes("DISPIMG(")) pictures = true;
      else if (value.type === "empty") formulas = true;
    }
  session.notice("formulas", formulas);
  session.notice("cell_pictures", pictures);
}

/** A place in the workbook: `Sheet1!A1`, `'My sheet'!$A$1:$B$2` or `A1`. */
const sheetReference =
  /^#?(?:(?:'((?:[^']|'')+)'|([^'!]+))!)?\$?([A-Z]{1,3})\$?(\d+)(?::.*)?$/i;

async function showExcel(session: Session): Promise<Shown | null> {
  const { XlsxViewer, XlsxWorkbook } = await import("@silurus/ooxml/xlsx");
  const workbook = await XlsxWorkbook.load(session.data, {
    ...(await loadOptions(session)),
    xlsxWorksheetLimits: sheetLimits,
  });
  if (session.closed()) {
    workbook.destroy();
    return null;
  }
  const left =
    session.position && "sheet" in session.position ? session.position : null;
  const offsets = new Map(left?.offsets);
  let sheetShown = 0;
  // From when a sheet is asked for until the component says it is there. It
  // goes to the sheet's top meanwhile, which is no place the reader chose.
  let switching = true;
  function keepOffset() {
    if (switching) return;
    const { x, y } = viewer.getViewportOffset();
    const scale = viewer.getScale();
    offsets.set(viewer.sheetNames[viewer.sheetIndex]!, {
      x: x / scale,
      y: y / scale,
    });
  }
  const viewer = XlsxViewer.fromWorkbook(session.host, workbook, {
    comments: false,
    hiddenSheetMode: "skip",
    errorPlaceholder: { title: session.words.damagedPart, detail: null },
    onError: partError(session),
    onPartFailure: () => session.notice("damaged_part"),
    onSheetChange: (index) => {
      sheetShown = index;
      switching = false;
      const offset = offsets.get(viewer.sheetNames[index]!);
      const scale = viewer.getScale();
      if (offset)
        // The place is set at once, but drawn only when its rows are read, for
        // seconds in a long sheet.
        void viewer
          .setViewportOffset({ x: offset.x * scale, y: offset.y * scale })
          .catch(partError(session));
      void inspectSheet(
        session,
        workbook,
        index,
        () => sheetShown === index,
      ).catch(partError(session));
    },
    onHyperlinkClick: (target) =>
      followLink(session, target, () => {
        if (target.kind !== "internal") return;
        const match = sheetReference.exec(target.ref);
        if (!match) return;
        const name = match[1]?.replaceAll("''", "'") ?? match[2];
        const sheet =
          name === undefined
            ? viewer.sheetIndex
            : viewer.sheetNames.indexOf(name);
        if (sheet < 0 || workbook.isHidden(sheet)) return;
        void (
          sheet === viewer.sheetIndex
            ? Promise.resolve()
            : viewer.goToSheet(sheet)
        )
          .then(() => {
            // Another may have been asked for meanwhile.
            if (viewer.sheetIndex === sheet)
              return viewer.scrollToCell(`${match[3]}${match[4]}`);
          })
          .catch(partError(session));
      }),
  });
  // Wrapped, for the component says a sheet has changed only when the place in
  // the last one is gone. Its own tabs and list of sheets call this too.
  const goToSheet = viewer.goToSheet.bind(viewer);
  viewer.goToSheet = (index) => {
    keepOffset();
    switching = true;
    return goToSheet(index).catch((error: unknown) => {
      // The sheet shown before stays.
      switching = false;
      throw error;
    });
  };
  const sheet = left ? viewer.sheetNames.indexOf(left.sheet) : -1;
  if (sheet >= 0 && !workbook.isHidden(sheet))
    // Asked for even where it is the sheet already named: that one is still on
    // its way, and until it is there the component has nowhere to scroll to.
    await viewer.goToSheet(sheet).catch(partError(session));
  return {
    position: () => {
      keepOffset();
      return { sheet: viewer.sheetNames[viewer.sheetIndex]!, offsets };
    },
    close: () => {
      viewer.destroy();
      workbook.destroy();
    },
  };
}

const show: Record<
  DocumentFormat,
  (session: Session) => Promise<Shown | null>
> = { docx: showWord, xlsx: showExcel, pptx: showPowerPoint };

/**
 * Shows a document in `host`, from the place given if it still has it. What
 * comes back ends it: the place it was at, and everything it holds is let go.
 */
export function openOfficeDocument(
  host: HTMLElement,
  { format, bytes }: Pick<FilePreviewDocument, "format"> & { bytes: Blob },
  position: OfficePosition | null,
  words: Words,
  events: OfficeEvents,
): { close: () => OfficePosition | null } {
  let closed = false;
  let shown: Shown | null = null;
  const notices = new Set<OfficeNotice>();
  function end(): OfficePosition | null {
    closed = true;
    const ending = shown;
    shown = null;
    const at = ending?.position() ?? null;
    ending?.close();
    return at;
  }
  function fail(error: unknown) {
    if (closed) return;
    end();
    events.onFailure(failureOf(error));
  }
  async function start() {
    const data = await bytes.arrayBuffer();
    await Promise.all(
      mappedFaces.map((face) => document.fonts.load(`16px "${face}"`, "中")),
    );
    if (closed) return;
    const opened = await show[format]({
      host,
      data,
      position,
      words,
      closed: () => closed,
      notice: (notice, present = true) => {
        if (closed || notices.has(notice) === present) return;
        if (present) notices.add(notice);
        else notices.delete(notice);
        events.onNotices([...notices]);
      },
      fail,
      openWebLink: events.onWebLink,
    });
    if (!opened) return;
    // It failed, or was let go, while its first page was on the way.
    if (closed) return opened.close();
    shown = opened;
    events.onShown();
  }
  start().catch(fail);
  return { close: end };
}
