import { rendererLocationFiles } from "./generated-renderer-locations.ts";

export function rendererChunkFile(path: string) {
  const match = /^\/assets\/([^/]+)-[\w-]{8}\.js$/.exec(path);
  return rendererLocationFiles.find((name) => name === match?.[1]);
}
