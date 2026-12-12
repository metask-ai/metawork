import { useEffect, useMemo } from "react";

import type { BridgeClient } from "../services/client.ts";
import { HostDraftStore } from "../features/composer/host-drafts.ts";
import { importLegacyHandoffDrafts } from "./legacy-handoff-drafts-import.ts";

/**
 * The drafts the Host keeps, for this page. Each new connection first hands
 * over the handoff drafts an older release left in this WebView, then reads
 * which drafts exist. A page about to be hidden sends what it still holds.
 */
export function useHostDrafts(
  client: BridgeClient,
  connected: boolean,
  generation: string,
) {
  const store = useMemo(() => new HostDraftStore(client), [client]);
  useEffect(() => {
    store.reopen();
    if (!connected) {
      store.disconnect();
      // Leaving: whatever is still pending goes out now, once.
      return () => store.close();
    }
    let current = true;
    void (async () => {
      // A failed import keeps the old keys for the next connection.
      await importLegacyHandoffDrafts(client).catch(() => {});
      if (current) await store.connect(client);
    })().catch(() => {});
    return () => {
      current = false;
      store.close();
    };
  }, [client, connected, generation, store]);
  useEffect(() => {
    const hidden = () => {
      if (document.visibilityState === "hidden") store.flush();
    };
    document.addEventListener("visibilitychange", hidden);
    return () => document.removeEventListener("visibilitychange", hidden);
  }, [store]);
  return store;
}
