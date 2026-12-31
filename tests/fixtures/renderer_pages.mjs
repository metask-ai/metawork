// Every page of a Task, asked for through the interface's own client and read
// by its own decoders: the latest turns, then each earlier page the way
// scrolling up asks for it, and the steps of every group the way opening it
// does. Reports of each turn on which page it was, how it stands, how many
// calls each of its groups counts and how many of them could be read, what
// became of the messages added to it, and what it asked and still asks.
import { BridgeClient } from "../../frontend/src/services/client.ts";
import { initialViewScope } from "../../frontend/src/contracts/contracts.ts";
import { hostBridge } from "./host_bridge.mjs";

const [taskId] = process.argv.slice(2);
const host = hostBridge();
const client = new BridgeClient({
  bridge: host.bridge,
  commandTimeoutMs: 5_000,
});
const outcomes = [];

/** The calls of one group, read page by page. */
async function steps(run, { firstOrder, lastOrder }) {
  let read = 0;
  let after = String(BigInt(firstOrder) - 1n);
  while (after !== null) {
    const page = await client.tasks.process(taskId, run.id, after, lastOrder);
    read += page.entries.filter((entry) => "id" in entry).length;
    after = page.nextAfterOrder;
  }
  return read;
}

let failure = null;
try {
  await client.connect();
  let beforeRunId = null;
  do {
    const latest = beforeRunId === null;
    const { taskPage, historyPage } = await client.fetchSnapshot({
      ...initialViewScope,
      taskId,
      beforeRunId,
    });
    for (const run of latest ? taskPage.task.runs : historyPage.runs) {
      const groups = [];
      for (const group of run.process.segments)
        groups.push({
          calls: Object.values(group.tools).reduce((sum, n) => sum + n, 0),
          read: await steps(run, group),
        });
      outcomes.push([
        run.input.text ?? run.input.kind,
        {
          page: latest ? "latest" : "earlier",
          phase: run.phase,
          groups,
          added: run.additionalInputs.map((input) => input.state),
          waits: taskPage.task.pendingUi?.runId === run.id,
          approvals: taskPage.task.uiHistory.filter(
            (record) => record.runId === run.id,
          ).length,
        },
      ]);
    }
    beforeRunId = (latest ? taskPage : historyPage).nextBeforeRunId;
  } while (beforeRunId !== null);
} catch (error) {
  failure = error.message.split("\n")[0];
}
host.finish(failure === null, { screen: failure ?? "", outcomes });
