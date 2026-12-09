import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import path from "node:path";
import sdk from "@zogien/agent-sdk";

// The provider advances one step per request. Switching in the child's first
// request puts the change after child creation and before its tool decision.
export async function verifyPermissionScopes({
  workspace,
  baseUrl,
  toolSse,
  finalSse,
  useResponses,
}) {
  const runtime = new sdk.Runtime({
    tools: ["Write", "Task"],
    settings: { stateDir: path.join(workspace, "probe-state") },
  });
  const options = {
    workspace,
    workspaceHome: workspace,
    baseUrl,
    apiKey: "probe",
    permissionMode: "default",
  };
  const write = (label) => ({
    tool: "Write",
    arguments: { file_path: path.join(workspace, label), content: label },
  });
  async function run(session, label, steps) {
    let index = 0;
    useResponses((payload) => {
      assert.ok(
        index < steps.length,
        `unexpected provider request for ${label}`,
      );
      const effect = steps[index++](payload);
      return effect ? toolSse(label, index, effect) : finalSse(label);
    });
    const result = await session.run(label, { maxTurns: 8 });
    assert.equal(result.stopReason, "end_turn", label);
    assert.equal(index, steps.length, label);
  }
  try {
    for (const answer of ["explicitAllow", "denyTool"]) {
      let calls = 0;
      const session = runtime.session("permission-probe", {
        ...options,
        allow: answer === "explicitAllow" ? ["Write"] : [],
        onUiRequest(request) {
          calls++;
          assert.equal(request.data.tool.name, "Write");
          return request.denyTool();
        },
      });
      try {
        await run(session, answer, [
          () => write(answer + "-first"),
          () => {
            session.setPermissionMode("accept_edits");
            return write(answer + "-second");
          },
          () => {
            session.setPermissionMode("default");
            return write(answer + "-third");
          },
          () => null,
        ]);
        assert.equal(calls, answer === "explicitAllow" ? 0 : 1);
        for (const suffix of ["first", "second", "third"])
          assert.equal(
            existsSync(path.join(workspace, answer + "-" + suffix)),
            answer === "explicitAllow",
          );
        console.log(
          `whole-tool ${answer}: 3 decisions, ${calls} callbacks, 2 mode changes`,
        );
      } finally {
        session.close();
      }
    }
    for (const answer of ["allowSession", "denySession"]) {
      const snapshot = path.join(workspace, answer + "-checkpoint");
      let asked = 0;
      const original = runtime.session("permission-probe", {
        ...options,
        onUiRequest(request) {
          asked++;
          return request[answer]();
        },
      });
      try {
        await run(original, answer, [() => write(answer), () => null]);
        assert.equal(asked, 1);
        await original.exportCheckpoint(snapshot);
      } finally {
        original.close();
      }
      const restored = await runtime.restoreSession(snapshot, {
        ...options,
        permissionMode: "accept_edits",
      });
      try {
        const report = restored.restoreReport;
        assert.equal(report.health, "degraded");
        assert.equal(Number(report.permission.restored_rules), 0);
        assert.equal(Number(report.permission.invalidated_rules), 1);
        assert.equal(restored.describe().last_run_id, 1n);
        console.log(
          `changed-fingerprint restore ${answer}: 0 restored, 1 invalidated`,
        );
      } finally {
        restored.close();
      }
      let askedAfterRefresh = 0;
      const candidate = await runtime.restoreSession(snapshot, {
        ...options,
        onUiRequest(request) {
          askedAfterRefresh++;
          assert.equal(request.data.tool.name, "Write");
          return request.denyOnce();
        },
      });
      try {
        assert.equal(
          Number(candidate.restoreReport.permission.restored_rules),
          1,
        );
        const before = candidate.describe();
        candidate.updatePermissionRules({});
        const after = candidate.describe();
        assert.equal(before.permission_mode, "default");
        assert.equal(after.permission_mode, before.permission_mode);
        assert.ok(after.policy_generation > before.policy_generation);
        await run(candidate, answer + "-refreshed", [
          () => write(answer),
          () => null,
        ]);
        assert.equal(askedAfterRefresh, 1);
        console.log(
          `matching-fingerprint restore ${answer}: 1 restored, rule refresh required a new decision`,
        );
      } finally {
        candidate.close();
      }
    }
    const marker = "SCOPED_CHILD_INPUT";
    const skillRoot = path.join(workspace, ".agents", "skills", "probe-fork");
    await mkdir(skillRoot, { recursive: true });
    await writeFile(
      path.join(skillRoot, "SKILL.md"),
      [
        "---",
        "name: Probe fork",
        "description: Check child permissions",
        "context: fork",
        "---",
        marker,
      ].join("\n"),
    );
    const catalog = runtime.resolveWorkspaceSkillCatalog({
      workspace,
      workspaceHome: workspace,
      workspaceEpoch: "scopes",
    });
    try {
      const skill = catalog.skills.find(
        (item) => item.invocation_name === "probe-fork",
      );
      assert.ok(skill);
      for (const tool of ["Task", "Skill"]) {
        const session = runtime.session("permission-probe", {
          ...options,
          permissionMode: "accept_edits",
          skillCatalog: catalog,
          skillPolicy: [skill.skill_id],
          onUiRequest: (request) =>
            request.data.tool.name === "Write"
              ? request.denyOnce()
              : request.allowOnce(),
        });
        try {
          await run(session, tool, [
            () => ({
              tool,
              arguments:
                tool === "Task"
                  ? { description: "probe", prompt: marker }
                  : { name: skill.invocation_name },
            }),
            (payload) => {
              assert.ok(
                JSON.stringify(payload.messages).includes(marker),
                "child must have started",
              );
              assert.ok(payload.tools.some((item) => item.name === "Write"));
              session.setPermissionMode("default");
              return write(tool + "-child");
            },
            () => null,
            () => write(tool + "-parent"),
            () => null,
          ]);
          assert.equal(
            existsSync(path.join(workspace, tool + "-parent")),
            false,
          );
          assert.equal(
            await readFile(path.join(workspace, tool + "-child"), "utf8"),
            tool + "-child",
          );
          console.log(
            `${tool}: child kept its initial mode, parent used the new mode`,
          );
        } finally {
          session.close();
        }
      }
    } finally {
      runtime.releaseCatalog(catalog);
    }
  } finally {
    runtime.close();
  }
}
