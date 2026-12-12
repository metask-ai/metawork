import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from "react";
import { initialViewScope, type ViewScope } from "../../contracts/contracts.ts";
import { BridgeClient } from "../client.ts";
import { AppConnection, type AppConnectionCallbacks } from "../connection.ts";

/**
 * The Host session as React state: which connection generation the Renderer
 * is on and whether it may act on it. The connection itself stays with
 * AppConnection (services/connection.ts); this only reports it.
 */
export type HostSession = {
  /** AppConnection's current generation; "0" while there is none. */
  generation: string;
  /** The connection holds a confirmed view of the current generation. */
  ready: boolean;
  /** View synchronization failed and waits for a retry. */
  viewSyncFailed: boolean;
  /** No Host command may start: `viewSyncFailed || !ready`. */
  unavailable: boolean;
  /** A retry of view synchronization, or a recovery, is running. */
  retrying: boolean;
  /** Waits for the next committed view of the current scope. */
  refresh(): Promise<void>;
  /**
   * Retries view synchronization, one at a time: a call during a retry waits
   * for it, and asks again only to replace the connection when the running
   * one does not. With `expectedGeneration`, a retry the generation has
   * already moved past does nothing. The connection publishes the outcome.
   */
  retry(options?: {
    replaceConnection?: boolean;
    expectedGeneration?: string;
  }): Promise<void>;
};

/**
 * The connection events the app layer's snapshot acceptance hub handles, in
 * the order AppConnection raises them. The hub runs them before rendering:
 * its steps depend on that order (plan §7).
 */
export type HostConnectionEvents = Required<
  Pick<
    AppConnectionCallbacks,
    "onSnapshot" | "onStatus" | "onGeneration" | "onSecurityInvalidated"
  >
>;

/** The app layer's hold on the connection: its events and its view scope. */
export type HostConnection = {
  /** Installs the acceptance hub; returns its removal. One hub at a time. */
  listen(events: HostConnectionEvents): () => void;
  /** The view scope the connection reads; kept for a later connection. */
  setScope(scope: ViewScope): Promise<void>;
};

type HostContextValue = {
  client: BridgeClient;
  session: HostSession;
  connection: HostConnection;
};

const HostContext = createContext<HostContextValue | null>(null);

function useHostContext() {
  const value = useContext(HostContext);
  if (!value) throw new Error("Host hooks need a HostProvider above them");
  return value;
}

/**
 * Holds the BridgeClient and the lifetime of its AppConnection, and provides
 * the session they report. `client` is for tests; the Renderer makes its own.
 */
export function HostProvider(props: {
  client?: BridgeClient;
  children: ReactNode;
}) {
  const client = useMemo(
    () => props.client ?? new BridgeClient(),
    [props.client],
  );
  const [generation, setGeneration] = useState("0");
  const [ready, setReady] = useState(false);
  const [viewSyncFailed, setViewSyncFailed] = useState(false);
  const [retrying, setRetrying] = useState(false);
  const connectionRef = useRef<AppConnection | null>(null);
  const generationRef = useRef("0");
  const scopeRef = useRef<ViewScope>(initialViewScope);
  const hubRef = useRef<HostConnectionEvents | null>(null);
  const retryRef = useRef<{
    promise: Promise<void>;
    replace: boolean;
  } | null>(null);

  useEffect(() => {
    let cancelled = false;
    const current = new AppConnection(client, {
      onSnapshot: (next, nextGeneration) => {
        if (!cancelled) hubRef.current?.onSnapshot(next, nextGeneration);
      },
      onStatus: (next) => {
        if (cancelled) return;
        setRetrying(next.kind === "recovering");
        hubRef.current?.onStatus(next);
      },
      onReady: (next) => {
        if (!cancelled) setReady(next);
      },
      onSecurityInvalidated: (securityEpoch, nextGeneration) => {
        if (!cancelled)
          hubRef.current?.onSecurityInvalidated(securityEpoch, nextGeneration);
      },
      onGeneration: (next) => {
        if (cancelled) return;
        generationRef.current = next;
        hubRef.current?.onGeneration(next);
        setGeneration(next);
      },
      onViewSyncFailed: (failed) => {
        if (!cancelled) setViewSyncFailed(failed);
      },
    });
    connectionRef.current = current;
    void current.setScope(scopeRef.current).catch(() => undefined);
    void current.start().catch(() => undefined);
    const onPageHide = () => {
      void current.stop();
    };
    window.addEventListener("pagehide", onPageHide);
    return () => {
      cancelled = true;
      if (connectionRef.current === current) connectionRef.current = null;
      setReady(false);
      window.removeEventListener("pagehide", onPageHide);
      void current.stop();
    };
  }, [client]);

  const refresh = useCallback(() => {
    const current = connectionRef.current;
    return current
      ? current.refresh()
      : Promise.reject(new Error("App connection is unavailable"));
  }, []);

  const retry = useCallback(
    async (
      options: {
        replaceConnection?: boolean;
        expectedGeneration?: string;
      } = {},
    ): Promise<void> => {
      const { replaceConnection = false, expectedGeneration } = options;
      if (expectedGeneration && expectedGeneration !== generationRef.current)
        return;
      const pending = retryRef.current;
      if (pending) {
        await pending.promise;
        if (replaceConnection && !pending.replace)
          await retry({ replaceConnection: true, expectedGeneration });
        return;
      }
      const promise = (async () => {
        setRetrying(true);
        try {
          const current = connectionRef.current;
          if (!current) throw new Error("App connection is not available");
          await current.retry({ replaceConnection });
        } catch {
          // The connection owner publishes the final failure and readiness.
        } finally {
          setRetrying(false);
        }
      })();
      retryRef.current = { promise, replace: replaceConnection };
      try {
        await promise;
      } finally {
        if (retryRef.current?.promise === promise) retryRef.current = null;
      }
    },
    [],
  );

  const connection = useMemo<HostConnection>(
    () => ({
      listen(events) {
        hubRef.current = events;
        return () => {
          if (hubRef.current === events) hubRef.current = null;
        };
      },
      setScope(scope) {
        scopeRef.current = scope;
        return connectionRef.current?.setScope(scope) ?? Promise.resolve();
      },
    }),
    [],
  );

  const session = useMemo<HostSession>(
    () => ({
      generation,
      ready,
      viewSyncFailed,
      unavailable: viewSyncFailed || !ready,
      retrying,
      refresh,
      retry,
    }),
    [generation, ready, viewSyncFailed, retrying, refresh, retry],
  );
  const value = useMemo(
    () => ({ client, session, connection }),
    [client, session, connection],
  );
  return (
    <HostContext.Provider value={value}>{props.children}</HostContext.Provider>
  );
}

/** The Host session: generation, readiness, refresh and retry. */
export function useHostSession(): HostSession {
  return useHostContext().session;
}

/**
 * The BridgeClient of this session. R7: only features' hooks, app/provider.tsx
 * and, while they migrate, the app/ files R10 still caps may import this.
 */
export function useHostClient(): BridgeClient {
  return useHostContext().client;
}

/**
 * The connection's events and view scope, for the app layer: its snapshot
 * acceptance hub and the scope it composes. R7: only app/ imports this;
 * features read the session.
 */
export function useHostConnection(): HostConnection {
  return useHostContext().connection;
}
