// Test bootstrap for the normal Renderer. The driver supplies scoped snapshots.
import { BridgeClient } from "/src/bridge/client.ts";

const canvas = document.createElement("canvas");
canvas.width = 1800;
canvas.height = 1100;
const image = {
  id: "scene",
  width: canvas.width,
  height: canvas.height,
  src: canvas.toDataURL(),
  valid: () => true,
  current: () => true,
  subscribe: () => () => {},
  beginDecode: async () => () => {},
};
Object.assign(BridgeClient.prototype, {
  available: () => true,
  connect: async () => "1",
  ping: async () => {},
  disconnect: async () => {},
  onShortcut: () => () => {},
  onHostSignal: () => () => {},
  onTaskOpen: () => () => {},
  onWorkbenchRevision: () => () => {},
  fetchSnapshot: async (scope) =>
    (
      await fetch(
        "/test-snapshot?scope=" + encodeURIComponent(JSON.stringify(scope)),
      )
    ).json(),
  previewFile: async (target) => {
    if (target.kind !== "reference" || target.fileReferenceId !== image.id)
      throw new Error("Unexpected image preview target");
    return {
      state: "ready",
      content: "",
      redacted: false,
      truncated: false,
      image,
    };
  },
});
await import("/src/main.tsx");
