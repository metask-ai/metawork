/**
 * For App tests that drive a lost sync and its explicit retry: the
 * connection's notice shows at once, and an outage waits for the retry
 * instead of recovering on its own. app-connection.test.mjs tests the waits
 * themselves, and task-panel.test.mjs the notice's delay.
 */
export async function holdSyncFailures(vite) {
  const { connectionNoticeTiming } = await vite.ssrLoadModule(
    "/src/app/ConnectionNotice.tsx",
  );
  const { outageRetryDelays } = await vite.ssrLoadModule(
    "/src/services/connection.ts",
  );
  connectionNoticeTiming.delayMs = 0;
  outageRetryDelays.length = 0;
  return { connectionNoticeTiming, outageRetryDelays };
}
