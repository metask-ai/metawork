import { useEffect, useState } from "react";
import type {
  FileDescriptionResult,
  FileTarget,
} from "../../contracts/contracts.ts";
import type { FileDescriber } from "./reply-files.ts";

/** What the Host says of one file; null until it answered, or with no target. */
export function useFileDescription(
  target: FileTarget | null,
  describe: FileDescriber | undefined,
): FileDescriptionResult | null {
  const identity = target && JSON.stringify(target);
  const [result, setResult] = useState<{
    identity: string;
    value: FileDescriptionResult;
  } | null>(null);
  useEffect(() => {
    if (!describe || !identity) return;
    const controller = new AbortController();
    describe(JSON.parse(identity) as FileTarget, {
      signal: controller.signal,
      priority: "prefetch",
    }).then(
      (value) => {
        if (!controller.signal.aborted) setResult({ identity, value });
      },
      () => {
        if (!controller.signal.aborted)
          setResult({ identity, value: { state: "error", file: null } });
      },
    );
    return () => controller.abort();
  }, [identity, describe]);
  return result?.identity === identity ? result.value : null;
}
