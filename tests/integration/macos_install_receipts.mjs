import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import {
  chmodSync,
  existsSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { homedir, tmpdir } from "node:os";
import { basename, join } from "node:path";

const child = process.argv[2];
const support = join(homedir(), "Library", "Application Support");
const content = "updated 0.2.7 0.2.8\n";

for (const { mode, replace } of [
  { mode: 0o700, replace: false },
  { mode: 0o500, replace: false },
  { mode: 0o700, replace: true },
]) {
  const data = mkdtempSync(join(tmpdir(), "metawork-receipt-data-"));
  const sdk = mkdtempSync(join(support, "com.metask.receipt-probe-"));
  const receipt = join(sdk, ".native-update-result");
  try {
    writeFileSync(receipt, content, { flag: "wx" });
    chmodSync(sdk, mode);
    for (let launch = 0; launch <= 2; launch++) {
      // Exclusive creation proves the SDK consumed the first receipt.
      if (launch === 2 && replace)
        writeFileSync(receipt, content, { flag: "wx" });
      const run = spawnSync(child, {
        encoding: "utf8",
        env: {
          ...process.env,
          METAWORK_RECEIPT_TEST_BUNDLE: basename(sdk),
          METAWORK_RECEIPT_TEST_DATA: data,
          METAWORK_RECEIPT_TEST_VERSION: launch === 0 ? "0.2.7" : "0.2.8",
          METAWORK_RECEIPT_TEST_KIND: launch === 0 ? "development" : "release",
        },
      });
      assert.ifError(run.error);
      assert.equal(run.status, 0, run.stderr);
      const match = run.stderr.match(/install\/installed=(\d+)/);
      assert.ok(match, run.stderr);
      const count = Number(match[1]);
      const present = existsSync(receipt);
      console.log(
        `mode=${mode.toString(8)} replace=${replace} launch=${launch} pid=${run.pid} install/installed=${count} receipt_present=${present}`,
      );
      assert.equal(present, launch === 0 || mode === 0o500);
      if (present) assert.equal(readFileSync(receipt, "utf8"), content);
      assert.equal(count, launch === 1 || (launch === 2 && replace) ? 1 : 0);
      if (launch === 0)
        assert.equal(existsSync(join(data, "last-install-receipt")), false);
    }
  } finally {
    chmodSync(sdk, 0o700);
    rmSync(sdk, { recursive: true });
    rmSync(data, { recursive: true });
  }
}
