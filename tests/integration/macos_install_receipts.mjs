import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import {
  chmodSync,
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { homedir, tmpdir } from "node:os";
import { basename, join } from "node:path";

const child = process.argv[2];
const support = join(homedir(), "Library", "Application Support");
for (const { mode, replace = false, version = "0.2.8", type = "updated" } of [
  { mode: 0o700 },
  { mode: 0o500 },
  { mode: 0o700, replace: true },
  { mode: 0o700, version: "0.2.9" },
  { mode: 0o700, version: "0.2.9", type: "pending" },
  { mode: 0o700, type: "pending" },
]) {
  const content = `${type} 0.2.7 0.2.8\n`;
  const root = mkdtempSync(join(tmpdir(), "metawork-receipt-"));
  const data = join(root, "data");
  const sdk = mkdtempSync(join(support, "com.metask.receipt-probe-"));
  const receipt = join(sdk, ".native-update-result");
  try {
    mkdirSync(data);
    const contents = join(root, "ReceiptProbe.app", "Contents");
    mkdirSync(join(contents, "MacOS"), { recursive: true });
    const executable = join(contents, "MacOS", "ReceiptProbe");
    copyFileSync(child, executable);
    writeFileSync(receipt, content, { flag: "wx" });
    chmodSync(sdk, mode);
    for (let launch = 0; launch <= 2; launch++) {
      // Exclusive creation proves the SDK consumed the first receipt.
      if (launch === 2 && replace)
        writeFileSync(receipt, content, { flag: "wx" });
      const running = launch === 0 ? "0.2.7" : version;
      // The SDK checks NSBundle's CFBundleVersion before returning a pending receipt.
      writeFileSync(
        join(contents, "Info.plist"),
        `<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>ReceiptProbe</string>
<key>CFBundleIdentifier</key><string>${basename(sdk)}</string>
<key>CFBundleVersion</key><string>${running}</string>
</dict></plist>`,
      );
      const hadReceipt = existsSync(receipt);
      const run = spawnSync(executable, {
        encoding: "utf8",
        env: {
          ...process.env,
          METAWORK_RECEIPT_TEST_BUNDLE: basename(sdk),
          METAWORK_RECEIPT_TEST_DATA: data,
          METAWORK_RECEIPT_TEST_VERSION: running,
          METAWORK_RECEIPT_TEST_KIND: launch === 0 ? "development" : "release",
        },
      });
      assert.ifError(run.error);
      assert.equal(run.status, 0, run.stderr);
      const match = run.stderr.match(/install\/installed=(\d+) mismatch=(\d+)/);
      assert.ok(match, run.stderr);
      const installed = Number(match[1]);
      const mismatch = Number(match[2]);
      const present = existsSync(receipt);
      const firstRead = run.stderr.match(/take_last_update=\[([^\]]+)\]/)?.[1];
      const returnsVersions =
        hadReceipt && (type === "updated" || running === "0.2.8");
      if (launch === 0) assert.equal(firstRead, undefined);
      else assert.equal(firstRead, returnsVersions ? "0.2.7 0.2.8" : "null");
      console.log(
        `mode=${mode.toString(8)} type=${type} running=${running} replace=${replace} launch=${launch} pid=${run.pid} sdk=[${firstRead ?? "not called"}] install/installed=${installed} mismatch=${mismatch} receipt_present=${present}`,
      );
      assert.equal(present, launch === 0 || mode === 0o500);
      if (present) assert.equal(readFileSync(receipt, "utf8"), content);
      const fresh = launch === 1 || (launch === 2 && replace);
      assert.equal(installed, Number(fresh && version === "0.2.8"));
      // The SDK consumes a mismatched pending receipt without returning versions.
      assert.equal(
        mismatch,
        Number(fresh && version !== "0.2.8" && type === "updated"),
      );
      if (launch === 0)
        assert.equal(existsSync(join(data, "last-install-receipt")), false);
    }
  } finally {
    chmodSync(sdk, 0o700);
    rmSync(sdk, { recursive: true });
    rmSync(root, { recursive: true });
  }
}
