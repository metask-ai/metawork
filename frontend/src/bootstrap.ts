import {
  installRendererErrorCapture,
  reportRendererError,
} from "./services/renderer-errors.ts";

installRendererErrorCapture();
void import("./main.tsx").catch((error: unknown) =>
  reportRendererError("module", error),
);
