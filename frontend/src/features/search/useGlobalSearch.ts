import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useState,
} from "react";
import type { AppSnapshot, SearchCursor } from "../../contracts/contracts.ts";
import type { ShellRoute } from "../../stores/navigation.ts";
import {
  boundedSearchQuery,
  searchApp,
  type SearchResult,
} from "../../stores/selectors.ts";
import { snapshotStore } from "../../stores/snapshot.ts";
import { selectableTask } from "../../stores/task-visibility.ts";

export type GlobalSearchInput = {
  /** Search is open over the page (navigation). */
  open: boolean;
  /** The snapshot the App renders, whose search page the results come from. */
  snapshot: AppSnapshot;
  /** The connection generation: a new one starts the results again. */
  generation: string;
  /** The page and the Task it shows, where a chosen result must show. */
  route: ShellRoute;
  activeTaskId: string | null;
  /** Opens the Task of a chosen result (navigation). */
  openTask(taskId: string): void;
  /**
   * The chosen result's Task is shown: navigation closes Settings and
   * search over it and gives the Task focus.
   */
  showResult(taskId: string): void;
};

/**
 * What global search shows: the query, the one the Host searches once the
 * person pauses, the page of results, and a chosen result until its Task
 * shows. Navigation opens and closes search and puts focus back (app/
 * navigation.ts); it calls `opening` and `closed` so each search starts
 * afresh, however it closed. The App reads `hostQuery` and `cursor` into the
 * view scope, and renders the dialog with `dialog`.
 */
export function useGlobalSearch({
  open,
  snapshot,
  generation,
  route,
  activeTaskId,
  openTask,
  showResult,
}: GlobalSearchInput) {
  const [selection, setSelection] = useState<string | null>(null);
  const [selectionUnavailable, setSelectionUnavailable] = useState(false);
  const [query, setQuery] = useState("");
  const [hostQuery, setHostQuery] = useState("");
  const [cursor, setCursor] = useState<SearchCursor | null>(null);
  useEffect(() => {
    if (!open || query.trim() === hostQuery) return;
    const timer = setTimeout(() => {
      setHostQuery(query.trim());
      setCursor(null);
    }, 180);
    return () => clearTimeout(timer);
  }, [hostQuery, open, query]);
  useEffect(() => {
    setCursor(null);
  }, [snapshot.securityEpoch, generation]);
  const queryReady = open && query.trim() === hostQuery;
  function matchesPage(view: AppSnapshot) {
    return (
      queryReady &&
      view.scope.search &&
      view.scope.searchQuery === hostQuery &&
      JSON.stringify(view.scope.searchCursor) === JSON.stringify(cursor)
    );
  }
  const current = matchesPage(snapshot);
  const page = current ? snapshot.searchIndex : null;
  const nextCursor = page?.stale ? null : (page?.nextCursor ?? null);
  const results = useMemo(
    () => (current ? searchApp(snapshot, hostQuery) : []),
    [hostQuery, snapshot, current],
  );
  useEffect(() => {
    if (page?.stale) setCursor(null);
  }, [page]);
  // A chosen result is done once its Task shows; one that did not show is
  // said to be unavailable.
  useLayoutEffect(() => {
    if (selection === null) return;
    const latest = snapshotStore.get();
    if (
      !open ||
      route !== "workbench" ||
      activeTaskId !== selection ||
      !latest ||
      !selectableTask(latest, selection)
    ) {
      setSelection(null);
      if (open) setSelectionUnavailable(true);
      return;
    }
    showResult(selection);
  }, [showResult, route, open, selection, activeTaskId]);
  useEffect(() => {
    if (nextCursor && results.length === 0) setCursor(nextCursor);
  }, [nextCursor, results.length]);
  function select(result: SearchResult) {
    if (!open || selection !== null) return;
    const latest = snapshotStore.get();
    if (
      !latest ||
      !matchesPage(latest) ||
      !searchApp(latest, hostQuery).some(
        (candidate) => candidate.key === result.key,
      )
    ) {
      setSelectionUnavailable(true);
      return;
    }
    setSelection(result.taskId);
    openTask(result.taskId);
  }
  /** Search opens: no earlier result is still said to be unavailable. */
  const opening = useCallback(() => setSelectionUnavailable(false), []);
  /** Search closed: the next one starts with no query and no result. */
  const closed = useCallback(() => {
    setSelection(null);
    setQuery("");
    setHostQuery("");
    setCursor(null);
  }, []);
  return {
    hostQuery,
    cursor,
    opening,
    closed,
    /** The GlobalSearch dialog's view of it. */
    dialog: {
      selectionUnavailable,
      query,
      results,
      loading:
        Boolean(query.trim()) &&
        (!page || page.stale || (results.length === 0 && nextCursor !== null)),
      hasMore: results.length > 0 && nextCursor !== null,
      onMore: nextCursor ? () => setCursor(nextCursor) : undefined,
      onFirst: queryReady && cursor ? () => setCursor(null) : undefined,
      onQuery: (next: string) => {
        setSelectionUnavailable(false);
        setQuery(boundedSearchQuery(next));
      },
      onSelect: select,
    },
  };
}
