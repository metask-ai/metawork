import type {
  AutomaticWorkspaceRootMutationResult,
  WorkspaceChoice,
  WorkspaceOpenResult,
  WorkspaceView,
} from "../../contracts/contracts.ts";
import type { BridgeClient } from "../../services/client.ts";
import { BridgeCommandTimeoutError } from "../../services/command-timeout.ts";
import { useHostClient, useHostSession } from "../../services/react/host.tsx";
import {
  useHostCommand,
  type HostCommandCall,
} from "../../services/react/host-command.ts";
import {
  isStaleHostCommand,
  settledValue,
} from "../../services/react/settled-value.ts";
import { attentionStatus } from "../../stores/feedback-state.ts";
import { snapshotStore } from "../../stores/snapshot.ts";
import type {
  AutomaticWorkspaceRootActions,
  AutomaticWorkspaceRootMutationOutcome,
} from "./AutomaticWorkspaceRootSetting.tsx";

/** The Host requests this feature sends: `metawork.workspaces`. */
type WorkspaceHost = Pick<BridgeClient, "workspaces">;

function errorText(error: unknown) {
  return error instanceof Error ? error.message : String(error);
}

/**
 * Where a directory choice's feedback shows and what its result shows
 * there: the asker's to say. The new task's draft asks for one, and keeps
 * its feedback with the draft.
 */
export type WorkspaceChoiceFeedback = NonNullable<
  HostCommandCall<WorkspaceChoice>["feedback"]
>;

export type WorkspaceChoices = {
  /**
   * Asks the Host for a directory in its native dialog. Answers the choice
   * once the committed view it made was read, or could not be; answers null
   * when there is no choice to apply: it failed, another choice or Add
   * project was in flight, the session was unavailable, or the answer came
   * in a newer generation.
   */
  choose(feedback: WorkspaceChoiceFeedback): Promise<WorkspaceChoice | null>;
  /** Asks the Host for a directory in its native dialog, as a project. */
  addProject(): Promise<void>;
};

/**
 * The commands that ask the person for a directory: a choice for a new
 * task's draft, and Add project. Each holds `workspace.choose`
 * from its Host command to the end of the committed view it waits
 * for, one at a time; other features observe the key. A new generation
 * ends what an older one held, and an answer it brings back is dropped.
 */
export function useWorkspaceChoices(): WorkspaceChoices {
  const client: WorkspaceHost = useHostClient();
  const { refresh } = useHostSession();
  // The person's choice, under the key, through the view it waits for.
  const choice = useHostCommand({ exclusive: true });
  // Its Host command: an answer of an older generation ends the choice
  // there, before any view is read for it. The `refresh` option does not
  // fit Add project, which shows its result before it reads the view, under
  // the key.
  const host = useHostCommand<WorkspaceChoice>();
  return {
    async choose(feedback) {
      const outcome = await choice.run(
        async () => {
          const result = await settledValue(
            host.run(() => client.workspaces.choose()),
          );
          // Committed already: a failed read of the view is the
          // connection's to report. The draft takes no message in a
          // directory until a view shows it.
          await refresh().catch(() => undefined);
          return result;
        },
        { key: "workspace.choose", feedback },
      );
      return outcome.kind === "settled" ? outcome.value : null;
    },
    async addProject() {
      await choice.run(
        async () => {
          const audience = { scope: "workspace" as const, workspaceId: null };
          const outcome = await host.run(() => client.workspaces.addProject(), {
            feedback: {
              source: "workspace:add-project",
              audience,
              settle: (result) =>
                result.kind === "settled"
                  ? null
                  : attentionStatus(
                      errorText(result.error) === "WorkspaceDirectoryCapacity"
                        ? "workspace.directory_capacity"
                        : "task.add_project_failed",
                      audience,
                    ),
            },
          });
          // The Host result is already committed. A failed follow-up
          // refresh is published by the connection owner, never reported
          // as a failed operation.
          if (outcome.kind === "settled" || outcome.kind === "failed")
            await refresh().catch(() => undefined);
        },
        { key: "workspace.choose" },
      );
    },
  };
}

