import {
  beginFeedback,
  createFeedbackState,
  initialFeedbackContext,
  localFeedbackApplicable,
  observeFeedback,
  quietStatus,
  settleFeedback,
  type FeedbackContext,
  type FeedbackToken,
  type ShellStatus,
  type ShellStatusState,
  type StatusAudience,
} from "./feedback-state.ts";
import { snapshotStore } from "./snapshot.ts";

/**
 * The write side of the feedback store, and the store itself: the operation
 * feedback the command bar, the Task view and the composer show. The module
 * that holds the value is the only one that can change it. R8 keeps this
 * module to app/; stores/feedback.ts takes `feedbackSource`, and nothing
 * else, from it and is what every other layer reads. The transitions are the
 * pure ones of stores/feedback-state.ts.
 */
const initialState = createFeedbackState();
let state = initialState;
let context = initialFeedbackContext;
const listeners = new Set<() => void>();

function publish(next: ShellStatusState) {
  if (state === next) return;
  state = next;
  for (const listener of [...listeners]) listener();
}

/** The read side, for stores/feedback.ts to export. */
export const feedbackSource = {
  get: (): ShellStatusState => state,
  subscribe(listener: () => void): () => void {
    listeners.add(listener);
    return () => {
      listeners.delete(listener);
    };
  },
};

/**
 * Called by the app layer, and by the command bar port it hands to
 * HostProvider for useHostCommand. Each method stands alone: it can be
 * taken off the object.
 */
export const feedbackWriter = {
  /** Applies one transition of stores/feedback-state.ts to the state now. */
  update(transition: (current: ShellStatusState) => ShellStatusState) {
    publish(transition(state));
  },
  /**
   * Where the person is looking, set by the app layer on each render: a
   * local result is announced only when its audience is in view.
   */
  setContext(next: FeedbackContext) {
    context = next;
  },
  /** An operation began: shows it pending until its settle. */
  begin(source: string, audience: StatusAudience): FeedbackToken {
    const started = beginFeedback(state, source, {
      ...quietStatus("feedback.pending", audience),
      local: true,
    });
    publish(started.state);
    return started.token;
  },
  /**
   * The operation `token` began has ended: shows its result, or nothing.
   * A result means nothing once a newer operation of the same source began
   * or the feedback was reset. Its diagnostic is shown only while the
   * snapshot's security epoch is still `diagnosticSecurityEpoch`.
   */
  settle(
    token: FeedbackToken,
    status: ShellStatus | null,
    diagnosticSecurityEpoch?: string,
  ) {
    publish(
      settleFeedback(
        state,
        token,
        status
          ? {
              ...status,
              local: true,
              diagnostic:
                diagnosticSecurityEpoch &&
                diagnosticSecurityEpoch === snapshotStore.get()?.securityEpoch
                  ? status.diagnostic
                  : undefined,
            }
          : null,
        Boolean(
          status &&
          localFeedbackApplicable(context, token.key, status.audience),
        ),
      ),
    );
  },
  /** A local result observed outside an operation. */
  observeLocal(source: string, status: ShellStatus | null) {
    publish(
      observeFeedback(
        state,
        source,
        "result",
        status ? { ...status, local: true } : null,
        Boolean(
          status && localFeedbackApplicable(context, source, status.audience),
        ),
      ),
    );
  },
  /**
   * Back to the start: the provider that owns the store mounted or left.
   * The context stays; the app layer sets it on every render.
   */
  clear() {
    publish(initialState);
  },
};
