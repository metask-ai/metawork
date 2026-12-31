import type { ShellStatusState } from "./feedback-state.ts";
import { feedbackSource } from "./feedback-writer.ts";

/**
 * The operation feedback the Renderer shows, as an external store: the
 * results the Task view, the composer and Settings show in place, and
 * what the window reads out. React reads it with `useStore(feedbackStore, …)`; code that must
 * see the latest value after an await reads `feedbackStore.get()`. Only the
 * app layer writes it, through stores/feedback-writer.ts (R8). Its states
 * and transitions are in stores/feedback-state.ts.
 */
export const feedbackStore: {
  get(): ShellStatusState;
  subscribe(listener: () => void): () => void;
} = feedbackSource;
