import { useI18n } from "../../i18n/context.ts";
import { feedbackStore } from "../../stores/feedback.ts";
import { useStore } from "../../stores/react/use-store.ts";

/** Why Add project failed, for the Task list's projects section. */
export function AddProjectNotice() {
  const { t } = useI18n();
  const feedback = useStore(
    feedbackStore,
    (state) => state.entries["workspace:add-project"],
  );
  return feedback?.tone === "attention" ? (
    <p className="task-list-empty" role="status">
      {t(feedback.id, feedback.values)}
    </p>
  ) : null;
}
