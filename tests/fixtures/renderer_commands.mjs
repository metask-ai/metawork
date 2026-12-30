// What the interface can ask about a new Task nobody has written in, asked
// through the interface's own client and read by its own decoders, for a
// folder of MetaWork's own and for a chosen one. Reports what came of each,
// with identities left out, so that a Task that shares its conversation can be
// held against one that does not.
import { BridgeClient } from "../../frontend/src/services/client.ts";
import { initialViewScope } from "../../frontend/src/contracts/contracts.ts";
import { hostBridge } from "./host_bridge.mjs";

const host = hostBridge();
const client = new BridgeClient({
  bridge: host.bridge,
  commandTimeoutMs: 5_000,
});
const outcomes = [];
const plain = (value) =>
  JSON.parse(
    JSON.stringify(value ?? null, (key, inner) =>
      typeof inner === "string" && /^\d+$/.test(inner) ? "#" : inner,
    ),
  );
const pause = () => new Promise((resolve) => setTimeout(resolve, 20));
async function until(what, condition) {
  const end = Date.now() + 12_000;
  for (;;) {
    const value = await condition();
    if (value) return value;
    if (Date.now() > end) throw new Error(`waited in vain for ${what}`);
    await pause();
  }
}
let failed = null;
// A test that hangs says nothing; this one says how far it came.
setTimeout(
  () => host.finish(false, { screen: "ran out of time", outcomes }),
  55_000,
).unref();
try {
  const generation = await client.connect();
  const view = (taskId = null) =>
    client.fetchSnapshot({ ...initialViewScope, taskId });
  const start = await view();
  const provider = start.models.customProviders[0];
  const model = {
    targetModelRef: { sourceId: provider.id, modelId: provider.models[0].id },
    expectedSourceGeneration: provider.sourceGeneration,
    expectedCatalogGeneration: provider.catalogGeneration,
  };
  const chosen = await client.workspaces.choose();
  const folder = await until("the chosen folder", async () =>
    (await view()).workspaces.find((one) => one.id === chosen.workspaceId),
  );
  for (const kind of ["automatic", "manual"]) {
    const note = (name, value) =>
      outcomes.push([`${kind} ${name}`, plain(value)]);
    const ask = async (name, request) => {
      try {
        note(name, await request());
      } catch (error) {
        note(name, { threw: error.message.split("\n")[0] });
      }
    };
    const create = (skill = null) =>
      client.tasks.create(
        kind === "manual"
          ? {
              kind,
              workspaceId: folder.id,
              expectedWorkspaceEpoch: folder.epoch,
              ensureProjectEntry: true,
            }
          : { kind },
        model,
        skill?.catalogRevision ?? null,
        skill?.selectionRevision ?? null,
        "manual",
        null,
      );
    const page = async (taskId) =>
      (await view(taskId)).tasks.find((task) => task.id === taskId);
    // The Task's Runs once there are `turns` of them, all ended, and why
    // messages came back instead.
    const answered = (taskId, turns = 1) =>
      until("the turn", async () => {
        const task = await page(taskId);
        const givenBack = task.inputSubmissions
          .filter((one) => one.state === "failed")
          .map((one) => one.reason);
        const runs = task.runs.map((run) => run.terminal?.outcome);
        const ended = runs.length >= turns && runs.every(Boolean);
        return (
          (ended || givenBack.length > 0) &&
          !task.activeOperation && { runs, givenBack }
        );
      });

    const created = await create();
    note("create", created);
    const id = created.taskId;
    const epoch = async () => (await page(id)).binding.epoch;
    await ask("view", async () => {
      const task = await page(id);
      return Object.fromEntries(
        [
          "inputReady",
          "inputAcceptance",
          "lifecycle",
          "compactBlocker",
          "availableApprovalModes",
          "modelSelectionAvailability",
          "mcpAuthority",
          "continuationAvailable",
          "continuationUnavailableReason",
          "continuationRecoveryAvailable",
          "activeOperation",
        ].map((name) => [name, task[name]]),
      );
    });
    await ask("watchShared", () => client.tasks.watchShared(id, [id]));
    await ask("sharedMessages", () => client.tasks.sharedMessages(id, 1, 0));
    await ask("process", () => client.tasks.process(id, "1", "0"));
    await ask("changes", () => client.files.changes(id, null));
    await ask("listDirectory", async () => {
      const { workspaces } = await view(id);
      const { workspaceId } = await page(id);
      const { epoch: at } = workspaces.find((one) => one.id === workspaceId);
      return client.files.listDirectory(id, workspaceId, at, "");
    });
    await ask("setApprovalMode", async () =>
      client.tasks.setApprovalMode(
        id,
        "full_access",
        await epoch(),
        (await page(id)).approvalRevision,
      ),
    );
    await ask("the mode after", () =>
      until("the mode", async () => {
        const task = await page(id);
        return task.approvalChange
          ? null
          : [task.approvalMode, task.approvalResult];
      }),
    );
    await ask("selectModel", async () =>
      client.tasks.selectModel(
        id,
        (await page(id)).modelIntent.selectionRevision,
        model.targetModelRef,
        model.expectedSourceGeneration,
        model.expectedCatalogGeneration,
      ),
    );
    await ask("rename", () => client.tasks.rename(id, "Another name"));
    await ask("setPinned", () => client.tasks.setPinned(id, true));
    await ask("setProject", () => client.tasks.setProject(id, null));
    await ask("compact", () =>
      epoch().then((at) => client.tasks.compact(id, at)),
    );
    await ask("cancelCompact", () => client.cancelCompact(id, "1"));
    await ask("retrySessionClose", () =>
      epoch().then((at) => client.tasks.retrySessionClose(id, at)),
    );
    await ask("refreshTaskSkillCatalog", () =>
      epoch().then((at) => client.refreshTaskSkillCatalog(id, at)),
    );
    await ask("cancel", () => client.cancel(id, "1"));
    await ask("markCompletionSeen", () =>
      client.tasks.markCompletionSeen(id, "1"),
    );
    await ask("insertInput", () => client.tasks.insertInput(id, "nothing"));
    await ask("interruptWithInput", () =>
      client.tasks.interruptWithInput(id, "1", "nothing"),
    );
    await ask("stopInput", () => client.tasks.stopInput(id, "nothing"));
    await ask("withdrawInput", () => client.tasks.withdrawInput(id, "nothing"));
    await ask("deleteInput", () => client.tasks.deleteInput(id, "nothing"));
    await ask("retryInput", () =>
      client.tasks.retryInput(id, "nothing", "again"),
    );
    await ask("editInput", () =>
      client.tasks.editInput("edit", id, "1", {
        kind: "text",
        text: "Edited 01",
      }),
    );
    await ask("recover", () =>
      client.tasks.recover("recover", id, "1", { action: "retry", text: null }),
    );
    // A shared Task is archived once its copy is, and is asked to be only
    // while nothing else goes on in it.
    for (const wanted of [true, false])
      await ask(`archive ${wanted}`, () =>
        until("the archive", async () => {
          if ((await page(id)).archived === wanted) return true;
          await client.tasks.archive(id, wanted).catch((error) => {
            if (!error.message.endsWith("TaskBusy")) throw error;
          });
          return false;
        }),
      );
    for (const action of [
      "take_over",
      "confirm",
      "cancel",
      "retry",
      "open_from_copy",
      "dismiss",
    ])
      await ask(`actOnShared ${action}`, () =>
        client.tasks.actOnShared(id, action),
      );
    await ask("controlGoal", () => client.tasks.controlGoal(id, "resume"));
    await ask("stop", () => client.tasks.stop(id));
    await ask("the view after", async () => {
      const task = await page(id);
      return [task.inputAcceptance, task.lifecycle, task.activeOperation];
    });
    await ask("the first message", () =>
      client.tasks.sendInput(
        `first-${kind}`,
        id,
        { kind: "text", text: "Turn 01" },
        "next_run",
      ),
    );
    await ask("the turn", () => answered(id));
    await ask("the next message", () =>
      client.tasks.sendInput(
        `next-${kind}`,
        id,
        { kind: "text", text: "Turn 02" },
        "next_run",
      ),
    );
    await ask("the next turn", () => answered(id, 2));
    await ask("delete", () => client.tasks.delete(id));
    await ask("deleted", () =>
      until("the deletion", async () => !(await page(id))),
    );

    // The first message names a Skill, chosen before the Task was there.
    await ask("a Skill first", async () => {
      const scope =
        kind === "manual"
          ? {
              kind: "project",
              workspaceId: folder.id,
              workspaceEpoch: folder.epoch,
            }
          : { kind: "personal" };
      const catalog = await until("the Skills", async () => {
        const { securityEpoch } = await view();
        const read = await client.skills.readScope(
          generation,
          securityEpoch,
          "composer",
          scope,
        );
        return (
          read?.catalog?.skills.some(
            (one) => one.invocationName === "first-probe",
          ) && read.catalog
        );
      });
      const skill = catalog.skills.find(
        (one) => one.invocationName === "first-probe",
      );
      const reference = {
        skillId: skill.skillId,
        catalogRevision: catalog.revision,
        selectionRevision: catalog.selectionRevision,
      };
      const task = await create(reference);
      const sent = await client.tasks.sendInput(
        `skill-${kind}`,
        task.taskId,
        { kind: "skill", ...reference, argumentValues: [] },
        "next_run",
      );
      return [sent, await answered(task.taskId)];
    });
  }
} catch (error) {
  failed = error.stack;
}
host.finish(!failed, { screen: failed ?? "", outcomes });
