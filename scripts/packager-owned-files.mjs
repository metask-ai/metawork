import { lstatSync, readFileSync, readdirSync } from "node:fs";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

// Transition T2 (docs/transition-compatibility.md, 正式版身份的安装包退役
// 0.3.x 安装): scripts/ci/windows-identity-retire.ps1 builds the other
// identity's installer from the image the packaging step staged. That image is
// the Native SDK packager's output, so it already holds what the packager
// copies from app.zon, and the packager copies those only where nothing is (to
// catch two entries naming one place). This lists them, as the packager
// reads app.zon, so the scenario can hand it the image without them. Remove
// with T2.

const repositoryRoot = fileURLToPath(new URL("..", import.meta.url));

// The fields the Native SDK reads for each entry (raw_manifest.zig).
const listFields = {
  external_bin: new Set(["platforms", "path", "name", "entitlements"]),
  resources: new Set(["platforms", "path", "target"]),
};

/** The text between the braces that open at `open`, which must be `{`. */
function braced(source, open, what) {
  let depth = 0;
  for (let index = open; index < source.length; index += 1) {
    const char = source[index];
    if (char === '"') {
      const end = source.indexOf('"', index + 1);
      if (end < 0) throw new Error(`app.zon ${what}: unterminated string`);
      index = end;
    } else if (char === "{") depth += 1;
    else if (char === "}") {
      depth -= 1;
      if (depth === 0) return source.slice(open + 1, index);
    }
  }
  throw new Error(`app.zon ${what}: unbalanced braces`);
}

function stringValue(text, what) {
  const match = /^"([^"\\]*)"$/u.exec(text.trim());
  if (!match) throw new Error(`app.zon ${what}: expected a plain string`);
  return match[1];
}

/** One `.{ .field = value, ... }` entry of `key`. */
function parseEntry(body, key) {
  const entry = {};
  let rest = body.trim();
  while (rest) {
    const field = /^\.([a-z_]+)\s*=\s*/u.exec(rest);
    if (!field || !listFields[key].has(field[1]) || field[1] in entry)
      throw new Error(`app.zon .${key}: unexpected entry ${body.trim()}`);
    rest = rest.slice(field[0].length);
    let value;
    if (rest.startsWith(".{")) {
      const inner = braced(rest, 1, `.${key}`);
      rest = rest.slice(inner.length + 3);
      if (field[1] !== "platforms")
        throw new Error(`app.zon .${key}: .${field[1]} is not a list`);
      value = inner
        .split(",")
        .map((item) => item.trim())
        .filter(Boolean)
        .map((item) => stringValue(item, `.${key}.platforms`));
    } else {
      const string = /^"[^"]*"/u.exec(rest);
      if (!string) throw new Error(`app.zon .${key}: unexpected entry ${body}`);
      rest = rest.slice(string[0].length);
      if (field[1] === "platforms")
        throw new Error(`app.zon .${key}: .platforms is not a list`);
      value = stringValue(string[0], `.${key}.${field[1]}`);
    }
    entry[field[1]] = value;
    rest = rest.trim();
    if (rest.startsWith(",")) rest = rest.slice(1).trim();
    else if (rest) throw new Error(`app.zon .${key}: unexpected entry ${body}`);
  }
  if (!entry.path || (key === "resources" && !entry.target))
    throw new Error(`app.zon .${key}: an entry lacks its path or target`);
  return entry;
}

/** The entries of app.zon's top-level `.external_bin` or `.resources` list. */
export function manifestEntries(manifest, key) {
  const head = new RegExp(`^ {4}\\.${key} = \\.\\{`, "mu").exec(manifest);
  if (!head) return [];
  const list = braced(manifest, head.index + head[0].length - 1, `.${key}`);
  const entries = [];
  let rest = list.trim();
  while (rest) {
    if (!rest.startsWith(".{"))
      throw new Error(`app.zon .${key}: unexpected item ${rest}`);
    const body = braced(rest, 1, `.${key}`);
    entries.push(parseEntry(body, key));
    rest = rest.slice(body.length + 3).trim();
    if (rest.startsWith(",")) rest = rest.slice(1).trim();
  }
  return entries;
}

/**
 * Whether an entry's `platforms` select the target, as the packager decides
 * (manifest.zig PackageFileTarget.matches): no list selects every target; a
 * selector it cannot read is skipped.
 */
export function selectsTarget(platforms, { platform, arch }) {
  if (platforms === undefined) return true;
  return platforms.some((value) => {
    const [selected, selectedArch, extra] = value.split("-");
    if (extra !== undefined) return false;
    if (selectedArch !== undefined && selected === "macos") return false;
    if (
      selectedArch !== undefined &&
      !["x86_64", "aarch64"].includes(selectedArch)
    )
      return false;
    return (
      selected === platform &&
      (selectedArch === undefined || selectedArch === arch)
    );
  });
}

function filesUnder(directory, prefix) {
  const found = [];
  for (const name of readdirSync(directory).sort()) {
    const child = path.join(directory, name);
    const stat = lstatSync(child);
    if (stat.isDirectory())
      found.push(...filesUnder(child, `${prefix}/${name}`));
    else if (stat.isFile()) found.push(`${prefix}/${name}`);
    else throw new Error(`Packaged resource entry is not a file: ${child}`);
  }
  return found;
}

/**
 * The files, relative to a Windows package image, that the Native SDK
 * packager copies from app.zon for `target`: each selected `external_bin`
 * into bin/ under its name, each selected resource into resources/ under its
 * target, a directory resource file by file.
 */
export function packagerOwnedFiles(
  manifest,
  target,
  { root = repositoryRoot } = {},
) {
  if (target.platform !== "windows")
    throw new Error("Only the Windows package layout is listed");
  const files = [];
  for (const entry of manifestEntries(manifest, "external_bin"))
    if (selectsTarget(entry.platforms, target))
      files.push(`bin/${entry.name ?? path.posix.basename(entry.path)}`);
  for (const entry of manifestEntries(manifest, "resources")) {
    if (!selectsTarget(entry.platforms, target)) continue;
    const source = path.join(root, entry.path);
    const stat = lstatSync(source);
    if (stat.isDirectory())
      files.push(...filesUnder(source, `resources/${entry.target}`));
    else if (stat.isFile()) files.push(`resources/${entry.target}`);
    else throw new Error(`Packaged resource is not a file: ${entry.path}`);
  }
  return files;
}

export function parseTarget(value) {
  const match = /^(windows)-(x86_64|aarch64)$/u.exec(value ?? "");
  if (!match)
    throw new Error("usage: packager-owned-files.mjs windows-<x86_64|aarch64>");
  return { platform: match[1], arch: match[2] };
}

if (
  process.argv[1] &&
  pathToFileURL(path.resolve(process.argv[1])).href === import.meta.url
) {
  const target = parseTarget(process.argv[2]);
  const manifest = readFileSync(path.join(repositoryRoot, "app.zon"), "utf8");
  for (const file of packagerOwnedFiles(manifest, target)) console.log(file);
}
