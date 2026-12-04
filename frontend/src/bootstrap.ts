import {
  installRendererErrorCapture,
  reportRendererError,
} from "./bridge/renderer-errors.ts";

installRendererErrorCapture();
void import("./main.tsx").catch((error: unknown) =>
  reportRendererError("module", error),
);
