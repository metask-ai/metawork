import assert from "node:assert/strict";
import path from "node:path";
import { mock } from "node:test";
import {
  buildWindowsInstaller,
  parseWindowsPackageArguments,
} from "../package-windows.mjs";

const root = process.cwd();
for (const [argv, skipSigning] of [
  [[], true],
  [["--signing", "none"], true],
  [["--signing", "required"], false],
]) {
  const run = mock.fn((_node, args, { cwd }) => {
    assert.equal(cwd, root);
    assert.equal(
      args[args.indexOf("--manifest") + 1],
      path.join(root, "app.zon"),
    );
    assert.equal(args.includes("--no-sign"), skipSigning);
    // The installer and the update archive come from the same signed image.
    assert.ok(args.includes("--installer"));
    assert.ok(args.includes("--update-archive"));
  });
  await buildWindowsInstaller(
    root,
    {
      signing: parseWindowsPackageArguments(argv).signing,
      runtimeStagePath: path.join(root, "stage"),
      releaseExecutablePath: path.join(root, "bin", "metawork.exe"),
    },
    run,
  );
  assert.equal(run.mock.callCount(), 1);
}
