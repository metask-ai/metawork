import { execFileSync } from "node:child_process";
import test from "node:test";

test(
  "observe the published installer on the disposable Windows runner",
  {
    skip:
      process.platform !== "win32" ||
      process.env.GITHUB_ACTIONS !== "true" ||
      process.env.RUNNER_ENVIRONMENT !== "github-hosted" ||
      process.env.GITHUB_HEAD_REF !== "feat/windows-inno-runner",
  },
  () => {
    execFileSync(
      "pwsh",
      ["-NoProfile", "-File", "scripts/probes/windows-inno.ps1"],
      {
        stdio: "inherit",
        timeout: 240_000,
      },
    );
  },
);
