import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

// The wheel installer runs inside the private interpreter during component
// assembly. Its path and member checks are plain Python, exercised here with
// the system interpreter.
const root = fileURLToPath(new URL("..", import.meta.url));
const installer = path.join(root, "src/app/office_wheels.py");
const python = process.platform === "win32" ? "python" : "python3";

const makeWheel = `
import stat, sys, zipfile
wheel, kind = sys.argv[1:]
with zipfile.ZipFile(wheel, "w") as archive:
    if kind == "link":
        info = zipfile.ZipInfo("pkg/link.py")
        info.external_attr = (stat.S_IFLNK | 0o777) << 16
        archive.writestr(info, "../../outside.py")
    elif kind == "valid":
        archive.writestr("pkg/__init__.py", "VALUE = 1\\n")
        archive.writestr("pkg-1.0.data/scripts/tool", "#!/bin/sh\\n")
    else:
        archive.writestr(kind, "escaped = True\\n")
`;

function assemble(t, kind) {
  const dir = mkdtempSync(path.join(tmpdir(), "office-wheels-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const wheel = path.join(dir, "example-1.0-py3-none-any.whl");
  const made = spawnSync(python, ["-I", "-B", "-c", makeWheel, wheel, kind], {
    encoding: "utf8",
  });
  assert.equal(made.status, 0, made.stderr);
  const payload = path.join(dir, "payload");
  const result = spawnSync(
    python,
    ["-I", "-B", "-S", installer, payload, "site", "4096", wheel],
    { encoding: "utf8" },
  );
  return { dir, payload, result };
}

for (const [kind, label] of [
  ["../escape.py", "a parent segment"],
  ["/absolute.py", "an absolute path"],
  ["C:/drive.py", "a drive path"],
  ["link", "a link"],
]) {
  test(`wheel assembly rejects ${label} as an invalid archive`, (t) => {
    const { dir, payload, result } = assemble(t, kind);
    assert.equal(result.status, 10, result.stderr);
    assert.match(result.stderr, /invalid archive/);
    assert.equal(existsSync(path.join(dir, "escape.py")), false);
    assert.equal(existsSync(path.join(dir, "outside.py")), false);
    assert.equal(existsSync(path.join(payload, "inventory.json")), false);
  });
}

test("wheel assembly installs regular members and skips scripts", (t) => {
  const { payload, result } = assemble(t, "valid");
  assert.equal(result.status, 0, result.stderr);
  assert.equal(
    readFileSync(path.join(payload, "site/pkg/__init__.py"), "utf8"),
    "VALUE = 1\n",
  );
  const inventory = JSON.parse(
    readFileSync(path.join(payload, "inventory.json"), "utf8"),
  );
  assert.deepEqual(Object.keys(inventory), ["site/pkg/__init__.py"]);
});
