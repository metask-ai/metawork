import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { createPrivateKey, sign } from "node:crypto";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { homedir, tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import {
  checkArchive,
  defaultSigningKeyPath,
  downloadArchive,
  ephemeralKey,
  expectedRelease,
  publicKeyFromSeed,
  releaseContext,
  releaseKeyPath,
  requireReleaseArchive,
  sdkHome,
  signRelease,
  signingKeyVariable,
  signFeed,
  testRelease,
  verifyFeed,
} from "./sign-update.mjs";
import { startUpdateFeedServer } from "./test-support/update-feed-server.mjs";
import { placeholderUpdatePublicKeys } from "./update-config.mjs";

const root = fileURLToPath(new URL("../", import.meta.url));
const python = process.platform === "win32" ? "python" : "python3";

// Small archives with the fields `native update sign` reads: a macOS .app
// with its plist and a thin Mach-O header, and a Windows install image with
// its install configuration, launcher and executable.
function writeArchive(
  file,
  target,
  { identity, metadata, config },
  keys = [config.publicKey, ...config.publicKeys],
) {
  const cpu = { "macos-aarch64": "0x0100000c", "macos-x86_64": "0x01000007" };
  const machine = { "windows-x86_64": "0x8664", "windows-aarch64": "0xaa64" };
  execFileSync(python, [
    "-I",
    "-c",
    `
import json, plistlib, struct, sys, zipfile
archive, target, bundle, name, version, kind, keys = sys.argv[1:]
with zipfile.ZipFile(archive, "w") as z:
    if target.startswith("macos-"):
        z.writestr("MetaWork.app/Contents/Info.plist", plistlib.dumps(dict(
            CFBundleIdentifier=bundle, CFBundleVersion=version,
            CFBundleExecutable=name, CFBundlePackageType="APPL")))
        z.writestr("MetaWork.app/Contents/MacOS/" + name, struct.pack("<II", 0xfeedfacf, int(kind, 16)))
        z.writestr("MetaWork.app/Contents/Resources/native-update.keys", keys)
    else:
        z.writestr("native-install.json", json.dumps(dict(
            format=1, bundle_id=bundle, name=name, display_name="MetaWork",
            version=version, executable=name + ".exe",
            update_public_keys=keys)))
        z.writestr("native-launcher.exe", b"MZ")
        header = bytearray(0x200)
        header[0:2] = b"MZ"
        header[0x3c:0x40] = struct.pack("<I", 0x80)
        header[0x80:0x84] = b"PE\\0\\0"
        header[0x84:0x86] = struct.pack("<H", int(kind, 16))
        z.writestr("bin/" + name + ".exe", bytes(header))
`,
    file,
    target,
    identity.bundleId,
    identity.executableName,
    metadata.version,
    cpu[target] ?? machine[target],
    keys.join(","),
  ]);
}

function signedEnvelope(privateKeySeed, release) {
  const der = Buffer.concat([
    Buffer.from("302e020100300506032b657004220420", "hex"),
    readFileSync(privateKeySeed),
  ]);
  const key = createPrivateKey({ key: der, format: "der", type: "pkcs8" });
  const payload = Buffer.from(JSON.stringify(release));
  return Buffer.from(
    JSON.stringify({
      payload: payload.toString("base64"),
      signature: sign(null, payload, key).toString("base64"),
    }),
  );
}

test("every release target's archive passes the SDK signer and the readback", async (t) => {
  const dir = mkdtempSync(path.join(tmpdir(), "metawork-update-check-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const context = releaseContext(root);
  for (const target of [
    "macos-aarch64",
    "macos-x86_64",
    "windows-x86_64",
    "windows-aarch64",
  ]) {
    const archive = path.join(dir, `${target}.zip`);
    writeArchive(archive, target, context);
    await checkArchive(archive, target, context);
  }
});

test("a release feed binds this app, version, target, channel and archive", async (t) => {
  const dir = mkdtempSync(path.join(tmpdir(), "metawork-update-feed-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const real = releaseContext(root);
  const primary = ephemeralKey(mkdtempSync(path.join(dir, "primary-")));
  const backup = ephemeralKey(mkdtempSync(path.join(dir, "backup-")));
  const other = ephemeralKey(mkdtempSync(path.join(dir, "other-")));
  const keys = [primary.publicKey, backup.publicKey];
  const context = {
    ...real,
    config: { ...real.config, publicKey: keys[0], publicKeys: [keys[1]] },
  };
  const target = "windows-x86_64";
  const archive = path.join(dir, "app.zip");
  writeArchive(archive, target, context);

  // The primary key signs; installs trusting either key verify. The backup
  // signs a feed every install trusts as well, which a key change relies on.
  for (const seed of [primary.seed, backup.seed]) {
    const feed = signFeed(archive, target, seed, context, keys);
    await verifyFeed(archive, target, feed, context, keys);
    await verifyFeed(archive, target, feed, context, [
      seed === primary.seed ? keys[0] : keys[1],
    ]);
  }
  const feed = signFeed(archive, target, primary.seed, context, keys);
  const release = JSON.parse(
    Buffer.from(JSON.parse(feed).payload, "base64").toString("utf8"),
  );
  const expected = expectedRelease(target, context);
  assert.equal(release.archive_url, expected.url);
  assert.equal(release.channel, "stable");
  assert.notEqual(release.allow_downgrade, true);

  // A key the app does not trust signs nothing, and verifies nothing.
  assert.throws(
    () => signFeed(archive, target, other.seed, context, keys),
    /private update key does not match|UpdateKeyMismatch/u,
  );
  await assert.rejects(
    verifyFeed(archive, target, feed, context, [other.publicKey]),
    /Invalid update signature/u,
  );
  // The SDK refuses an archive built for another architecture.
  assert.throws(
    () => signFeed(archive, "windows-aarch64", primary.seed, context, keys),
    /architecture|UpdateArchitectureMismatch/u,
  );
  // A changed payload no longer matches its signature.
  const envelope = JSON.parse(feed);
  envelope.payload = Buffer.from(
    JSON.stringify({ ...release, channel: "beta" }),
  ).toString("base64");
  await assert.rejects(
    verifyFeed(
      archive,
      target,
      Buffer.from(JSON.stringify(envelope)),
      context,
      keys,
    ),
    /Invalid update signature/u,
  );
  // Correctly signed releases that are not this publication.
  for (const change of [
    { allow_downgrade: true },
    { archive_url: "https://downloads.metask-ai.com/metawork/other.zip" },
    { version: "0.0.1" },
    { target: "windows-aarch64" },
  ])
    await assert.rejects(
      verifyFeed(
        archive,
        target,
        signedEnvelope(primary.seed, { ...release, ...change }),
        context,
        keys,
      ),
      /expected publication/u,
    );
  // The archive fetched back must be the bytes the feed signed.
  const modified = readFileSync(archive);
  modified[modified.length - 1] ^= 1;
  writeFileSync(archive, modified);
  await assert.rejects(
    verifyFeed(archive, target, feed, context, keys),
    /signed size and SHA-256/u,
  );
});

test("release feeds refuse the placeholder keys before reading anything back", async (t) => {
  const dir = mkdtempSync(path.join(tmpdir(), "metawork-update-refuse-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const real = releaseContext(root);
  // The test's own sample of a manifest that still names the placeholders.
  const context = {
    ...real,
    config: {
      ...real.config,
      publicKey: placeholderUpdatePublicKeys[0],
      publicKeys: [placeholderUpdatePublicKeys[1]],
    },
  };
  let fetched = 0;
  await assert.rejects(
    signRelease({
      version: real.metadata.version,
      keyPath: ephemeralKey(dir).seed,
      output: path.join(dir, "feeds"),
      context,
      fetchArchive: async () => {
        fetched++;
        return Buffer.alloc(0);
      },
    }),
    /A release feed needs the release update keys/u,
  );
  assert.equal(fetched, 0);
  assert.equal(existsSync(path.join(dir, "feeds")), false);
});

test("the signer takes no URL, no channel and no downgrade from its caller", () => {
  const source = readFileSync(
    new URL("./sign-update.mjs", import.meta.url),
    "utf8",
  );
  assert.doesNotMatch(source, /--allow-downgrade/u);
  // Loopback http only for an acceptance feed: the one archive URL that is
  // not the download host's comes from testRelease, which takes only an
  // *-updatetest archive and a loopback address (tested below).
  assert.equal(source.match(/--allow-loopback-http/gu).length, 1);
  assert.match(
    source,
    /const loopback = !release\.url\.startsWith\("https:\/\/"\);/u,
  );
  for (const flag of ["--url", "--channel"])
    assert.match(source, new RegExp(`"${flag}",\\n\\s+release\\.`, "u"));
  const usage = spawnSync(
    process.execPath,
    [
      path.join(root, "scripts/sign-update.mjs"),
      "sign",
      "a.zip",
      "windows-x86_64",
      "--url",
      "https://x",
    ],
    { encoding: "utf8" },
  );
  assert.equal(usage.status, 1);
  assert.match(usage.stderr, /usage:/u);
});

const signer = path.join(root, "scripts/sign-update.mjs");
const runSigner = (args) =>
  spawnSync(process.execPath, [signer, ...args], {
    cwd: root,
    encoding: "utf8",
  });

test("the release step refuses an acceptance build's *-updatetest archive", (t) => {
  const dir = mkdtempSync(path.join(tmpdir(), "metawork-update-test-refuse-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const context = releaseContext(root);
  const archive = path.join(
    dir,
    `metawork-${context.metadata.version}-windows-x64-updatetest.zip`,
  );
  writeArchive(archive, "windows-x86_64", context);
  const key = ephemeralKey(dir);
  const result = runSigner([
    "sign",
    archive,
    "windows-x86_64",
    "--private-key",
    key.seed,
  ]);
  assert.notEqual(result.status, 0);
  assert.match(
    result.stderr,
    /never signs an acceptance build's -updatetest archive/u,
  );
});

test("an acceptance feed signs only *-updatetest archives, at a loopback address, with its test key", async (t) => {
  const dir = mkdtempSync(path.join(tmpdir(), "metawork-update-test-feed-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const context = releaseContext(root);
  const target = "windows-x86_64";
  const next = "9.9.9";
  const nextContext = {
    ...context,
    metadata: { ...context.metadata, version: next },
  };
  const archive = path.join(dir, `metawork-${next}-windows-x64-updatetest.zip`);
  writeArchive(archive, target, nextContext);
  const url = `http://127.0.0.1:8123/metawork-${next}-windows-x64-updatetest.zip`;

  // test-key writes a seed and prints its public key.
  const seed = path.join(dir, "test.key");
  const generated = runSigner(["test-key", seed]);
  assert.equal(generated.status, 0, generated.stderr);
  const publicKey = generated.stdout.trim();
  assert.equal(publicKeyFromSeed(readFileSync(seed)), publicKey);

  const output = path.join(dir, "native-update.json");
  const signed = runSigner([
    "test-feed",
    archive,
    target,
    "--private-key",
    seed,
    "--url",
    url,
    "--version",
    next,
    "--output",
    output,
  ]);
  assert.equal(signed.status, 0, signed.stderr);
  const release = testRelease(archive, target, { url, version: next }, context);
  await verifyFeed(
    archive,
    target,
    readFileSync(output),
    context,
    [publicKey],
    release,
  );
  // A build trusting app.zon's keys, not the test key, rejects it.
  await assert.rejects(
    verifyFeed(
      archive,
      target,
      readFileSync(output),
      context,
      [context.config.publicKey],
      release,
    ),
    /Invalid update signature/u,
  );

  // Not an acceptance archive, or not a loopback address: nothing is signed.
  assert.throws(
    () =>
      testRelease(
        path.join(dir, "metawork-9.9.9-windows-x64.zip"),
        target,
        {
          url,
        },
        context,
      ),
    /signs only -updatetest archives/u,
  );
  for (const elsewhere of [
    "https://downloads.metask-ai.com/metawork/v9.9.9/x.zip",
    "http://downloads.metask-ai.com/x.zip",
    "http://10.0.0.1/x.zip",
  ])
    assert.throws(
      () => testRelease(archive, target, { url: elsewhere }, context),
      /loopback http/u,
    );
});

test("a release feed is signed only for an archive whose app trusts exactly app.zon's keys", (t) => {
  const dir = mkdtempSync(path.join(tmpdir(), "metawork-update-archive-keys-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const real = releaseContext(root);
  const primary = ephemeralKey(mkdtempSync(path.join(dir, "primary-")));
  const backup = ephemeralKey(mkdtempSync(path.join(dir, "backup-")));
  const test_ = ephemeralKey(mkdtempSync(path.join(dir, "test-")));
  const context = {
    ...real,
    config: {
      ...real.config,
      publicKey: primary.publicKey,
      publicKeys: [backup.publicKey],
    },
  };
  for (const target of ["windows-x86_64", "macos-aarch64"]) {
    const os = target.startsWith("windows") ? "windows-x64" : "macos-arm64";
    const releaseName = path.join(
      dir,
      `metawork-${real.metadata.version}-${os}.zip`,
    );
    writeArchive(releaseName, target, context);
    requireReleaseArchive(releaseName, target, context.config);
    // An acceptance build renamed to the release name still trusts its test
    // key: the check reads the archive, not its name.
    for (const keys of [
      [test_.publicKey],
      [backup.publicKey, primary.publicKey],
      [primary.publicKey],
      [primary.publicKey, backup.publicKey, test_.publicKey],
    ]) {
      writeArchive(releaseName, target, context, keys);
      assert.throws(
        () => requireReleaseArchive(releaseName, target, context.config),
        /does not trust exactly app\.zon's update keys/u,
        `${target} ${keys.length}`,
      );
    }
  }
});

test("the release step refuses a renamed acceptance build", (t) => {
  const dir = mkdtempSync(path.join(tmpdir(), "metawork-update-renamed-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const context = releaseContext(root);
  const archive = path.join(
    dir,
    `metawork-${context.metadata.version}-windows-x64.zip`,
  );
  const testKey = ephemeralKey(dir);
  writeArchive(archive, "windows-x86_64", context, [testKey.publicKey]);
  for (const command of [
    ["sign", archive, "windows-x86_64", "--private-key", testKey.seed],
    ["verify", archive, "windows-x86_64", path.join(dir, "feed.json")],
  ]) {
    const result = runSigner(command);
    assert.notEqual(result.status, 0);
    assert.match(
      result.stderr,
      /does not trust exactly app\.zon's update keys/u,
    );
  }
});

test("the release key's default place is the Native SDK's user folder for this app id, outside the repository and ~/.metawork", () => {
  // The home folder as the SDK's tools find it.
  assert.equal(sdkHome({ HOME: "h", USERPROFILE: "u" }), "h");
  assert.equal(sdkHome({ USERPROFILE: "u" }), "u");
  assert.equal(sdkHome({}), homedir());
  const home = sdkHome();
  const { identity } = releaseContext(root);
  const key = defaultSigningKeyPath(home, identity.bundleId);
  const inside = (candidate, folder) => {
    const relative = path.relative(
      path.resolve(folder),
      path.resolve(candidate),
    );
    return !relative.startsWith("..") && !path.isAbsolute(relative);
  };
  assert.equal(
    key,
    path.join(
      home,
      ".native",
      "update-keys",
      "com.metask.metawork",
      "update-A.key",
    ),
  );
  assert.ok(inside(key, home), key);
  // Not in this checkout or any worktree under it, not where the app's
  // Agent reads global instructions, and not in the SDK's toolchain cache.
  assert.ok(!inside(key, root), key);
  assert.ok(!inside(key, path.join(home, ".metawork")), key);
  assert.ok(!inside(key, path.join(home, ".native", "toolchains")), key);
});

test("the release key's path comes from --private-key, the environment or the home folder, and errors never name a given path", (t) => {
  assert.equal(signingKeyVariable, "METAWORK_UPDATE_SIGNING_KEY");
  const dir = mkdtempSync(path.join(tmpdir(), "metawork-update-key-path-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const home = path.join(dir, "home");
  const bundleId = releaseContext(root).identity.bundleId;
  const fallback = defaultSigningKeyPath(home, bundleId);
  const lookup = (option, environment, present) =>
    releaseKeyPath(option, environment, {
      home,
      bundleId,
      exists: (candidate) => present && candidate === fallback,
    });
  const a = path.join(dir, "a.key");
  const b = path.join(dir, "b.key");
  assert.equal(lookup(a, { [signingKeyVariable]: b }, true), a);
  assert.equal(lookup(undefined, { [signingKeyVariable]: b }, true), b);
  assert.equal(lookup(undefined, {}, true), fallback);
  assert.throws(
    () => lookup(undefined, {}, false),
    (error) =>
      error.message.includes(fallback) &&
      error.message.includes("--private-key") &&
      error.message.includes(signingKeyVariable),
  );
  // Wherever it is named, a key inside the repository is refused.
  for (const named of [
    [path.join(root, "update-A.key"), {}],
    [undefined, { [signingKeyVariable]: path.join(root, ".claude", "a.key") }],
  ])
    assert.throws(
      () => lookup(named[0], named[1], false),
      /must not be inside the repository/u,
    );

  const context = releaseContext(root);
  const archive = path.join(
    dir,
    `metawork-${context.metadata.version}-windows-x64.zip`,
  );
  writeArchive(archive, "windows-x86_64", context);
  // The children's home is a folder of this test's own, so a release key
  // in the real home folder of a release machine is never used here.
  const environment = {
    ...process.env,
    HOME: home,
    USERPROFILE: home,
  };
  delete environment[signingKeyVariable];
  const run = (env) =>
    spawnSync(process.execPath, [signer, "sign", archive, "windows-x86_64"], {
      cwd: root,
      encoding: "utf8",
      env,
    });
  // Nothing given and nothing at the default place: a clear error that
  // names the default place, before anything is signed.
  const missing = run(environment);
  assert.equal(missing.status, 1);
  assert.ok(missing.stderr.includes(fallback), missing.stderr);
  assert.match(missing.stderr, /set METAWORK_UPDATE_SIGNING_KEY/u);
  // From the environment: a key app.zon does not trust gets as far as the
  // SDK signer, whose refusal does not repeat the key's path.
  const seed = path.join(dir, "secret-folder", "not-the-release.key");
  mkdirSync(path.dirname(seed));
  writeFileSync(seed, readFileSync(ephemeralKey(dir).seed));
  const wrong = run({ ...environment, [signingKeyVariable]: seed });
  assert.equal(wrong.status, 1);
  assert.match(wrong.stderr, /UpdateKeyMismatch|does not match/u);
  assert.doesNotMatch(wrong.stderr, /secret-folder|not-the-release/u);
  assert.equal(wrong.stdout, "");
  // A key file that is not there: the signer's error loses the path too.
  const absent = path.join(dir, "secret-folder", "absent.key");
  assert.throws(
    () =>
      signFeed(archive, "windows-x86_64", absent, context, [
        context.config.publicKey,
        ...context.config.publicKeys,
      ]),
    (error) => !/secret-folder|absent\.key/u.test(error.message),
  );
});

/**
 * The four release archives of `context`, served by the loopback feed
 * server as the download host would serve them, and a fetch that maps
 * each fixed download URL to it and records what was asked for.
 */
async function releaseArchives(t, dir, context, keysFor = () => undefined) {
  const served = path.join(dir, "served");
  mkdirSync(served);
  for (const target of Object.keys(updateTargetNames)) {
    const name = `metawork-${context.metadata.version}-${updateTargetNames[target]}.zip`;
    writeArchive(path.join(served, name), target, context, keysFor(target));
  }
  const server = await startUpdateFeedServer({ directory: served, port: 0 });
  t.after(() => server.close());
  const requested = [];
  const fetchArchive = async (url) => {
    requested.push(url);
    const prefix = `https://downloads.metask-ai.com/metawork/v${context.metadata.version}/`;
    assert.ok(url.startsWith(prefix), url);
    const response = await fetch(
      `http://127.0.0.1:${server.port}/archive/${url.slice(prefix.length)}`,
    );
    if (response.status !== 200)
      throw new Error(`The download host answered ${response.status}`);
    return Buffer.from(await response.arrayBuffer());
  };
  return { served, requested, fetchArchive };
}

const updateTargetNames = {
  "macos-aarch64": "macos-arm64",
  "macos-x86_64": "macos-x64",
  "windows-x86_64": "windows-x64",
  "windows-aarch64": "windows-arm64",
};

function releaseKeys(dir) {
  const primary = ephemeralKey(mkdtempSync(path.join(dir, "primary-")));
  const backup = ephemeralKey(mkdtempSync(path.join(dir, "backup-")));
  const real = releaseContext(root);
  return {
    primary,
    context: {
      ...real,
      config: {
        ...real.config,
        publicKey: primary.publicKey,
        publicKeys: [backup.publicKey],
      },
    },
  };
}

test("release reads back all four archives from their fixed addresses and signs their feeds in one go", async (t) => {
  const dir = mkdtempSync(path.join(tmpdir(), "metawork-update-release-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const { primary, context } = releaseKeys(dir);
  const { served, requested, fetchArchive } = await releaseArchives(
    t,
    dir,
    context,
  );
  const output = path.join(dir, "out", "feeds");
  const feeds = await signRelease({
    version: context.metadata.version,
    keyPath: releaseKeyPath(undefined, { [signingKeyVariable]: primary.seed }),
    output,
    context,
    fetchArchive,
  });
  assert.deepEqual(
    requested,
    Object.keys(updateTargetNames).map(
      (target) => expectedRelease(target, context).url,
    ),
  );
  assert.deepEqual(
    feeds.map((file) => file.split(path.sep).join("/")),
    Object.keys(updateTargetNames).map(
      (target) => `updates/stable/${target}/native-update.json`,
    ),
  );
  for (const target of Object.keys(updateTargetNames))
    await verifyFeed(
      path.join(
        served,
        `metawork-${context.metadata.version}-${updateTargetNames[target]}.zip`,
      ),
      target,
      readFileSync(
        path.join(output, "updates", "stable", target, "native-update.json"),
      ),
      context,
      [context.config.publicKey, ...context.config.publicKeys],
    );
  // Nothing but the feed folder is left beside it.
  assert.deepEqual(readdirSync(path.join(dir, "out")), ["feeds"]);
});

test("release leaves no feed behind when any archive fails, and refuses another version or an existing folder", async (t) => {
  const dir = mkdtempSync(path.join(tmpdir(), "metawork-update-release-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const { primary, context } = releaseKeys(dir);
  const testKey = ephemeralKey(mkdtempSync(path.join(dir, "test-")));
  // The third archive is an acceptance build under the release name.
  const { fetchArchive } = await releaseArchives(t, dir, context, (target) =>
    target === "windows-x86_64" ? [testKey.publicKey] : undefined,
  );
  const out = path.join(dir, "out");
  const attempt = (overrides) =>
    signRelease({
      version: context.metadata.version,
      keyPath: primary.seed,
      output: path.join(out, "feeds"),
      context,
      fetchArchive,
      ...overrides,
    });
  await assert.rejects(
    attempt({}),
    /windows-x64\.zip: The archive's app does not trust exactly app\.zon's update keys/u,
  );
  assert.deepEqual(existsSync(out) ? readdirSync(out) : [], []);

  // An archive the download host does not have.
  await assert.rejects(
    attempt({
      fetchArchive: async (url) => {
        if (url.endsWith("-macos-x64.zip"))
          throw new Error("The download host answered 404");
        return fetchArchive(url);
      },
    }),
    /answered 404/u,
  );
  assert.deepEqual(existsSync(out) ? readdirSync(out) : [], []);

  let fetched = 0;
  const counting = async () => {
    fetched++;
    return Buffer.alloc(0);
  };
  await assert.rejects(
    attempt({ version: "9.9.9", fetchArchive: counting }),
    /app\.zon declares .*sign 9\.9\.9's feeds from its tag/u,
  );
  mkdirSync(path.join(out, "feeds"), { recursive: true });
  await assert.rejects(
    attempt({ fetchArchive: counting }),
    /exists; release feeds go to a new folder/u,
  );
  assert.equal(fetched, 0);

  // The download is only ever the download host's.
  for (const url of [
    "http://127.0.0.1:1/metawork/v1.0.0/a.zip",
    "https://downloads.metask-ai.com/other/a.zip",
    "https://downloads.metask-ai.com.evil/metawork/v1.0.0/a.zip",
  ])
    await assert.rejects(downloadArchive(url), /download host only/u);
});
