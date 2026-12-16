import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";
import test from "node:test";

// A release build checks for updates as it starts. Every CI script that
// starts an installed MetaWork points that check at a loopback port first
// (docs/release.md, "与生产 feed 隔离"), so no CI run reaches the
// production feed or leaves the CDN caching an answer at its address.

const feedOverride =
  /^\$env:NATIVE_SDK_UPDATES_FEED_URL = 'http:\/\/127\.0\.0\.1:\d+\/\{channel\}\/\{target\}\/native-update\.json'$/mu;
const launch = /Start-Process\b[^\n]*metawork\.exe/u;

/** Why `source` could reach the production feed, or [] when it cannot. */
function feedIsolationViolations(source) {
  const started = source.search(launch);
  if (started < 0) return [];
  const isolated = source.search(feedOverride);
  if (isolated < 0) return ["starts MetaWork without the loopback feed"];
  return isolated < started
    ? []
    : ["starts MetaWork before it sets the loopback feed"];
}

const scripts = readdirSync("scripts/ci")
  .filter((name) => name.endsWith(".ps1"))
  .map((name) => [name, readFileSync(`scripts/ci/${name}`, "utf8")]);

test("every CI script that starts MetaWork sets the loopback feed first", () => {
  const launching = scripts.filter(([, source]) => launch.test(source));
  assert.deepEqual(launching.map(([name]) => name).sort(), [
    "windows-identity-retire.ps1",
    "windows-migration.ps1",
    "windows-update-acceptance.ps1",
  ]);
  for (const [name, source] of launching)
    assert.deepEqual(feedIsolationViolations(source), [], name);
});

test("the identity retirement run blocks the download site and requires the loopback failure in its log", () => {
  const retire = readFileSync("scripts/ci/windows-identity-retire.ps1", "utf8");
  const blocked = /^\$blockedHosts = @\(([^)]*)\)$/mu.exec(retire);
  assert.ok(blocked);
  assert.ok(blocked[1].includes("'downloads.metask-ai.com'"));
  assert.match(retire, /"event":"update\\\.state"/u);
  assert.match(
    retire,
    /Check \(@\(\$updateStates \| Where-Object \{ \$_\.state -eq 'error' -and \$_\.error -eq 'network' \}\)\.Count -gt 0\)/u,
  );
});

test("the check bites: a missing or late loopback feed is a violation", () => {
  const set =
    "$env:NATIVE_SDK_UPDATES_FEED_URL = 'http://127.0.0.1:9/{channel}/{target}/native-update.json'";
  const start = 'Start-Process -FilePath "$newRoot\\metawork.exe" | Out-Null';
  assert.deepEqual(feedIsolationViolations(`${set}\n${start}\n`), []);
  assert.deepEqual(feedIsolationViolations(`${start}\n`), [
    "starts MetaWork without the loopback feed",
  ]);
  assert.deepEqual(feedIsolationViolations(`${start}\n${set}\n`), [
    "starts MetaWork before it sets the loopback feed",
  ]);
  assert.deepEqual(
    feedIsolationViolations(
      `${set.replace("http://127.0.0.1:9", "https://downloads.metask-ai.com/metawork/updates")}\n${start}\n`,
    ),
    ["starts MetaWork without the loopback feed"],
  );
  assert.deepEqual(feedIsolationViolations("Write-Host 'no launch'\n"), []);
});
