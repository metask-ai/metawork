import type { WorkspaceView } from "../../contracts/contracts.ts";
import { useHostSession } from "../../services/react/host.tsx";
import { useProjectCommands } from "./hooks.ts";
import { WorkspaceDirectoryFact } from "./WorkspaceDirectoryFact.tsx";

/**
 * The Task information's working directory, opening its folder through
 * the Host.
 */
export function TaskWorkspaceDirectory({
  workspace,
}: {
  workspace: WorkspaceView | undefined;
}) {
  const { unavailable } = useHostSession();
  const commands = useProjectCommands();
  return (
    <WorkspaceDirectoryFact
      workspace={workspace}
      disabled={unavailable}
      onOpen={workspace ? () => commands.open(workspace) : undefined}
    />
  );
}