export type ProjectCommands = {
  /** Pins or unpins the project; its feedback shows under its heading. */
  setPinned(workspace: WorkspaceView, pinned: boolean): Promise<void>;
  /** Opens the project's folder in the system file manager. */
  open(workspace: WorkspaceView): Promise<WorkspaceOpenResult>;
  /** Removes the project from the list; answers whether the Host did. */
  remove(workspace: WorkspaceView): Promise<boolean>;
};

/**
 * A project's commands, for the views that await them: an answer of an
 * older generation rejects with StaleHostCommandError, and one the session
 * could not take was not sent and fails.
 */
export function useProjectCommands(): ProjectCommands {
  const client: WorkspaceHost = useHostClient();
  const { refresh } = useHostSession();
  // A pin's result shows before the committed view is read; a failure is
  // explained from the view read after it.
  const pin = useHostCommand({ refreshOnError: true });
  const open = useHostCommand<WorkspaceOpenResult>();
  // The view is read after any answer, before the menu learns it; one that
  // cannot be read is the connection's to report, never the removal's.
  const removal = useHostCommand<{ accepted: boolean }>({
    refresh: true,
    refreshOnError: true,
  });
  return {
    async setPinned(workspace, pinned) {
      const audience = {
        scope: "workspace" as const,
        workspaceId: workspace.id,
      };
      const outcome = await pin.run(
        () =>
          client.workspaces.setProjectPinned(
            workspace.id,
            workspace.epoch,
            pinned,
          ),
        {
          feedback: {
            source: `workspace:pin:${workspace.id}`,
            audience,
            settle: (result) => {
              if (result.kind === "settled")
                return result.value.reason === null
                  ? null
                  : attentionStatus("workspace.pin_failed", audience, {
                      diagnostic: result.value.reason,
                    });
              const timedOut =
                result.error instanceof BridgeCommandTimeoutError;
              const confirmed =
                timedOut &&
                snapshotStore
                  .get()
                  ?.workspaces.find((current) => current.id === workspace.id)
                  ?.projectPinned === pinned;
              return confirmed
                ? null
                : attentionStatus(
                    timedOut
                      ? "workspace.pin_not_confirmed"
                      : "workspace.pin_failed",
                    audience,
                    { diagnostic: errorText(result.error) },
                  );
            },
          },
        },
      );
      if (outcome.kind === "settled") await refresh().catch(() => undefined);
    },
    open: (workspace) =>
      settledValue(
        open.run(() => client.workspaces.open(workspace.id, workspace.epoch)),
      ),
    async remove(workspace) {
      const result = await settledValue(
        removal.run(() =>
          client.workspaces.removeProject(workspace.id, workspace.epoch),
        ),
      );
      return result.accepted;
    },
  };
}

/**
 * The automatic workspace root's commands, for its Settings row. None is
 * sent while the session is unavailable: it answers `false`. A change the
 * Host applied awaits the committed view before it answers; a cancelled
 * choice answers at once; a failure awaits the committed view too, then
 * answers `false`. An answer of an older generation reads no view and
 * rejects with StaleHostCommandError: the row shows nothing for it.
 */
export function useAutomaticWorkspaceRootCommands(): AutomaticWorkspaceRootActions {
  const client: WorkspaceHost = useHostClient();
  // A failed read of the view is the connection's to report, never the
  // command's.
  const command = useHostCommand<AutomaticWorkspaceRootMutationResult>({
    refresh: (result) => result.outcome === "applied",
    refreshOnError: true,
  });
  async function mutate(
    call: () => Promise<AutomaticWorkspaceRootMutationResult>,
  ): Promise<AutomaticWorkspaceRootMutationOutcome> {
    try {
      return (await settledValue(command.run(call))).outcome;
    } catch (error) {
      if (isStaleHostCommand(error)) throw error;
      return false;
    }
  }
  return {
    choose: (expectedGeneration) =>
      mutate(() => client.workspaces.chooseAutomaticRoot(expectedGeneration)),
    reset: (expectedGeneration) =>
      mutate(() => client.workspaces.resetAutomaticRoot(expectedGeneration)),
    retry: (expectedGeneration) =>
      mutate(() => client.workspaces.retryAutomaticRoot(expectedGeneration)),
  };
}
