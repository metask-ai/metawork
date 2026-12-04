import assert from "node:assert/strict";
import {
  chmod,
  cp,
  readFile,
  rename,
  rm,
  unlink,
  writeFile,
} from "node:fs/promises";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";

// Restart a closed, known-good desktop profile once for each fault. Assert all
// storage events of the affected owner, including events caused by the snapshot.
export async function verifyStorageFailures({
  dataRoot,
  fixtureRoot,
  openSnapshot,
  stopApplication,
  pid,
  evidence,
}) {
  const clean = join(fixtureRoot, "clean-storage");
  await rename(dataRoot, clean);
  const failures = [];
  async function restart(label, prepare, check, restorePermissions) {
    await cp(clean, dataRoot, { recursive: true });
    try {
      await prepare();
      const state = await openSnapshot();
      const log = await stopApplication(label);
      const rows = log
        .trimEnd()
        .split("\n")
        .map(JSON.parse)
        .filter((row) => row.pid === pid());
      function expectFailure(store, origin, error) {
        const events = rows.filter(
          (row) =>
            row.fields.store === store && row.event.startsWith("storage."),
        );
        assert.deepEqual(
          events.map((row) => [row.event, row.level, row.fields.origin]),
          [["storage.open_failed", "error", origin]],
          label,
        );
        assert.match(events[0].fields.error, error);
        failures.push(events[0]);
      }
      check(state, expectFailure);
    } finally {
      if (restorePermissions) await restorePermissions();
      await rm(dataRoot, { recursive: true, force: true });
    }
  }

  await restart(
    "migration mismatch",
    () => {
      const db = new DatabaseSync(
        join(dataRoot, "workbench", "workbench-history.sqlite"),
      );
      try {
        assert.equal(
          db
            .prepare(
              "UPDATE _metawork_storage_migrations SET checksum=zeroblob(32) WHERE version=1",
            )
            .run().changes,
          1,
        );
      } finally {
        db.close();
      }
    },
    ({ capabilities }, expectFailure) => {
      assert.equal(capabilities.taskHistoryPersistence, false);
      assert.equal(capabilities.taskHistoryPersistenceHealth, "write_failed");
      expectFailure("history", "unknown", /^MigrationMismatch$/);
    },
  );

  await restart(
    "invalid Workbench and schedule JSON",
    async () => {
      for (const name of [
        "automatic-workspace-root.store",
        "scheduled-tasks.json",
      ])
        await writeFile(join(dataRoot, "workbench", name), "{");
    },
    (state, expectFailure) => {
      assert.equal(state.automaticWorkspaceRoot.health, "corrupt");
      assert.equal(
        state.capabilities.scheduledTaskPersistenceHealth,
        "corrupt",
      );
      expectFailure("workbench_config", "unknown", /^StoreCorrupt$/);
      expectFailure("schedules", "unknown", /^ScheduledTaskStoreCorrupt$/);
    },
  );

  const models = join(dataRoot, "account", "models.json");
  await restart(
    "newer Models schema",
    async () => {
      const current = JSON.parse(await readFile(models, "utf8"));
      assert.equal(current.schema, 3);
      await writeFile(models, JSON.stringify({ ...current, schema: 4 }));
    },
    (_, expectFailure) => expectFailure("models", "user", /^VersionUnknown$/),
  );

  if (process.platform === "darwin") {
    const workspaceRootStore = join(
      dataRoot,
      "workbench",
      "automatic-workspace-root.store",
    );
    await restart(
      "Workbench configuration read denied",
      async () => {
        await chmod(workspaceRootStore, 0);
        await assert.rejects(readFile(workspaceRootStore), { code: "EACCES" });
      },
      (state, expectFailure) => {
        assert.equal(state.automaticWorkspaceRoot.health, "read_failed");
        expectFailure("workbench_config", "environment", /^AccessDenied$/);
      },
    );

    const registry = join(dataRoot, "mcp", "registry.json");
    await restart(
      "MCP registry read denied",
      async () => {
        // A new profile may have opened MCP without creating its first registry.
        await writeFile(
          registry,
          JSON.stringify({ schema_version: 3, generation: 1, servers: [] }),
        );
        await chmod(registry, 0);
        await assert.rejects(readFile(registry), { code: "EACCES" });
      },
      (_, expectFailure) =>
        expectFailure(
          "mcp_configuration",
          "environment",
          /^(AccessDenied|PermissionDenied)$/,
        ),
    );

    const account = join(dataRoot, "account");
    await restart(
      "Models bootstrap write denied",
      async () => {
        await unlink(models);
        await chmod(account, 0o500);
        await assert.rejects(writeFile(models, "", { flag: "wx" }), {
          code: "EACCES",
        });
      },
      (_, expectFailure) =>
        expectFailure(
          "models",
          "environment",
          /^(AccessDenied|PermissionDenied)$/,
        ),
      () => chmod(account, 0o700),
    );
  }

  await writeFile(
    evidence,
    failures.map((row) => JSON.stringify(row)).join("\n") + "\n",
  );
}
