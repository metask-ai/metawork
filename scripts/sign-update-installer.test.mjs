import assert from "node:assert/strict";
import test from "node:test";
import { installerEntry } from "./sign-update-installer.mjs";

const seed = Buffer.alloc(32, 3);
const publicKey = Buffer.from(
  "7UkoxijRwsbq6QM4kFmVYSlZJzpcY/k2NsFGFKyHN9E=",
  "base64",
);

test("the installer entry carries the size and the signature the Host verifies", () => {
  assert.deepEqual(
    installerEntry({
      installer: Buffer.from("installer"),
      url: "https://downloads.metask-ai.com/metawork/x64.exe",
      seed,
      publicKey,
    }),
    {
      url: "https://downloads.metask-ai.com/metawork/x64.exe",
      size: 9,
      signature:
        "Y3FVZ+LHNPKsXhigzTSsUoY6riDTj/7QegE0xH818xiukjONZ3Bj4IBJ5pT9+m9KQs+pz7ODnO6wQkWDbBxADg==",
    },
  );
});

test("a signing key that does not match the shipped public key is refused", () => {
  assert.throws(
    () =>
      installerEntry({
        installer: Buffer.from("installer"),
        url: "https://downloads.metask-ai.com/metawork/x64.exe",
        seed: Buffer.alloc(32, 4),
        publicKey,
      }),
    /does not match/,
  );
  assert.throws(
    () =>
      installerEntry({
        installer: Buffer.from("installer"),
        url: "https://downloads.metask-ai.com/metawork/x64.exe",
        seed: Buffer.alloc(64, 3),
        publicKey,
      }),
    /32-byte/,
  );
});
