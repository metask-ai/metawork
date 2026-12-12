import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from "react";
import { useHostSession, type HostFence } from "./host.tsx";

export type HostReadOptions<T> = {
  /** What is read, as a stable string; `null` reads nothing. */
  key: string | null;
  /** One read of `key` in a fence; its rejection is the read's failure. */
  read(fence: HostFence): Promise<T>;
  /**
   * The Host's announced version of what is read (such as
   * `composerSkillVersion`): a change reads again and keeps what is shown
   * until the new result arrives.
   */
  version?: string;
  /**
   * Releases what reading subscribed to on the Host, in the fence of the
   * last read: when the key changes, when the generation changes, and on
   * unmount. A security epoch change does not release: reading the same key
   * again moves the subscription to the new epoch.
   */
  release?(fence: HostFence): void;
};

export type HostReadState<T> = {
  /** The current audience's result, or null. */
  data: T | null;
  /** The current audience's read failed; `read` rejected with `error`. */
  failure: { error: unknown } | null;
  /** The current audience has no result yet. */
  pending: boolean;
  /** Reads again; while a read is running, once more after it. */
  retry(): void;
};

type Audience = { key: string; generation: string; securityEpoch: string };
type Result<T> = {
  audience: Audience;
  data: T | null;
  failure: { error: unknown } | null;
};

/**
 * An on-demand Host read for a UI (plan §5.4): TanStack's `useQuery` in its
 * semantics and names, without a cache. A result belongs to its audience,
 * `(key, generation, securityEpoch)`: only the current audience's result is
 * returned, so after a generation or security epoch change an older one is
 * not shown even for one frame, and a read that returns late is dropped. One
 * read at a time per audience; a version change or a retry during a read
 * reads once more after it. It does not retry on its own: an unreadable
 * answer is a result `read` returns, and only a rejection is a failure.
 *
 * The generalization of features/skills/useSkillScope.ts.
 */
export function useHostRead<T>(options: HostReadOptions<T>): HostReadState<T> {
  const { generation, securityEpoch } = useHostSession();
  const { key, version } = options;
  const latest = useRef(options);
  useLayoutEffect(() => {
    latest.current = options;
  });
  const audience = useMemo<Audience | null>(
    () => (key === null ? null : { key, generation, securityEpoch }),
    [key, generation, securityEpoch],
  );
  const [result, setResult] = useState<Result<T> | null>(null);
  // The last read of the current key and generation, with the release of
  // the render that made it: what leaving that key releases.
  const lastRead = useRef<{
    fence: HostFence;
    release: HostReadOptions<T>["release"];
  } | null>(null);
  useEffect(() => {
    if (key === null) return;
    return () => {
      const last = lastRead.current;
      lastRead.current = null;
      last?.release?.(last.fence);
    };
  }, [key, generation]);

  const pull = useRef<(() => void) | null>(null);
  useEffect(() => {
    setResult(null);
    if (!audience) return;
    const owner = audience;
    const fence = {
      generation: owner.generation,
      securityEpoch: owner.securityEpoch,
    };
    let attached = true;
    let reading = false;
    let dirty = false;
    async function read() {
      dirty = true;
      if (reading) return;
      reading = true;
      while (attached && dirty) {
        dirty = false;
        lastRead.current = { fence, release: latest.current.release };
        try {
          const data = await latest.current.read(fence);
          if (attached) setResult({ audience: owner, data, failure: null });
        } catch (error) {
          if (attached)
            setResult({ audience: owner, data: null, failure: { error } });
        }
      }
      reading = false;
    }
    pull.current = () => void read();
    return () => {
      attached = false;
      pull.current = null;
    };
  }, [audience]);
  useEffect(() => {
    pull.current?.();
  }, [audience, version]);
  const retry = useCallback(() => pull.current?.(), []);

  const current = result && result.audience === audience ? result : null;
  return {
    data: current?.data ?? null,
    failure: current?.failure ?? null,
    pending: audience !== null && current === null,
    retry,
  };
}
