import assert from "node:assert/strict";
import { agentCoreLocation } from "./agentcore-package.mjs";
import { fileURLToPath } from "node:url";
import { existsSync, readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

const root = new URL("../", import.meta.url);
const read = (path) => readFileSync(new URL(path, root), "utf8");
import { enUS } from "../frontend/src/i18n/messages/en-US.ts";
import { zhCN } from "../frontend/src/i18n/messages/zh-CN.ts";

// A worker may publish into a Run or Compact while Product reads it. Do not
// copy a live durable record, even when this particular reader uses plain
// fields; an address of a local copy is also suspect at a terminal reader.
const terminalReaders =
  "runPhase|terminalPayload|productTerminalPayload|productTerminalFacts|runProjectionFacts|currentActivity|turnTakenIn|compactTerminalPayload|compactProjectionFacts|activeCompactPhase";

function closingDelimiter(source, opening, open = "{", close = "}") {
  let depth = 0;
  for (let at = opening; at < source.length; at++) {
    // Zig multiline string lines start with \\. Their braces are text.
    if (
      source.startsWith("\\\\", at) &&
      /^[ \t]*$/.test(source.slice(source.lastIndexOf("\n", at - 1) + 1, at))
    ) {
      at = source.indexOf("\n", at);
      if (at < 0) return source.length;
      continue;
    }
    if (source.startsWith("//", at)) {
      at = source.indexOf("\n", at);
      if (at < 0) return source.length;
      continue;
    }
    if (source.startsWith("/*", at)) {
      let comments = 1;
      at += 2;
      while (comments && at < source.length) {
        if (source.startsWith("/*", at)) {
          comments++;
          at += 2;
        } else if (source.startsWith("*/", at)) {
          comments--;
          at += 2;
        } else at++;
      }
      at--;
      continue;
    }
    if (source[at] === '"' || source[at] === "'") {
      const quote = source[at];
      for (at++; at < source.length && source[at] !== quote; at++)
        if (source[at] === "\\") at++;
      continue;
    }
    if (source[at] === open && ++depth) continue;
    if (source[at] === close && --depth === 0) return at + 1;
  }
  throw new Error("unclosed Zig block in source guard");
}

function withoutZigTests(source) {
  const testStart = /^[ \t]*test(?:[ \t]+"(?:\\.|[^"\n])*")?[ \t]*\{/gm;
  const masked = source.split("");
  for (const match of source.matchAll(testStart)) {
    const end = closingDelimiter(source, source.indexOf("{", match.index));
    for (let at = match.index; at < end; at++)
      if (masked[at] !== "\n") masked[at] = " ";
  }
  return masked.join("");
}

function copiedTerminalReads(path, raw) {
  const source = withoutZigTests(raw);
  const violations = [];
  const lineAt = (offset) => source.slice(0, offset).split("\n").length;
  const valueLoop =
    /\bfor\s*\([^\n)]*\bdurable\.(?:runs|compacts)\b[^\n)]*\)\s*\|([^|]*)\|/g;
  for (const match of source.matchAll(valueLoop))
    if (!match[1].trimStart().startsWith("*"))
      violations.push(
        `${path}:${lineAt(match.index)}: durable Run/Compact entry captured by value`,
      );

  const optionalCopy =
    /\bfor\s*\([^\n)]*\bdurable\.(?:runs|compacts)\b[^\n)]*\)\s*\|\*([A-Za-z_]\w*)(?:,\s*[A-Za-z_]\w*)?\|\s*if\s*\(\s*\1\.\*\s*\)\s*\|(?!\*)[A-Za-z_]\w*\|/g;
  for (const match of source.matchAll(optionalCopy))
    violations.push(
      `${path}:${lineAt(match.index)}: durable optional record captured by value`,
    );

  const slotCopy =
    /\b(?:const|var)\s+(?:run|compact)\s*=\s*(?:entry|slot|run_entry|compact_entry)\.\*(?:\.\?)?(?=\s*(?:;|orelse))/g;
  for (const match of source.matchAll(slotCopy))
    violations.push(
      `${path}:${lineAt(match.index)}: Run/Compact copied from a slot`,
    );

  const fnStart =
    /^[ \t]*(?:(?:pub|inline|noinline|extern)\s+)*fn\s+[A-Za-z_]\w*\s*\(/gm;
  for (const match of source.matchAll(fnStart)) {
    const opening = match.index + match[0].lastIndexOf("(");
    const parameters = source.slice(
      opening + 1,
      closingDelimiter(source, opening, "(", ")") - 1,
    );
    if (
      /(?:^|,)\s*(?:comptime\s+)?[A-Za-z_]\w*\s*:\s*\??\s*(?:[A-Za-z_]\w*\.)*(?:RunRecord|CompactRecord)\b/.test(
        parameters,
      )
    )
      violations.push(
        `${path}:${lineAt(match.index)}: RunRecord/CompactRecord parameter passed by value`,
      );
  }

  const addressRead = new RegExp(
    `\\b(?:${terminalReaders})\\s*\\(\\s*&[A-Za-z_]\\w*\\s*[,)]`,
    "g",
  );
  for (const match of source.matchAll(addressRead))
    violations.push(
      `${path}:${lineAt(match.index)}: terminal reader receives a local record address`,
    );
  return violations;
}

test("Product terminal readers use original Run and Compact records", () => {
  const violations = zigFiles("src/product/").flatMap((path) =>
    copiedTerminalReads(path, read(path)),
  );
  assert.deepEqual(violations, [], violations.join("\n"));

  // These are the three expressions from the main revision before the fix.
  for (const [path, bad] of [
    [
      "src/product/task/runtime.zig",
      "for (task.durable.runs) |entry| if (entry) |run| { const phase = task_state.runPhase(&run); };",
    ],
    [
      "src/product/task/input_queue.zig",
      "for (task.durable.runs) |entry| if (entry) |run| { if (task_state.terminalPayload(&run) != null and !task_policy.turnTakenIn(&run)) continue; };",
    ],
    [
      "src/product/task/view.zig",
      "for (task.durable.compacts) |entry| if (entry) |*compact| { last_phase = task_state.compactProjectionFacts(compact).phase; };",
    ],
  ]) {
    const found = copiedTerminalReads(path, bad);
    assert.ok(found.length > 0, path);
    assert.ok(
      found.every((hit) => hit.startsWith(`${path}:1:`)),
      found.join("\n"),
    );
  }

  for (const bad of [
    "for (task.durable.runs) |entry| if (entry) |run| { _ = runPhase(&run); };",
    "for (task.durable.compacts) |entry| if (entry) |*compact| { _ = compactProjectionFacts(compact); };",
    "if (slot) |compact| { _ = compactTerminalPayload(&compact); }",
    "const run = slot.*; _ = terminalPayload(&run);",
    "fn check(run: RunRecord) void { _ = currentActivity(&run); }",
    "for (task.durable.runs) |*entry| if (entry.*) |run| { _ = run.id; };",
    "const run = slot.*; _ = run.id;",
    "fn check(run: RunRecord) void { _ = run.id; }",
  ])
    assert.ok(copiedTerminalReads("example.zig", bad).length > 0, bad);
  assert.deepEqual(
    copiedTerminalReads(
      "example.zig",
      "for (task.durable.runs) |*entry| if (entry.*) |*run| { _ = run.outputPartCount(); };",
    ),
    [],
  );
  assert.ok(
    copiedTerminalReads(
      "example.zig",
      "for (task.durable.runs) |entry| if (entry) |run| { _ = run.outputPartCount(); };",
    ).length > 0,
  );
  assert.deepEqual(
    copiedTerminalReads(
      "example.zig",
      'test "fixture" { const run = slot.*; _ = terminalPayload(&run); }',
    ),
    [],
  );
  assert.deepEqual(
    copiedTerminalReads(
      "example.zig",
      'test "fixture" { const run = slot.*; _ = terminalPayload(&run); }\nfn live() void { const run = slot.*; _ = terminalPayload(&run); }',
    ),
    [
      "example.zig:2: Run/Compact copied from a slot",
      "example.zig:2: terminal reader receives a local record address",
    ],
  );
});

test("Attachment owns staging operations through completion and shutdown", () => {
  const control = read("src/product/control/runtime.zig");
  const staging = read("src/product/attachment/staging.zig");
  assert.doesNotMatch(
    control,
    /\battachment_io\b|\.attachments\.(?:preparing|receiving|file_store|limits|images)\b/,
  );
  assert.doesNotMatch(
    control,
    /\.attachment_lane\.(?:take|release|continueCopy|continueValidation)\(/,
  );
  assert.doesNotMatch(
    staging,
    /@import\("(?:metawork_product_control|product_control_[^"]+)"\)/,
  );
});

test("Skill and MCP read time independently of Schedule timers", () => {
  const control = read("src/product/control/runtime.zig");
  assert.doesNotMatch(control, /self\.schedule\.now\(/);
  const ports = control.slice(
    control.indexOf("fn productMcpPorts("),
    control.indexOf("fn querySkillCatalog("),
  );
  assert.doesNotMatch(ports, /ScheduleTimer|clock\.enabled|now_unix_seconds/);
});

test("Schedule consumes classified admission without external error policy", () => {
  const source = read("src/product/schedule/runtime.zig");
  const production = source.slice(0, source.indexOf("const TestEffects ="));
  assert.doesNotMatch(
    production,
    /error\.(?:TaskHistoryWriterBusy|ExecutionUnavailable|ExecutionInUse|ExecutionGenerationMismatch)/,
  );
  assert.doesNotMatch(source, /preflight_fn:[^\n]*anyerror!void/);
});

// What the regex guards here once checked of Task and Control (binding
// comparisons, Skill preparation and deletion entry points, the input
// advance's reentry flag) is now the syntax-tree guards' in
// scripts/product-ownership.test.mjs: Control calls only the Task Port it
// registers (G1), and its reads of fields nested in a Task answer are
// counted and cannot grow (G5). What they do not check is that the
// driver's entries keep their tripwire.
test("Control's Task driver keeps its reentry tripwire", () => {
  const driver = read("src/product/control/task_driver.zig");
  for (const entry of ["drive", "driveCommand"]) {
    assert.match(
      driver,
      new RegExp(
        `pub fn ${entry}\\([^\\n]*\\{\\s*if \\(self\\.task_driver\\.driving\\) @panic\\(`,
      ),
      `${entry} keeps the driver's reentry tripwire`,
    );
  }
});

function filesWithExtensions(directory, extensions) {
  return readdirSync(new URL(directory, root), { withFileTypes: true }).flatMap(
    (entry) => {
      const path = join(directory, entry.name).replaceAll("\\", "/");
      if (entry.isDirectory() && entry.name.startsWith(".")) return [];
      if (entry.isDirectory())
        return filesWithExtensions(`${path}/`, extensions);
      return entry.isFile() && extensions.some((ext) => path.endsWith(ext))
        ? [path]
        : [];
    },
  );
}

const zigFiles = (directory) => filesWithExtensions(directory, [".zig"]);

test("nonblocking file flags come from matching open handles", () => {
  // Each exception identifies both the value being flagged and where that
  // same value came from. Check the opening evidence in the enclosing Zig
  // declaration before exempting a single assignment from the general ban.
  const allowed = new Map([
    [
      "src/app/mcp_platform.zig",
      {
        assignment:
          "connection.stderr = .{ .handle = pipe[0], .flags = .{ .nonblocking = true } };",
        // windowsCreatePipe returns { server, client }. Only pipe[0] is async.
        opened:
          /^    const pipe = try threaded\.windowsCreatePipe\(\.\{\s*\.server = \.\{ \.attributes = \.\{[^{}]*\}, \.mode = \.\{ \.IO = \.ASYNCHRONOUS \} \},/m,
        requirement:
          "pipe[0] requires windowsCreatePipe to open the server end with .IO = .ASYNCHRONOUS",
      },
    ],
    [
      "src/product/instructions/handle.zig",
      {
        assignment:
          "return .{ .handle = fd, .flags = .{ .nonblocking = true } };",
        // Raw openat preserves the errno needed to distinguish a disconnected
        // volume from ambiguous I/O. The same flags still open this exact fd.
        opened:
          /\n    flags\.NONBLOCK = true;\s*const path_z = posix\.toPosixPath\(path\) catch return error\.InputOutput;\s*const fd: posix\.fd_t = while \(true\) \{\s*const rc = posix\.system\.openat\(posix\.AT\.FDCWD, &path_z, flags, @as\(std\.c\.mode_t, 0\)\);\s*switch \(posix\.errno\(rc\)\) \{\s*\.SUCCESS => break @intCast\(rc\),\s*\.INTR => continue,[^}]*\}\s*\};\s*$/,
        requirement: "fd requires raw openat to receive O_NONBLOCK",
      },
    ],
    [
      "src/foundation/http/idle_probe.zig",
      {
        assignment:
          ".file = .{ .handle = socket.handle, .flags = .{ .nonblocking = true } },",
        // std.Io opens Windows net.Socket endpoints with asynchronous AFD I/O.
        opened:
          /^fn probeSocket\(io: Io, socket: Io\.net\.Socket\) Outcome \{\s*if \(builtin\.os\.tag != \.windows\) return probePeek\(io, socket\);/m,
        checkCallers(source) {
          // This private probe borrows the HTTP connection's socket or the
          // client returned by the loopback fixture's connect operation.
          let otherCalls = source.replaceAll(
            "probeSocket(io, connection.stream_reader.stream.socket)",
            "",
          );
          if (
            /const client = try listener\.socket\.address\.connect\(io, \.\{ \.mode = \.stream \}\);\s*errdefer client\.close\(io\);\s*return \.\{ \.listener = listener, \.client = client,/.test(
              source,
            )
          ) {
            otherCalls = otherCalls.replaceAll(
              "probeSocket(io, pair.client.socket)",
              "",
            );
          }
          assert.ok(
            !/(?<!fn )\bprobeSocket\b/.test(otherCalls),
            "AFD polling requires a socket from the HTTP connection or the loopback connect",
          );
        },
        requirement:
          "AFD polling requires the handle of the supplied std.Io.net.Socket",
      },
    ],
    [
      "src/product/no_follow_file.zig",
      {
        assignment:
          "if (builtin.os.tag == .windows) file.flags.nonblocking = true;",
        opened:
          /if \(options\.follow_symlinks\) @compileError\("[^"]*"\);\s*var file = try dir\.openFile\(io, path, options\);\s*$/,
        requirement:
          "file requires openFile with the checked no-follow options",
      },
    ],
  ]);
  const files = [
    "build.zig",
    ...["src/", "tests/", "build_support/", "scripts/"].flatMap(zigFiles),
  ];
  for (const file of files) {
    const source = read(file).replace(/^[ \t]*\/\/.*$/gm, "");
    const rule = allowed.get(file);
    const remaining = rule
      ? source.replace(rule.assignment, (_, index) => {
          // zig fmt puts the closing brace of a top-level declaration in column 1.
          const start = source.lastIndexOf("\n}", index);
          const before = source.slice(start < 0 ? 0 : start + 2, index);
          assert.ok(rule.opened.test(before), `${file}: ${rule.requirement}`);
          rule.checkCallers?.(source);
          return "";
        })
      : source;
    assert.ok(
      !/\.\s*nonblocking\s*=(?!=)(?!\s*false\s*[,;}])/.test(remaining),
      `${file}: open the file through no_follow_file before using nonblocking I/O`,
    );
  }
});

function assertNoImports(files, forbidden) {
  for (const file of files) {
    const source = read(file);
    for (const name of forbidden) {
      assert.doesNotMatch(
        source,
        new RegExp(`@import\\(\\"${name}\\"\\)`),
        `${file} imports forbidden module ${name}`,
      );
    }
  }
}

function moduleImportEdges(buildSource) {
  return [
    ...buildSource.matchAll(
      /\b([A-Za-z_]\w*)\.addImport\(\s*"([^"]+)"\s*,\s*([A-Za-z_]\w*)\s*\)/g,
    ),
  ].map((match) => ({ owner: match[1], name: match[2], target: match[3] }));
}

function assertNoModuleTargets(buildSource, owners, forbiddenTargets) {
  for (const edge of moduleImportEdges(buildSource)) {
    if (!owners.includes(edge.owner) || !forbiddenTargets.includes(edge.target))
      continue;
    assert.fail(
      `${edge.owner} imports forbidden build module ${edge.target} as ${edge.name}`,
    );
  }
}

function externSymbols(source, libraries) {
  const libraryPattern = libraries.join("|");
  return [
    ...source.matchAll(
      new RegExp(`extern "(?:${libraryPattern})" fn (\\w+)`, "g"),
    ),
  ]
    .map((match) => match[1])
    .sort();
}

const foundationRoot = "src/foundation/";

/** Declared build modules, as Zig variable name -> root source path. */
function moduleRootSources(buildSource) {
  const sources = new Map();
  for (const match of buildSource.matchAll(
    /\bconst (\w+) = b\.createModule\(\.\{[\s\S]{0,300}?\.root_source_file = b\.path\("([^"]+)"\)/g,
  ))
    sources.set(match[1], match[2]);
  return sources;
}

/** Import names bound to a module rooted in Application, Product, Agent or Bridge. */
function ownerModuleNames(buildSource) {
  const sources = moduleRootSources(buildSource);
  const names = new Set(["metask_agentcore"]);
  for (const edge of moduleImportEdges(buildSource))
    if (
      /^src\/(app|product|agent|bridge)[/.]/.test(
        sources.get(edge.target) ?? "",
      )
    )
      names.add(edge.name);
  return names;
}

const foundationForbiddenModules = ownerModuleNames(read("build.zig"));

function resolveImportPath(file, target) {
  const stack = [];
  for (const part of file.split("/").slice(0, -1).concat(target.split("/"))) {
    if (part === "" || part === ".") continue;
    if (part === "..") stack.pop();
    else stack.push(part);
  }
  return stack.join("/");
}

/**
 * A Zig file reaches other code two ways: a named build module, or a relative
 * file import. A Foundation member must stay inside Foundation on both.
 */
function foundationImportViolations(file, source) {
  const violations = [];
  for (const [, name] of source.matchAll(/@import\("([^"]+)"\)/g)) {
    if (name.endsWith(".zig")) {
      if (!resolveImportPath(file, name).startsWith(foundationRoot))
        violations.push(name);
    } else if (foundationForbiddenModules.has(name)) violations.push(name);
  }
  return violations;
}

/**
 * Foundation members by role. A contract is types and pure functions: it holds
 * no state or handle, opens no connection and starts no external effect (PKCE
 * generation only borrows the caller's Io for entropy). An engine does at
 * least one of those. Together they must name every Foundation build module.
 */
const foundationContracts = [
  // The fs family is built twice: for its own tests, with fault points, and
  // as the instance Application composes, without (build.zig).
  "app_fs_contract",
  "metawork_audio_format",
  "metawork_fs_contract",
  "metawork_log_contract",
  "metawork_http_contract",
  "metawork_http_sse",
  "metawork_image_encode",
  "metawork_image_metadata",
  "metawork_image_pixels",
  "metawork_oauth_loopback",
  "metawork_oauth_mechanics",
  "metawork_storage_sql",
];
const foundationEngines = [
  "app_fs_engine",
  "metawork_fs_engine",
  "metawork_log_engine",
  "metawork_http_memory",
  "metawork_http_transport",
  "metawork_oauth_loopback_transport",
  "metawork_select_start",
  "metawork_storage_sqlite",
  "metawork_commit_headroom",
  "metawork_thread",
  "metawork_loopback_listen",
];

/**
 * A Foundation member names std, builtin and other Foundation members only.
 * Relative file imports are held by the family rules below.
 */
function foundationNamedImportViolations(source, members) {
  return [...source.matchAll(/@import\("([^"]+)"\)/g)]
    .map(([, name]) => name)
    .filter(
      (name) =>
        !name.endsWith(".zig") &&
        !["std", "builtin"].includes(name) &&
        !members.includes(name),
    );
}

/**
 * Third-party C a Foundation service needs, registered by the only files
 * allowed to reach it. SQLite belongs to the storage family's backend; no
 * contract is ever listed here.
 */
const foundationCFiles = [
  "src/foundation/storage/sqlite.zig",
  "src/foundation/storage/sqlite/connection.zig",
  "src/foundation/storage/sqlite/migrations.zig",
];

function foundationCViolations(file, source) {
  return /@cImport|@cInclude|\bsqlite3/.test(source) &&
    !foundationCFiles.includes(file)
    ? [file]
    : [];
}

/**
 * Outside Foundation, SQLite is reached only through the storage family: no
 * SQLite C, no facade module, no relative path into the family, and the
 * backend module only from Application, which composes it.
 */
function storageBypassViolations(file, source) {
  const violations = [];
  if (/@cInclude\("sqlite3\.h"\)|\bsqlite3_/.test(source))
    violations.push("sqlite3");
  if (/@import\("metawork[_-]storage"\)/.test(source))
    violations.push("metawork_storage");
  if (/@import\("[^"]*foundation\/storage\/[^"]*"\)/.test(source))
    violations.push("relative storage file");
  if (
    /@import\("metawork_storage_sqlite"\)/.test(source) &&
    !(file === "src/app.zig" || file.startsWith("src/app/"))
  )
    violations.push("metawork_storage_sqlite");
  return violations;
}

/** The directory a Foundation file belongs to: its family, or the top level. */
function foundationUnit(file) {
  const rest = file.slice(foundationRoot.length);
  const slash = rest.indexOf("/");
  return slash === -1
    ? foundationRoot
    : `${foundationRoot}${rest.slice(0, slash + 1)}`;
}

/**
 * Relative imports stay inside the importer's family directory, and a
 * top-level member reaches only top-level files. Families and top-level
 * members reach each other through named build modules.
 */
function foundationRelativeImportViolations(file, source) {
  const unit = foundationUnit(file);
  const violations = [];
  for (const [, name] of source.matchAll(/@import\("([^"]+)"\)/g)) {
    if (!name.endsWith(".zig")) continue;
    const resolved = resolveImportPath(file, name);
    if (
      !resolved.startsWith(foundationRoot) ||
      foundationUnit(resolved) !== unit
    )
      violations.push(name);
  }
  return violations;
}

/** No src/foundation.zig and no file named after a family directory. */
function foundationRootFileViolations(files) {
  const families = new Set(
    files.map(foundationUnit).filter((unit) => unit !== foundationRoot),
  );
  return files.filter(
    (file) =>
      file === "src/foundation.zig" ||
      families.has(`${file.slice(0, -".zig".length)}/`),
  );
}

/**
 * A Foundation file publishes only its own declarations: it never exposes an
 * imported module, never re-exports a declaration of another named module and
 * never uses usingnamespace. Re-exporting a member's own private file is its
 * own declaration.
 */
function foundationForwardingViolations(source) {
  const violations = [];
  if (/\busingnamespace\b/.test(source)) violations.push("usingnamespace");
  for (const [line] of source.matchAll(
    /pub (?:const|var) \w+\s*=\s*@import\([^)]*\)/g,
  ))
    violations.push(line);
  const moduleAliases = [
    ...source.matchAll(/const (\w+)\s*=\s*@import\("([^"]+)"\)/g),
  ]
    .filter(
      ([, , name]) =>
        !name.endsWith(".zig") && !["std", "builtin"].includes(name),
    )
    .map(([, alias]) => alias);
  for (const alias of moduleAliases)
    for (const [line] of source.matchAll(
      new RegExp(`pub (?:const|var) \\w+\\s*=\\s*${alias}\\b[^;]*;`, "g"),
    ))
      violations.push(line);
  return violations;
}

/**
 * The operating-system entry points each Foundation file may declare itself,
 * by file and library. Every other file reaches the OS through std only, and
 * a contract never appears here: a system call is an external effect.
 */
const foundationSystemSymbols = new Map([
  ["src/foundation/fs/macos.zig", { c: ["renameatx_np"] }],
  [
    "src/foundation/http/resolver.zig",
    {
      c: ["pthread_get_stacksize_np"],
      kernel32: ["CreateThread", "GetCurrentThreadStackLimits"],
    },
  ],
  ["src/foundation/log/engine.zig", { kernel32: ["OpenProcess"] }],
  [
    "src/foundation/commit_headroom.zig",
    { kernel32: ["K32GetPerformanceInfo"] },
  ],
  [
    "src/foundation/thread.zig",
    {
      kernel32: ["GetCurrentThreadStackLimits"],
      ntdll: ["NtTerminateThread"],
    },
  ],
  [
    "src/foundation/loopback_listen.zig",
    {
      ws2_32: [
        "WSACleanup",
        "WSAGetLastError",
        "WSASocketW",
        "WSAStartup",
        "bind",
        "closesocket",
        "listen",
        "setsockopt",
      ],
    },
  ],
]);

/** `extern "<library>" fn <name>` declarations, grouped and sorted. */
function declaredSystemSymbols(source) {
  const declared = {};
  for (const [, library, name] of source.matchAll(
    /\bextern\s+"(\w+)"\s+fn\s+(\w+)/g,
  ))
    (declared[library] ??= []).push(name);
  for (const names of Object.values(declared)) names.sort();
  return declared;
}

/** Declarations a file makes beyond, or short of, its registration. */
function foundationSystemSymbolViolations(file, source, registry) {
  const declared = declaredSystemSymbols(source);
  const registered = registry.get(file) ?? {};
  const violations = [];
  for (const library of new Set([
    ...Object.keys(declared),
    ...Object.keys(registered),
  ])) {
    const have = declared[library] ?? [];
    const allowed = [...(registered[library] ?? [])].sort();
    for (const name of have)
      if (!allowed.includes(name)) violations.push(`${library}.${name}`);
    for (const name of allowed)
      if (!have.includes(name)) violations.push(`missing ${library}.${name}`);
  }
  return violations;
}

/**
 * The fs family keeps platform code in its two platform files. Each may use
 * only the std bindings registered here; the contract and the engine root use
 * none, so their flow cannot reach the OS around those files.
 */
const fsPlatformBindings = new Map([
  [
    "src/foundation/fs/windows.zig",
    [
      "ntdll.NtCreateFile",
      "ntdll.NtFlushBuffersFile",
      "ntdll.NtFsControlFile",
      "ntdll.NtQueryInformationFile",
      "ntdll.NtLockFile",
      "ntdll.NtSetInformationFile",
      "ntdll.NtUnlockFile",
    ],
  ],
  [
    "src/foundation/fs/macos.zig",
    ["c.close", "c.errno", "c.fcntl", "c.flock", "c.fstat", "c.openat"],
  ],
]);

/**
 * Build options a Foundation file may import by name, beyond std, builtin
 * and members. They carry values, never code.
 */
const foundationBuildOptions = new Map([
  ["src/foundation/fs/engine.zig", ["metawork_fs_options"]],
]);

/**
 * The fs engine's step-boundary fault points come from the build option
 * metawork_fs_options.fault_points. Every module rooted at the engine sets
 * it, and a module that sets it true reaches no module rooted under src/:
 * only tests and the fs fixture link an engine that can be cut mid-step.
 */
function fsFaultPointViolations(buildSource) {
  const values = new Map(
    [
      ...buildSource.matchAll(
        /\b(\w+)\.addOption\(bool, "fault_points", (true|false)\)/g,
      ),
    ].map(([, options, value]) => [options, value === "true"]),
  );
  const attached = new Map(
    [
      ...buildSource.matchAll(
        /\b(\w+)\.addOptions\("metawork_fs_options", (\w+)\)/g,
      ),
    ].map(([, module, options]) => [module, values.get(options)]),
  );
  const sources = moduleRootSources(buildSource);
  const violations = [];
  for (const [module, path] of sources)
    if (
      path === "src/foundation/fs/engine.zig" &&
      attached.get(module) === undefined
    )
      violations.push(`${module} sets no fault_points`);
  for (const edge of moduleImportEdges(buildSource))
    if (
      attached.get(edge.target) === true &&
      (sources.get(edge.owner) ?? "").startsWith("src/")
    )
      violations.push(`${edge.owner} -> ${edge.target} with fault points`);
  return violations;
}

const fsPlatformCode =
  /std\.os\.windows|\bntdll\b|std\.c\b|std\.posix\.system|\bextern\s+"/;

function fsPlatformBindingViolations(file, source) {
  const allowed = fsPlatformBindings.get(file);
  if (!allowed) {
    // The engine root selects a platform file; the contract may not.
    const importsPlatform =
      file.endsWith("/contract.zig") &&
      /@import\("(?:windows|macos)\.zig"\)/.test(source);
    return fsPlatformCode.test(source) || importsPlatform ? [file] : [];
  }
  const used = [
    ...[...source.matchAll(/\bntdll\.(\w+)/g)].map(
      ([, name]) => `ntdll.${name}`,
    ),
    ...[...source.matchAll(/(?<![\w.])c\.([a-z]\w*)\(/g)].map(
      ([, name]) => `c.${name}`,
    ),
  ];
  return [...new Set(used)].filter((name) => !allowed.includes(name)).sort();
}

/**
 * Only Application composes an engine: every build edge to an engine starts
 * at a module rooted in src/app.zig or src/app/, or at another Foundation
 * engine. A contract therefore never depends on an engine. Test modules and
 * fixtures rooted under tests/ compose engines too; they are not owners.
 */
function foundationEngineImportViolations(buildSource, engines) {
  const sources = moduleRootSources(buildSource);
  return moduleImportEdges(buildSource)
    .filter((edge) => engines.includes(edge.target))
    .filter((edge) => {
      const owner = sources.get(edge.owner) ?? "";
      return !(
        owner === "src/app.zig" ||
        owner.startsWith("src/app/") ||
        owner.startsWith("tests/") ||
        engines.includes(edge.owner)
      );
    })
    .map((edge) => `${edge.owner} -> ${edge.target}`);
}

test("Foundation files declare only their registered system calls", () => {
  const files = zigFiles(foundationRoot);
  for (const file of files)
    assert.deepEqual(
      foundationSystemSymbolViolations(
        file,
        read(file),
        foundationSystemSymbols,
      ),
      [],
      `${file} must declare exactly its registered system calls`,
    );
  for (const file of foundationSystemSymbols.keys())
    assert.ok(files.includes(file), `${file} is registered but missing`);
  const sources = moduleRootSources(read("build.zig"));
  for (const contract of foundationContracts)
    assert.ok(
      !foundationSystemSymbols.has(sources.get(contract)),
      `${contract} is a contract and may not call the system`,
    );
});

test("the fs family keeps the operating system in its platform files", () => {
  const files = zigFiles("src/foundation/fs/");
  assert.deepEqual(files.sort(), [
    "src/foundation/fs/contract.zig",
    "src/foundation/fs/engine.zig",
    "src/foundation/fs/macos.zig",
    "src/foundation/fs/windows.zig",
  ]);
  for (const file of files)
    assert.deepEqual(fsPlatformBindingViolations(file, read(file)), [], file);
  // The engine picks its platform file at compile time and refuses others.
  assert.match(
    read("src/foundation/fs/engine.zig"),
    /else => @compileError\("metawork_fs_engine supports Windows and macOS only"\)/,
  );
});

test("no application module can link an fs engine with fault points", () => {
  assert.deepEqual(fsFaultPointViolations(read("build.zig")), []);
  // The rule has something to hold: tests link the fault-point engine.
  assert.match(
    read("build.zig"),
    /fs_options\.addOption\(bool, "fault_points", true\);\s*metawork_fs_engine\.addOptions\("metawork_fs_options", fs_options\);/,
  );
  const engine =
    'const metawork_fs_engine = b.createModule(.{ .root_source_file = b.path("src/foundation/fs/engine.zig") });';
  const app =
    'const app_files = b.createModule(.{ .root_source_file = b.path("src/app/files.zig") });';
  const fixture =
    'const fixture = b.createModule(.{ .root_source_file = b.path("tests/support/fs_fixture.zig") });';
  const withFaults =
    'options.addOption(bool, "fault_points", true);\nmetawork_fs_engine.addOptions("metawork_fs_options", options);';
  const withoutFaults =
    'options.addOption(bool, "fault_points", false);\nmetawork_fs_engine.addOptions("metawork_fs_options", options);';
  for (const [source, expected] of [
    [
      [
        engine,
        app,
        withFaults,
        'app_files.addImport("metawork_fs_engine", metawork_fs_engine);',
      ],
      ["app_files -> metawork_fs_engine with fault points"],
    ],
    [
      [
        engine,
        app,
        withoutFaults,
        'app_files.addImport("metawork_fs_engine", metawork_fs_engine);',
      ],
      [],
    ],
    [
      [
        engine,
        fixture,
        withFaults,
        'fixture.addImport("metawork_fs_engine", metawork_fs_engine);',
      ],
      [],
    ],
    [[engine], ["metawork_fs_engine sets no fault_points"]],
  ])
    assert.deepEqual(fsFaultPointViolations(source.join("\n")), expected);
});

test("the system call and fs platform rules reject synthetic violations", () => {
  const registry = new Map([
    ["src/foundation/log/engine.zig", { kernel32: ["OpenProcess"] }],
  ]);
  for (const [file, source] of [
    [
      "src/foundation/http/transport.zig",
      'extern "kernel32" fn Sleep(u32) void;',
    ],
    [
      "src/foundation/log/engine.zig",
      'extern "kernel32" fn OpenProcess() void;\nextern "kernel32" fn TerminateProcess() void;',
    ],
    ["src/foundation/log/engine.zig", "const nothing = 0;"],
    ["src/foundation/log/engine.zig", 'extern "c" fn OpenProcess() void;'],
  ])
    assert.notDeepEqual(
      foundationSystemSymbolViolations(file, source, registry),
      [],
      `the registry must reject ${source} in ${file}`,
    );
  assert.deepEqual(
    foundationSystemSymbolViolations(
      "src/foundation/log/engine.zig",
      'const Win = struct { extern "kernel32" fn OpenProcess(u32) callconv(.winapi) ?*anyopaque; };',
      registry,
    ),
    [],
  );
  for (const [file, source] of [
    ["src/foundation/fs/contract.zig", "const w = std.os.windows;"],
    ["src/foundation/fs/contract.zig", 'const p = @import("windows.zig");'],
    ["src/foundation/fs/engine.zig", "_ = std.c.fcntl(fd, 51);"],
    ["src/foundation/fs/engine.zig", 'extern "c" fn unlinkat(c_int) c_int;'],
    ["src/foundation/fs/windows.zig", "_ = w.ntdll.NtDeleteFile(&attributes);"],
    ["src/foundation/fs/macos.zig", "_ = c.unlinkat(fd, name, 0);"],
  ])
    assert.notDeepEqual(
      fsPlatformBindingViolations(file, source),
      [],
      `the fs rule must reject ${source} in ${file}`,
    );
  assert.deepEqual(
    foundationEngineImportViolations(
      [
        'const metawork_fs_engine = b.createModule(.{ .root_source_file = b.path("src/foundation/fs/engine.zig") });',
        'const product_store = b.createModule(.{ .root_source_file = b.path("src/product/store.zig") });',
        'product_store.addImport("metawork_fs_engine", metawork_fs_engine);',
      ].join("\n"),
      foundationEngines,
    ),
    ["product_store -> metawork_fs_engine"],
  );
});

test("permission reviewer is an isolated Completion consumer without approval authority", () => {
  const build = read("build.zig");
  const source = read("src/product/permission/review.zig");
  assert.deepEqual(
    moduleImportEdges(build).filter(
      (edge) => edge.owner === "product_permission_review",
    ),
    [
      {
        owner: "product_permission_review",
        name: "agent_completion",
        target: "agent_completion",
      },
    ],
  );
  assert.match(build, /src\/product\/permission\/review\.zig/);
  assert.match(
    build,
    /name = "metawork-product-permission-review", .root_module = test_modules\.product_permission_review/,
  );
  assert.match(build, /"test-permission-review"/);
  const imports = [...source.matchAll(/@import\("([^"]+)"\)/g)].map(
    (match) => match[1],
  );
  assert.deepEqual(imports, ["std", "agent_completion"]);
  assert.doesNotMatch(
    source,
    /respondPermission|WorkerLease|@import\(".*(?:task|control|app|metask_agentcore)/,
  );
  assert.equal(existsSync(new URL("src/product/permission.zig", root)), false);
});

test("release version has one manifest owner and exact package mirrors", () => {
  const appVersion = read("app.zon").match(/\.version = "([^"]+)"/)?.[1];
  const zigVersion = read("build.zig.zon").match(/\.version = "([^"]+)"/)?.[1];
  const rootPackage = JSON.parse(read("package.json"));
  const rendererPackage = JSON.parse(read("frontend/package.json"));
  const lock = JSON.parse(read("package-lock.json"));

  assert.match(appVersion ?? "", /^0\.\d+\.\d+$/);
  assert.equal(zigVersion, appVersion);
  assert.equal(rootPackage.version, appVersion);
  assert.equal(rendererPackage.version, appVersion);
  assert.equal(lock.version, appVersion);
  assert.equal(lock.packages[""].version, appVersion);
  assert.equal(lock.packages.frontend.version, appVersion);

  const viteConfig = read("frontend/vite.config.ts");
  const rendererIdentity = read(
    "frontend/src/features/account/product-identity.ts",
  );
  assert.match(
    viteConfig,
    /readNativePackageManifest\(repositoryRoot\)\.metadata/,
  );
  assert.match(
    viteConfig,
    /__METAWORK_PRODUCT_VERSION__:\s*JSON\.stringify\(productMetadata\.version\)/,
  );
  assert.match(
    rendererIdentity,
    /productVersion = __METAWORK_PRODUCT_VERSION__/,
  );
});

test("release version has a dated changelog section", () => {
  const version = read("app.zon").match(/\.version = "([^"]+)"/)?.[1];
  const changelog = read("CHANGELOG.md");
  const lines = changelog.split("\n");

  // The heading shape .github/workflows/release.yml matches when it takes a
  // release draft's notes out of this file. Asserted here too, because here it
  // fails on the `chore: release` pull request that bumped app.zon, a whole
  // step before a tag exists to fail against.
  const prefix = `## [${version}] - `;
  const headings = lines.filter((line) => line.startsWith(prefix));
  assert.equal(
    headings.length,
    1,
    `CHANGELOG.md needs exactly one "${prefix}YYYY-MM-DD" heading`,
  );
  assert.match(headings[0], /^## \[[^\]]+\] - \d{4}-\d{2}-\d{2}$/);

  // Extracted the way the workflow extracts it, so a section that passes here
  // cannot still produce empty release notes. Only a heading in the first
  // column ends the section; `### Added` and friends are part of it.
  const start = lines.indexOf(headings[0]) + 1;
  const next = lines.findIndex(
    (line, index) => index >= start && line.startsWith("## "),
  );
  const body = lines.slice(start, next === -1 ? lines.length : next);
  assert.notEqual(
    body.join("").trim(),
    "",
    `The ${version} section in CHANGELOG.md is empty`,
  );

  // Every released heading is a link reference, so a section without its
  // definition renders as literal brackets.
  assert.equal(
    lines.filter((line) => line.startsWith(`[${version}]: https://`)).length,
    1,
    `CHANGELOG.md needs exactly one [${version}] link definition`,
  );
});

test("official update checks belong to the distribution alone and stay outside Agent and Renderer networking", () => {
  const build = read("build.zig");
  // The release artifact is the distribution; no second switch turns its
  // update checks on or off.
  assert.doesNotMatch(build, /automatic-update-check|automatic_update_checks/);
  // Every runner but the distribution's reads app.zon without `.updates`, so
  // it never configures the SDK updater.
  assert.match(
    build,
    /if \(!distribution\) \{\s*const manifest = b\.addWriteFiles\(\)\.add\("app\.zon", withoutUpdates\(b, @embedFile\("app\.zon"\)\)\);\s*runner\.addImport\("app_manifest_zon"/,
  );
  // Both packagers build the distribution through build.mjs.
  assert.match(read("scripts/package-macos.mjs"), /"--distribution"/);
  assert.match(read("scripts/package-windows.mjs"), /distribution: true,/);
  // The Application only watches the SDK updater. The engine calls the
  // observer under its posting lock, so the observer never sends a request.
  const app = read("src/app.zig");
  assert.match(
    app,
    /if \(app_identity\.sdk_updates\) if \(self\.control_configuration\.log_sink\) \|sink\| update_log\.attach\(sink\);/,
  );
  assert.match(app, /if \(app_identity\.sdk_updates\) update_log\.detach\(\);/);
  const observer = read("src/app/update_log.zig");
  const observerCode = observer.slice(0, observer.indexOf("\ntest "));
  assert.doesNotMatch(
    observerCode,
    /handleRequest|engine\.configure|engine\.finish|engine\.join|std\.http|std\.Thread\.spawn/,
  );
  assert.deepEqual(
    [...observerCode.matchAll(/\bengine\.(\w+)\(/gu)].map((m) => m[1]).sort(),
    ["attach", "detach"],
  );
  for (const file of zigFiles("src/"))
    if (file !== "src/app/update_log.zig")
      assert.doesNotMatch(read(file), /updater\.engine/u, file);
  assert.doesNotMatch(
    read("frontend/src/features/account/AboutMetaWorkDialog.tsx"),
    /\bfetch\(|window\.zero|https:\/\//,
  );
});

test("the MetaTeam inbox reads only through Application and keeps the device key out of Product and the Renderer", () => {
  const product = read("src/product/inbox.zig");
  assertNoImports(
    ["src/product/inbox.zig"],
    [
      "native_sdk",
      "metawork_app",
      "metawork_agent",
      "metawork_product_mcp",
      "metawork_product_task",
      "metawork_product_control",
      "metawork_storage_sql",
      "metawork_storage_sqlite",
      // Inbox publishes the engine's returned facts, never performs requests.
      "metawork_http_transport",
      "metawork_http_memory",
    ],
  );
  assert.match(product, /@import\("metawork_http_contract"\)/);
  assert.doesNotMatch(product, /std\.http\.Client|std\.Thread\.spawn/);
  // Only the transport opens requests; the coordinator never does.
  assert.doesNotMatch(
    read("src/app/inbox_coordinator.zig"),
    /\.run\(\.\{|operation\.open\(/,
  );
  // The key travels only as a Bearer header, never as a query parameter.
  for (const file of [
    "src/product/inbox.zig",
    "src/app/inbox_http_transport.zig",
  ])
    assert.doesNotMatch(read(file), /[?&]key=/);
  assert.match(
    read("src/app/inbox_http_transport.zig"),
    /\.name = "Authorization", \.value = authorization/,
  );
  // The Renderer never reaches the service itself.
  assert.doesNotMatch(
    read("frontend/src/features/inbox/MessageInbox.tsx"),
    /\bfetch\(|https?:\/\/|window\.zero/,
  );
});

test("knowledge spaces are asked for only through Application, and neither credential reaches Product's state, the log or the Renderer", () => {
  assertNoImports(
    [
      "src/product/knowledge.zig",
      "src/product/knowledge/changes.zig",
      "src/product/knowledge/service.zig",
      "src/product/knowledge/upload.zig",
    ],
    [
      "native_sdk",
      "metawork_app",
      "metawork_agent",
      "metawork_account_contract",
      "metawork_product_control",
      "metawork_http_transport",
    ],
  );
  // Only the transport opens requests, and it puts the bearer in a header.
  for (const file of ["coordinator", "materials"])
    assert.doesNotMatch(
      read(`src/app/knowledge_${file}.zig`),
      /\.run\(\.\{|operation\.open\(/,
    );
  // The aggregate has no word for either: they stay with one worker.
  assert.doesNotMatch(
    read("src/product/knowledge.zig").split("const Harness")[0],
    /token|bearer|session/iu,
  );
  // Two events, without a name, an address or an account.
  const events = [
    ...read("src/product/knowledge.zig").matchAll(
      /sink\.record\([^;]*?\.@"([a-z_.]+)",\s*\.\{([\s\S]*?)\}\);/gu,
    ),
  ];
  const fields = Object.fromEntries(
    events.map(([, event, args]) => [
      event,
      [...args.matchAll(/^ {12}\.(?:@")?(\w+)"? =/gmu)].map((m) => m[1]),
    ]),
  );
  assert.deepEqual(fields, {
    "knowledge.upload_finished": ["added", "skipped", "failed", "stopped"],
    "knowledge.request_failed": [
      "step",
      "error",
      "http_status",
      "http_request",
      "origin",
    ],
  });
  for (const file of ["Knowledge.tsx", "KnowledgePage.tsx", "hooks.ts"])
    assert.doesNotMatch(
      read(`frontend/src/features/knowledge/${file}`),
      /\bfetch\(|https:\/\/|window\.zero/,
    );
});

test("artifact identities preserve development and isolate automation namespaces", () => {
  const identity = read("src/app/identity.zig");
  const app = read("src/app.zig");
  const paths = read("src/app/paths.zig");
  const accountCredentials = read("src/app/account_platform_binding.zig");
  const mcpPlatform = read("src/app/mcp_platform.zig");
  const build = read("build.zig");

  assert.match(identity, /pub const bundle_id = app_manifest\.id;/);
  assert.match(
    identity,
    /pub const ArtifactKind = enum \{[\s\S]*development,[\s\S]*release,[\s\S]*automation/,
  );
  assert.match(identity, /artifact_options\.kind/);
  // The release identity is the only one written out; the others derive.
  assert.match(
    identity,
    /pub const release_bundle_id = "com\.metask\.metawork";/,
  );
  assert.match(identity, /pub const release_data_directory_name = "MetaWork";/);
  assert.match(
    identity,
    /pub const development_bundle_id = release_bundle_id \+\+ "\.dev";/,
  );
  assert.match(
    identity,
    /pub const automation_bundle_id = development_bundle_id \+\+ "\.automation";/,
  );
  assert.match(
    identity,
    /development_data_directory_name = release_data_directory_name \+\+ " Dev";/,
  );
  assert.match(
    identity,
    /automation_data_directory_name = release_data_directory_name \+\+ " Automation";/,
  );
  assert.match(identity, /\.release => release_bundle_id \+\+ "\.models",/);
  assert.match(
    identity,
    /comptime accountCredentialServiceFor\(tag\) \+\+ "\.custom-providers"/,
  );
  assert.match(app, /\.bundle_id = app_identity\.runnerBundleId\(\)/);
  assert.match(paths, /app_identity\.dataDirectoryName\(\)/);
  assert.match(paths, /app_identity\.dataRootSubdirectory\(builtin\.os\.tag\)/);
  assert.doesNotMatch(paths, /@import\("build_options"\)/);
  assert.match(
    accountCredentials,
    /credential_service = app_identity\.accountCredentialService\(\)/,
  );
  assert.match(mcpPlatform, /app_identity\.mcpCredentialService\(\)/);
  assert.match(
    build,
    /const ArtifactOption = enum \{[\s\S]*development,[\s\S]*release,[\s\S]*automation/,
  );
  // app.zon names the release identity, and nothing can name another one.
  assert.match(read("app.zon"), /^ {4}\.id = "com\.metask\.metawork",$/mu);
  assert.match(
    identity,
    /if \(!std\.mem\.eql\(u8, bundle_id, release_bundle_id\)\)\s*@compileError\("app\.zon \.id must be the release Bundle ID"\);/,
  );
  // The release build is the installed distribution: no separate switch
  // can make a distribution of another identity.
  assert.match(build, /const distribution = artifact == \.release;/);
  for (const file of [
    "build.zig",
    "scripts/build.mjs",
    "scripts/package-windows.mjs",
    "scripts/run-tests.mjs",
  ])
    assert.doesNotMatch(
      read(file),
      /-Ddistribution|"distribution", "Build/,
      file,
    );
  assert.match(read("scripts/package-windows.mjs"), /distribution: true,/);
  assert.match(read("scripts/build.mjs"), /distribution\s*\?\s*"release"/);
  assert.match(read("scripts/run-tests.mjs"), /"-Dartifact=release",/);
});

test("the root test entry discovers Node tests and reaches the Native graph", () => {
  const packageJson = JSON.parse(read("package.json"));
  const runner = read("scripts/run-tests.mjs");
  assert.equal(packageJson.scripts.test, "node scripts/run-tests.mjs");
  assert.doesNotMatch(JSON.stringify(packageJson.scripts), /\.test\.mjs/);
  assert.match(runner, /name\.endsWith\("\.test\.mjs"\)/);
  assert.match(runner, /runChild\(\s*"zig",\s*\[\s*"build",\s*"test",/);
});

test("Product Models contract has one protocol axis and no ProviderKind", () => {
  const productProtocolOwners = [
    "src/product/models.zig",
    ...zigFiles("src/product/models/"),
    ...zigFiles("src/product/account/"),
    ...zigFiles("src/product/control/"),
    ...zigFiles("src/product/task/"),
    ...zigFiles("src/product/schedule/"),
    "src/product/agent_protocol_adapter.zig",
    "src/product/account.zig",
    "src/product/control.zig",
    "src/product/task.zig",
    "src/product/schedule.zig",
    "src/automation/enabled.zig",
    "src/automation/disabled.zig",
    "frontend/src/contracts/contracts.ts",
    "frontend/src/contracts/decode-contracts.ts",
  ];
  const retiredIdentifiers =
    /\bProviderKind\b|\bCustomProviderProtocol\b|\bprovider_kind\b|\bproviderKindForProtocol\b|\bprotocolForProviderKind\b/u;

  for (const file of productProtocolOwners) {
    assert.doesNotMatch(
      read(file),
      retiredIdentifiers,
      `${file} reintroduces a retired Product provider category`,
    );
  }

  const modelsContract = read("src/product/models/contract.zig");
  assert.match(
    modelsContract,
    /pub const Protocol = enum \{[\s\S]*openai_responses,[\s\S]*anthropic_messages,[\s\S]*openai_chat_completions,[\s\S]*gemini_native,[\s\S]*\};/u,
  );
  assert.doesNotMatch(
    read("src/product/account/contract.zig"),
    /pub const Protocol = enum/u,
  );
  assert.match(
    read("src/product/task/state.zig"),
    /pub const Protocol = models_contract\.Protocol;/u,
  );
  assert.match(
    read("src/product/schedule/state.zig"),
    /pub const Protocol = models_contract\.Protocol;/u,
  );
  assertNoImports(
    [...zigFiles("src/product/task/"), ...zigFiles("src/product/schedule/")],
    [
      "metawork_account_contract",
      "metawork_product_models",
      "product_models_runtime",
      "product_models_ports",
      "product_models_providers",
    ],
  );
  assert.doesNotMatch(
    read("src/product/task/state.zig"),
    /\bexecution_provider\b/u,
  );
  assert.doesNotMatch(
    read("src/product/schedule/state.zig"),
    /\bexecution_provider\b/u,
  );
});

test("Product maps admitted protocols to Agent at one exhaustive boundary", () => {
  const build = read("build.zig");
  const adapterPath = "src/product/agent_protocol_adapter.zig";
  const adapter = read(adapterPath);
  const consumers = [
    "src/app/models_coordinator.zig",
    // The routes of auxiliary calls: permission reviews and titles.
    "src/product/control/runtime.zig",
    "src/product/task/recovery_job.zig",
    "src/product/task/create.zig",
  ];

  assert.match(build, /src\/product\/agent_protocol_adapter\.zig/);
  assert.match(build, /product_agent_protocol_adapter/);
  assert.match(adapter, /@import\("metawork_agent_contract"\)/);
  assert.match(adapter, /@import\("metawork_product_models_contract"\)/);
  assert.match(
    adapter,
    /return switch \(protocol\) \{[\s\S]*\.openai_responses => \.openai_responses,[\s\S]*\.openai_chat_completions => \.openai_chat_completions,[\s\S]*\.anthropic_messages => \.anthropic_messages,[\s\S]*\.gemini_native => \.gemini_native,[\s\S]*\};/,
  );
  assert.doesNotMatch(
    adapter,
    /@tagName|stringToEnum|provider_id|base_url|normalized_base_url|\bmodel\b/,
  );
  for (const file of consumers) {
    const source = read(file);
    assert.match(source, /@import\("product_agent_protocol_adapter"\)/);
    assert.match(source, /agent_protocol\.toAgent\(/);
    assert.doesNotMatch(source, /\.protocol\s*=\s*switch\s*\(/);
  }
  const boundarySources = [
    adapterPath,
    ...zigFiles("src/product/"),
    ...zigFiles("src/app/"),
  ]
    .filter((file, index, files) => files.indexOf(file) === index)
    .map(read)
    .join("\n");
  assert.equal(
    [
      ...boundarySources.matchAll(
        /\.(?:openai_responses|openai_chat_completions|anthropic_messages|gemini_native)\s*=>\s*\.(?:openai_responses|openai_chat_completions|anthropic_messages|gemini_native)/g,
      ),
    ].length,
    4,
  );
  assertNoImports(
    ["src/agent.zig", ...zigFiles("src/agent/")],
    [
      "metawork_product_models",
      "metawork_product_models_contract",
      "product_agent_protocol_adapter",
    ],
  );
});

test("Product Models owns custom providers independently of Account", () => {
  const build = read("build.zig");
  const modelsRoot = read("src/product/models.zig");
  const modelsContract = read("src/product/models/contract.zig");
  const modelsRuntime = read("src/product/models/runtime.zig");
  const modelsRegistry = read("src/product/models/providers.zig");
  const accountContract = read("src/product/account/contract.zig");
  const accountRuntime = read("src/product/account/runtime.zig");
  const accountPorts = read("src/product/account/ports.zig");
  const accountBinding = read("src/app/account_platform_binding.zig");
  const modelsBinding = read("src/app/models_platform_binding.zig");
  const modelsCoordinator = read("src/app/models_coordinator.zig");
  const control = read("src/product/control/runtime.zig");
  const app = read("src/app.zig");
  const bridgeDispatcher = read("src/bridge/dispatcher.zig");
  // The Renderer's custom provider requests, out of client.ts.
  const modelRequests = read("frontend/src/services/requests/models.ts");
  const modelSettings = read(
    "frontend/src/features/models/CustomModelsSettings.tsx",
  );
  const settings = [
    read("frontend/src/app/settings/SettingsPage.tsx"),
    read("frontend/src/features/models/ModelSettingsContent.tsx"),
    modelSettings,
  ].join("\n");
  const windowsBringup = read("scripts/run-windows-bringup.mjs");
  const identity = read("src/app/identity.zig");

  assertNoImports(
    [
      "src/product/models.zig",
      "src/product/models/contract.zig",
      "src/product/models/providers.zig",
      "src/product/models/ports.zig",
      "src/product/models/runtime.zig",
      "src/product/models/metask.zig",
    ],
    [
      "metawork_account_contract",
      "metawork_account",
      "metawork_product_control",
      "metawork_product_task",
      "metawork_product_schedule",
      "metawork_app",
      "metawork_bridge",
      "metawork_agent",
    ],
  );
  assert.match(modelsRoot, /@import\("product_models_runtime"\)/);
  assert.doesNotMatch(
    modelsRoot,
    /@import\("(?:metawork_product_models_contract|product_models_ports)"\)/,
  );
  assertNoModuleTargets(
    build,
    ["product_control_ports", "product_control_runtime"],
    ["models_metask"],
  );
  assert.match(modelsContract, /pub const CustomProviderCommand = union/);
  assert.match(modelsRuntime, /registry: registry_impl\.Registry/);
  assert.doesNotMatch(
    modelsRuntime,
    /\bexecution_generation\b|resolve(?:Default|Probe)Execution|prepareExecution/,
  );
  assert.match(
    read("src/product/config_file.zig"),
    /\.custom_models => "models\.json"/,
  );
  assert.doesNotMatch(
    modelsRegistry,
    /legacy_(?:connection|preference)_store_file_name|decodeLegacy|migrateLegacyStores|archiveLegacy/,
  );
  assert.doesNotMatch(accountRuntime, /CustomProvider|custom_providers/);
  assert.doesNotMatch(
    accountPorts,
    /CustomProvider|CredentialVault|custom_provider/,
  );
  const accountView = accountContract.match(
    /pub const AccountView = struct \{([\s\S]*?)\n\};/,
  )?.[1];
  const accountCommand = accountContract.match(
    /pub const AccountCommand = enum \{([\s\S]*?)\n\};/,
  )?.[1];
  assert.ok(accountView, "AccountView must remain inspectable");
  assert.ok(accountCommand, "AccountCommand must remain inspectable");
  assert.doesNotMatch(accountView, /CustomProvider|custom_provider/);
  assert.doesNotMatch(accountCommand, /CustomProvider|custom_provider/);
  assertNoImports(
    ["src/product/account.zig", ...zigFiles("src/product/account/")],
    [
      "metawork_product_models",
      "metawork_product_models_contract",
      "product_models_ports",
      "product_models_runtime",
      "product_models_providers",
      "product_models_metask",
    ],
  );
  assertNoModuleTargets(
    build,
    [
      "account",
      "account_contract",
      "account_state",
      "account_runtime",
      "account_credentials_runtime",
      "account_network_attempt",
    ],
    [
      "models",
      "models_contract",
      "models_ports",
      "models_runtime",
      "models_providers",
      "models_metask",
    ],
  );
  assertNoModuleTargets(
    build,
    ["models", "models_runtime", "models_providers", "models_metask"],
    [
      "account",
      "account_contract",
      "account_runtime",
      "product_control",
      "product_task",
      "task_runtime",
      "product_schedule",
      "product_schedule_runtime",
      "agent",
      "bridge",
    ],
  );
  assert.throws(
    () =>
      assertNoModuleTargets(
        `${build}\nmodels_runtime.addImport("consumer", product_task);`,
        ["models", "models_runtime", "models_providers", "models_metask"],
        ["product_task"],
      ),
    /models_runtime imports forbidden build module product_task as consumer/,
  );
  assert.doesNotMatch(
    accountContract,
    /custom_provider_(?:invalid|not_found|capture_unavailable|persistence_unavailable|test_unavailable)/,
  );
  assert.doesNotMatch(
    accountBinding,
    /CredentialVault|custom_provider|executionPorts/,
  );
  assert.match(modelsBinding, /product_models_ports/);
  assert.match(modelsBinding, /customProviderCredentialService/);
  assert.doesNotMatch(app, /custom_provider_host|setCustomProviderHost/);
  assert.match(
    bridgeDispatcher,
    /control\.createCustomProviderWithCredential\(parsed\.value\.apiKey, spec\)/,
  );
  assert.match(
    bridgeDispatcher,
    /control\.replaceCustomProviderCredential\(parsed\.value\.apiKey/,
  );
  assert.match(modelRequests, /apiKey: string/);
  assert.match(modelSettings, /type="password"/);
  assert.doesNotMatch(settings, /settings-secure-credential-handoff/);
  assert.match(
    app,
    /\.management = custom_provider_capability_available,[\s\S]*\.secret_capture = custom_provider_capability_available,[\s\S]*\.model_test = custom_provider_capability_available/,
  );
  assert.doesNotMatch(settings, /CUSTOM_PROVIDER_SETTINGS_ENABLED/);
  assert.match(windowsBringup, /test-custom-provider-readiness-windows\.mjs/);
  assert.match(identity, /pub fn customProviderCredentialService/);
  assert.doesNotMatch(
    control,
    /pub fn selectModelsDefault|reconcileModelsDefault|beginDefaultExecutionReplacement/,
  );
  assert.match(control, /rememberTaskModelPreference/);
  assert.match(control, /custom_providers\.rememberPreference/);
  assert.match(control, /schedule\.prepareCredentialRedaction/);
  assert.match(control, /schedule\.prepareCredentialRelease/);
  assert.match(app, /models_platform_binding\.Adapter\.init/);
  assert.match(app, /models_management\.start\(/);
  assert.doesNotMatch(app, /startWithAccountUnavailable/);
  assert.match(modelsCoordinator, /control_ports\.ModelsManagement/);
  assert.doesNotMatch(
    modelsCoordinator,
    /AccountExecutionHandoff|OwnedSourceCandidate|ModelView|ModelMetadata/,
  );
});

test("named module roots exist and lower owners cannot import composition", () => {
  for (const path of [
    "src/app.zig",
    "src/product/account.zig",
    "src/product/models.zig",
    "src/product/mcp.zig",
    "src/product/skill.zig",
    "src/product/task.zig",
    "src/product/schedule.zig",
    "src/product/workspace.zig",
    "src/agent.zig",
    "src/product/control.zig",
    "src/bridge.zig",
  ]) {
    assert.equal(existsSync(new URL(path, root)), true, `${path} must exist`);
  }
  assert.equal(existsSync(new URL("src/agentcore.zig", root)), false);
  assert.equal(existsSync(new URL("src/agentcore/", root)), false);
  assert.equal(existsSync(new URL("src/account.zig", root)), false);
  assert.equal(existsSync(new URL("src/account/", root)), false);
  assert.equal(existsSync(new URL("src/storage.zig", root)), false);
  assert.equal(existsSync(new URL("src/storage/", root)), false);
  assert.equal(existsSync(new URL("src/product/execution/", root)), false);
  assert.equal(
    existsSync(new URL("src/product/control/runtime.zig", root)),
    true,
  );
  assert.equal(
    existsSync(new URL("src/product/control/executor.zig", root)),
    true,
  );
  assert.equal(
    existsSync(new URL("src/product/control/file_preview.zig", root)),
    true,
  );
  assert.equal(
    existsSync(new URL("src/product/workspace/view.zig", root)),
    true,
  );
  assert.equal(
    existsSync(new URL("src/product/workspace/automatic_root.zig", root)),
    true,
  );
  assert.equal(
    existsSync(new URL("src/product/workspace/configuration.zig", root)),
    true,
  );
  assert.equal(
    existsSync(new URL("src/product/control/automatic_workspace.zig", root)),
    false,
  );
  assert.equal(
    existsSync(new URL("src/product/schedule/state.zig", root)),
    true,
  );
  assert.equal(
    existsSync(new URL("src/product/schedule/persistence.zig", root)),
    true,
  );
  assert.equal(
    existsSync(new URL("src/product/schedule/runtime.zig", root)),
    true,
  );
  assert.equal(
    existsSync(new URL("src/product/schedule/view.zig", root)),
    true,
  );
  assert.equal(
    existsSync(new URL("src/product/workspace/runtime.zig", root)),
    true,
  );
  assert.equal(
    existsSync(new URL("src/product/control/execution_state.zig", root)),
    true,
  );
  assert.equal(
    existsSync(new URL("src/product/control/schedule.zig", root)),
    false,
  );
  assert.equal(
    existsSync(new URL("tests/product/control_lifecycle_test.zig", root)),
    true,
  );
  assert.equal(existsSync(new URL("src/workbench.zig", root)), false);
  assert.equal(
    existsSync(new URL("src/workbench/projection.zig", root)),
    false,
  );
  assert.equal(existsSync(new URL("src/workbench/executor.zig", root)), false);
  assert.equal(
    existsSync(new URL("src/workbench/file_preview.zig", root)),
    false,
  );
  assert.equal(
    existsSync(new URL("src/workbench/scheduled_tasks.zig", root)),
    false,
  );
  assert.equal(
    existsSync(new URL("src/workbench/scheduled_task_persistence.zig", root)),
    false,
  );
  assert.equal(existsSync(new URL("src/workbench/", root)), false);
  assert.equal(
    existsSync(new URL("tests/workbench/executor_lifecycle_test.zig", root)),
    false,
  );
  assert.equal(
    existsSync(new URL("src/workbench/mcp_configuration.zig", root)),
    false,
  );
  assert.equal(existsSync(new URL("src/workbench/testdata/", root)), false);
  assert.equal(
    existsSync(new URL("src/workbench/catalog_snapshot.zig", root)),
    false,
  );
  assert.equal(
    existsSync(new URL("src/workbench/skill_package.zig", root)),
    false,
  );
  assert.equal(
    existsSync(new URL("src/workbench/skill_enablement.zig", root)),
    false,
  );
  assert.equal(
    existsSync(new URL("src/workbench/skill_management.zig", root)),
    false,
  );
  for (const path of [
    "src/workbench/task_persistence.zig",
    "src/workbench/checkpoint_record.zig",
    "src/workbench/checkpoint_store.zig",
    "src/workbench/owned_task_execution.zig",
    "src/workbench/task_runtime.zig",
    "src/workbench/task_deletion.zig",
    "src/workbench/task_recovery.zig",
    "src/workbench/task_recovery_job.zig",
  ]) {
    assert.equal(existsSync(new URL(path, root)), false, `${path} is obsolete`);
  }
  const buildSource = read("build.zig");
  assert.match(buildSource, /src\/product\/account\.zig/);
  assert.match(buildSource, /src\/product\/account\/contract\.zig/);
  assert.match(buildSource, /src\/product\/mcp\.zig/);
  assert.match(buildSource, /src\/product\/mcp\/configuration\.zig/);
  assert.match(buildSource, /src\/product\/mcp\/state\.zig/);
  assert.match(buildSource, /src\/product\/skill\.zig/);
  assert.match(buildSource, /src\/product\/skill\/catalog\.zig/);
  assert.match(buildSource, /src\/product\/task\.zig/);
  assert.match(buildSource, /src\/product\/task\/persistence\.zig/);
  assert.match(buildSource, /src\/product\/task\/runtime\.zig/);
  assert.match(buildSource, /src\/product\/schedule\.zig/);
  assert.match(buildSource, /src\/product\/schedule\/state\.zig/);
  assert.match(buildSource, /src\/product\/schedule\/runtime\.zig/);
  assert.match(buildSource, /src\/product\/schedule\/view\.zig/);
  assert.match(buildSource, /src\/product\/schedule\/persistence\.zig/);
  assert.match(buildSource, /src\/product\/workspace\/view\.zig/);
  assert.match(buildSource, /src\/product\/workspace\/automatic_root\.zig/);
  assert.doesNotMatch(
    buildSource,
    /src\/product\/control\/automatic_workspace\.zig|product_control_automatic_workspace/,
  );
  assert.doesNotMatch(buildSource, /src\/account(?:\.zig|\/)/);
  assert.doesNotMatch(buildSource, /src\/workbench\/mcp_configuration\.zig/);
  assert.doesNotMatch(buildSource, /src\/workbench\/catalog_snapshot\.zig/);
  assert.doesNotMatch(
    buildSource,
    /workbench_scheduled_tasks|workbench_scheduled_task_persistence/,
  );
  assert.doesNotMatch(
    buildSource,
    /workbench_automatic_workspace_allocator|src\/workbench\/automatic_workspace_allocator\.zig/,
  );
  assert.doesNotMatch(
    buildSource,
    /src\/workbench\/(?:task_persistence|checkpoint_record|checkpoint_store|owned_task_execution|task_runtime|task_deletion|task_recovery|task_recovery_job)\.zig/,
  );
  assert.match(buildSource, /addImport\("metawork_account", account\)/);
  assert.match(
    buildSource,
    /addImport\("metawork_account_contract", account_contract\)/,
  );

  const main = read("src/main.zig");
  assert.match(main, /@import\("metawork_app"\)/);
  assert.doesNotMatch(
    main,
    /@import\("(?:metawork_agent|metawork_product_control|metawork_bridge)"\)/,
  );

  const appSource = ["src/app.zig", ...zigFiles("src/app/")]
    .map(read)
    .join("\n");
  for (const name of [
    "metawork_agent",
    "metawork_product_control",
    "metawork_bridge",
    "metawork_automation",
  ]) {
    assert.match(appSource, new RegExp(`@import\\(\\"${name}\\"\\)`));
  }

  assertNoImports(zigFiles("src/agent/"), [
    "metawork_app",
    "metawork_product_control",
    "metawork_bridge",
    "metawork_account",
  ]);
  assertNoImports(zigFiles("src/product/account/"), [
    "metawork_app",
    "metawork_product_control",
    "metawork_bridge",
    "metawork_agent",
    "metask_agentcore",
  ]);
  assertNoImports(zigFiles("src/product/mcp/"), [
    "metawork_app",
    "metawork_product_control",
    "metawork_bridge",
    "metawork_account",
    "metask_agentcore",
    "native_sdk",
  ]);
  assertNoImports(zigFiles("src/product/skill/"), [
    "metawork_app",
    "metawork_product_control",
    "metawork_bridge",
    "metawork_account",
    "metask_agentcore",
    "native_sdk",
  ]);
  assertNoImports(zigFiles("src/product/task/"), [
    "metawork_app",
    "metawork_product_control",
    "metawork_bridge",
    "metawork_account",
    "metask_agentcore",
    "native_sdk",
  ]);
  assertNoImports(zigFiles("src/product/schedule/"), [
    "metawork_app",
    "metawork_product_control",
    "metawork_bridge",
    "metawork_account",
    "metawork_agent",
    "metawork_product_task",
    "metawork_product_skill",
    "metawork_product_mcp",
    "metask_agentcore",
    "native_sdk",
  ]);
  assertNoImports(zigFiles("src/product/workspace/"), [
    "metawork_app",
    "metawork_product_control",
    "metawork_bridge",
    "metawork_account",
    "metawork_agent",
    "metawork_product_task",
    "metawork_product_skill",
    "metawork_product_mcp",
    "metawork_product_schedule",
    "metask_agentcore",
    "native_sdk",
  ]);
  assertNoImports(zigFiles("src/bridge/"), [
    "metawork_app",
    "metask_agentcore",
  ]);

  for (const file of [
    "src/product/account.zig",
    "src/agent.zig",
    "src/product/control.zig",
    "src/bridge.zig",
  ]) {
    assert.doesNotMatch(
      read(file),
      /pub const \w+\s*=\s*@import\(/,
      `${file} exposes an implementation module`,
    );
  }
});

test("Foundation members depend only on std, Foundation members and registered third-party C", () => {
  const build = read("build.zig");
  const sources = moduleRootSources(build);
  const members = [...sources]
    .filter(([, path]) => path.startsWith(foundationRoot))
    .map(([name]) => name)
    .sort();
  assert.deepEqual(
    members,
    [...foundationContracts, ...foundationEngines].sort(),
    "every Foundation member is classified as a contract or an engine",
  );
  for (const edge of moduleImportEdges(build)) {
    if (!members.includes(edge.owner)) continue;
    const target = sources.get(edge.target) ?? "";
    assert.ok(
      !/^src\/(app|product|agent|bridge)[/.]/.test(target),
      `${edge.owner} imports ${edge.target} rooted at ${target}`,
    );
  }
  for (const name of [
    "metawork_app",
    "metawork_agent",
    "metawork_bridge",
    "metawork_product_control",
    "metawork_product_inbox",
  ])
    assert.ok(
      foundationForbiddenModules.has(name),
      `${name} must be a forbidden Foundation import`,
    );

  const files = zigFiles(foundationRoot);
  assert.ok(files.length > 0, "src/foundation/ must hold members");
  for (const file of files)
    assert.deepEqual(foundationImportViolations(file, read(file)), []);

  // Named imports: std, builtin and Foundation members. No business owner, no
  // Native SDK and no platform framework.
  for (const file of files)
    assert.deepEqual(
      foundationNamedImportViolations(read(file), [
        ...members,
        ...(foundationBuildOptions.get(file) ?? []),
      ]),
      [],
      `${file} imports an unexpected module`,
    );

  // Third-party C stays in the files registered for it, so no contract and no
  // other service reaches SQLite.
  assert.deepEqual(
    files
      .filter((file) => /@cImport|@cInclude|\bsqlite3/.test(read(file)))
      .sort(),
    [...foundationCFiles].sort(),
  );
});

test("Foundation families keep relative imports home and publish no root or forwarding file", () => {
  const files = zigFiles(foundationRoot);
  assert.equal(existsSync(new URL("src/foundation.zig", root)), false);
  assert.deepEqual(foundationRootFileViolations(files), []);
  for (const file of files) {
    const source = read(file);
    assert.deepEqual(foundationRelativeImportViolations(file, source), []);
    assert.deepEqual(foundationForwardingViolations(source), [], file);
  }
  assert.deepEqual(
    foundationEngineImportViolations(read("build.zig"), foundationEngines),
    [],
  );
});

/**
 * The image metadata reader reads the slice it is given and nothing else:
 * no allocator, no heap and no file-level mutable state. Zig allocates only
 * through an allocator, so this and read's one-parameter signature mean
 * reading metadata never allocates. Comments are ignored.
 */
function imageMetadataAllocationViolations(source) {
  const code = source.replace(/\/\/.*$/gm, "");
  return [
    /\bAllocator\b/,
    /\ballocator\b/,
    /\bstd\.heap\b/,
    /\balloc\w*\(/,
    /^(?:pub )?var /m,
  ]
    .filter((pattern) => pattern.test(code))
    .map(String);
}

test("the image metadata reader never allocates or keeps state", () => {
  assert.deepEqual(
    imageMetadataAllocationViolations(
      read("src/foundation/image/metadata.zig"),
    ),
    [],
  );
  for (const source of [
    "fn f(allocator: std.mem.Allocator) void {}",
    "const a = std.heap.page_allocator;",
    "const bytes = try gpa.alloc(u8, 4);",
    "var cache: [64]u8 = undefined;",
  ])
    assert.equal(
      imageMetadataAllocationViolations(source).length > 0,
      true,
      `the rule must reject ${source}`,
    );
  assert.deepEqual(
    imageMetadataAllocationViolations(
      '// no allocator here\nconst std = @import("std");\nfn f() void {\n    var x: u8 = 0;\n    _ = &x;\n}',
    ),
    [],
  );
});

/** Module names the image family no longer has. */
const retiredImageModules = [
  "image_container",
  "image_png",
  "metawork_image_container",
  "metawork_image_scale",
  "metawork_image_orient",
  "metawork_image_png",
  "metawork_image_jpeg",
];

test("the image family keeps its retired roots and module names out", () => {
  assert.equal(existsSync(new URL("src/image/", root)), false);
  for (const file of [
    "container.zig",
    "scale.zig",
    "orient.zig",
    "png.zig",
    "jpeg.zig",
  ])
    assert.equal(
      existsSync(new URL(`src/foundation/image/${file}`, root)),
      false,
      file,
    );
  const build = read("build.zig");
  assert.doesNotMatch(build, /src\/image\//);
  for (const name of retiredImageModules)
    assert.equal(build.includes(`"${name}"`), false, name);
  for (const file of [...zigFiles("src/"), ...zigFiles("tests/")])
    for (const name of retiredImageModules)
      assert.equal(
        read(file).includes(`@import("${name}")`),
        false,
        `${file} imports ${name}`,
      );
});

/**
 * The image family is reached only through its build modules. In particular
 * the PNG and JPEG encoders are private files of the encode module: no file
 * outside the family imports a family file by relative path.
 */
function imageRelativeImportViolations(file, source) {
  if (file.startsWith("src/foundation/image/")) return [];
  return [...source.matchAll(/@import\("([^"]+\.zig)"\)/g)]
    .map(([, name]) => name)
    .filter((name) =>
      resolveImportPath(file, name).startsWith("src/foundation/image/"),
    );
}

test("the image family is reached only through its build modules", () => {
  for (const file of [...zigFiles("src/"), ...zigFiles("tests/")])
    assert.deepEqual(imageRelativeImportViolations(file, read(file)), [], file);
  for (const [file, source] of [
    ["src/app.zig", 'const png = @import("foundation/image/encode/png.zig");'],
    [
      "src/product/attachment/image.zig",
      'const jpeg = @import("../../foundation/image/encode/jpeg.zig");',
    ],
    [
      "tests/integration/x.zig",
      'const p = @import("../../src/foundation/image/pixels.zig");',
    ],
  ])
    assert.equal(
      imageRelativeImportViolations(file, source).length,
      1,
      `the rule must reject ${source} in ${file}`,
    );
  assert.deepEqual(
    imageRelativeImportViolations(
      "src/foundation/image/encode.zig",
      'const png = @import("encode/png.zig");',
    ),
    [],
  );
});

test("the Foundation family rules reject synthetic violations", () => {
  for (const [file, source] of [
    [
      "src/foundation/oauth/mechanics.zig",
      'const c = @import("../http/contract.zig");',
    ],
    [
      "src/foundation/oauth/mechanics.zig",
      'const s = @import("../select_start.zig");',
    ],
    [
      "src/foundation/select_start.zig",
      'const m = @import("oauth/mechanics.zig");',
    ],
    [
      "src/foundation/http/transport.zig",
      'const a = @import("../../app/mcp_oauth.zig");',
    ],
  ])
    assert.equal(
      foundationRelativeImportViolations(file, source).length,
      1,
      `the rule must reject ${source} in ${file}`,
    );
  assert.deepEqual(
    foundationRelativeImportViolations(
      "src/foundation/http/transport.zig",
      'const p = @import("idle_probe.zig");\nconst t = @import("transport_test.zig");',
    ),
    [],
  );
  assert.deepEqual(
    foundationRelativeImportViolations(
      "src/foundation/select_start.zig",
      'const t = @import("select_start_test.zig");',
    ),
    [],
  );

  assert.deepEqual(
    foundationRootFileViolations([
      "src/foundation/http/contract.zig",
      "src/foundation/http.zig",
    ]),
    ["src/foundation/http.zig"],
  );
  assert.deepEqual(
    foundationRootFileViolations([
      "src/foundation.zig",
      "src/foundation/select_start.zig",
    ]),
    ["src/foundation.zig"],
  );
  assert.deepEqual(
    foundationRootFileViolations([
      "src/foundation/select_start.zig",
      "src/foundation/http/contract.zig",
      "src/foundation/oauth/mechanics.zig",
    ]),
    [],
  );

  for (const source of [
    'pub const transport = @import("metawork_http_transport");',
    'const contract = @import("metawork_http_contract");\npub const Error = contract.Error;',
    'pub usingnamespace @import("idle_probe.zig");',
  ])
    assert.equal(
      foundationForwardingViolations(source).length,
      1,
      `the rule must reject ${source}`,
    );
  assert.deepEqual(
    foundationForwardingViolations(
      'const probe = @import("idle_probe.zig");\npub const ProbeOutcome = probe.Outcome;\nconst contract = @import("metawork_http_contract");\npub fn failure() contract.Failure {}',
    ),
    [],
  );

  const modules = [
    ["app", "src/app.zig"],
    ["mcp_oauth", "src/app/mcp_oauth.zig"],
    ["account_loopback", "src/product/account/loopback.zig"],
    ["metawork_oauth_mechanics", "src/foundation/oauth/mechanics.zig"],
    [
      "metawork_oauth_loopback_transport",
      "src/foundation/oauth/loopback_transport.zig",
    ],
    ["metawork_select_start", "src/foundation/select_start.zig"],
  ]
    .map(
      ([name, path]) =>
        `const ${name} = b.createModule(.{ .root_source_file = b.path("${path}") });`,
    )
    .join("\n");
  const legal = [
    'app.addImport("metawork_oauth_loopback_transport", metawork_oauth_loopback_transport);',
    'mcp_oauth.addImport("metawork_oauth_loopback_transport", metawork_oauth_loopback_transport);',
    'metawork_oauth_loopback_transport.addImport("metawork_select_start", metawork_select_start);',
    'account_loopback.addImport("metawork_oauth_mechanics", metawork_oauth_mechanics);',
  ].join("\n");
  assert.deepEqual(
    foundationEngineImportViolations(`${modules}\n${legal}`, foundationEngines),
    [],
  );
  for (const edge of [
    'account_loopback.addImport("metawork_oauth_loopback_transport", metawork_oauth_loopback_transport);',
    'metawork_oauth_mechanics.addImport("metawork_select_start", metawork_select_start);',
  ])
    assert.equal(
      foundationEngineImportViolations(
        `${modules}\n${legal}\n${edge}`,
        foundationEngines,
      ).length,
      1,
      `the rule must reject ${edge}`,
    );
});

test("the Foundation import rule rejects owner modules and escaping relative imports", () => {
  const member = "src/foundation/http/transport.zig";
  for (const source of [
    'const a = @import("metawork_product_control");',
    'const a = @import("metawork_product_inbox");',
    'const a = @import("metawork_agent");',
    'const a = @import("metawork_bridge");',
    'const a = @import("metawork_app");',
    'const a = @import("metask_agentcore");',
    'const a = @import("../../product/inbox.zig");',
    'const a = @import("../../app/mcp_oauth.zig");',
  ])
    assert.equal(
      foundationImportViolations(member, source).length,
      1,
      `the rule must reject ${source}`,
    );
  assert.deepEqual(
    foundationImportViolations(
      member,
      'const std = @import("std");\nconst memory = @import("metawork_http_contract");\nconst probe = @import("idle_probe.zig");',
    ),
    [],
  );

  const storage = "src/foundation/storage/sqlite.zig";
  for (const source of [
    'const a = @import("metawork_product_control");',
    'const a = @import("../../app/history_store.zig");',
    'const a = @import("../../product/control/persistence/schema.zig");',
  ])
    assert.equal(
      foundationImportViolations(storage, source).length,
      1,
      `the rule must reject ${source} in ${storage}`,
    );
  const members = [...foundationContracts, ...foundationEngines];
  for (const name of [
    "metawork_product_control",
    "metawork_app",
    "metawork_automation",
    "metawork_app_identity",
    "image_container",
    "native_sdk",
    "metask_agentcore",
  ])
    assert.equal(
      foundationNamedImportViolations(`const a = @import("${name}");`, members)
        .length,
      1,
      `the named import rule must reject ${name}`,
    );
  const legal =
    'const std = @import("std");\nconst builtin = @import("builtin");\nconst sql = @import("metawork_storage_sql");\nconst backend = @import("sqlite/connection.zig");';
  assert.deepEqual(foundationImportViolations(storage, legal), []);
  assert.deepEqual(foundationNamedImportViolations(legal, members), []);
});

test("the Foundation storage family keeps SQLite in its backend and its backend in Application", () => {
  const build = read("build.zig");
  const packageManifest = read("build.zig.zon");
  const appManifest = read("app.zon");

  for (const file of zigFiles("src/").filter(
    (file) => !file.startsWith(foundationRoot),
  ))
    assert.deepEqual(storageBypassViolations(file, read(file)), [], file);
  // The backend reaches the contract through its one named module.
  for (const file of zigFiles("src/foundation/storage/"))
    assert.doesNotMatch(
      read(file),
      /@import\("(?:storage\/|\.\.\/)?sql\.zig"\)/,
    );

  const sources = moduleRootSources(build);
  assert.deepEqual(
    [...sources]
      .filter(([, path]) => path === "src/foundation/storage/sql.zig")
      .map(([name]) => name),
    ["metawork_storage_sql"],
  );
  const contractEdges = [
    ...build.matchAll(
      /\b([A-Za-z_]\w*)\.addImport\("metawork_storage_sql",\s*([^)]*)\)/g,
    ),
  ];
  assert.ok(contractEdges.length > 0);
  for (const [, owner, target] of contractEdges)
    assert.match(
      target.trim(),
      /^(?:test_modules\.)?metawork_storage_sql$/,
      `${owner} must receive the one SQL contract module`,
    );

  assert.match(build, /const sqlite = b\.dependency\("sqlite", \.\{\}\);/);
  assert.match(
    build,
    /metawork_storage_sqlite\.addIncludePath\(sqlite\.path\("\."\)\);/,
  );
  assert.match(build, /metawork_storage_sqlite\.addCSourceFile\(/);
  // Only the backend compiles SQLite; the opt-in primitives probe measures the
  // engine directly and never joins the app or the default test graph.
  for (const [, owner] of build.matchAll(
    /\b([A-Za-z_]\w*)\.add(?:IncludePath|CSourceFile)\((?:(?!\);)[\s\S]){0,120}sqlite/g,
  ))
    assert.ok(
      ["metawork_storage_sqlite", "sqlite_a_primitives_module"].includes(owner),
      `${owner} must not compile SQLite`,
    );
  assert.doesNotMatch(build, /\.addImport\(\s*"metawork[_-]storage"/);
  assert.match(build, /"test-storage"/);
  assert.match(
    packageManifest,
    /\.sqlite = \.\{[\s\S]*?\.url = "https:\/\/www\.sqlite\.org\/\d{4}\/sqlite-amalgamation-\d+\.zip",[\s\S]*?\.hash = "[^"]+",[\s\S]*?\}/,
  );
  assert.doesNotMatch(packageManifest, /latest/i);
  assert.doesNotMatch(appManifest, /"sqlite"/);
});

test("the Foundation storage rules reject synthetic violations", () => {
  const cImport = 'const c = @cImport({\n    @cInclude("sqlite3.h");\n});';
  for (const [file, source] of [
    ["src/foundation/http/transport.zig", cImport],
    ["src/foundation/storage/conformance.zig", cImport],
    ["src/foundation/storage/sql.zig", cImport],
    ["src/foundation/storage/sql.zig", "statement: ?*c.sqlite3_stmt,"],
  ])
    assert.deepEqual(
      foundationCViolations(file, source),
      [file],
      `the rule must reject ${source} in ${file}`,
    );
  assert.deepEqual(
    foundationCViolations(
      "src/foundation/storage/sqlite/connection.zig",
      cImport,
    ),
    [],
  );

  for (const [file, source] of [
    [
      "src/product/control/persistence/schema.zig",
      'const sqlite = @import("metawork_storage_sqlite");',
    ],
    ["src/product/task/persistence.zig", cImport],
    ["src/agent/session.zig", "_ = c.sqlite3_open_v2;"],
    [
      "src/app/history_store.zig",
      'const sqlite = @import("../foundation/storage/sqlite.zig");',
    ],
    [
      "src/app/history_store.zig",
      'const storage = @import("metawork_storage");',
    ],
  ])
    assert.equal(
      storageBypassViolations(file, source).length,
      1,
      `the rule must reject ${source} in ${file}`,
    );
  assert.deepEqual(
    storageBypassViolations(
      "src/app/history_store.zig",
      'const sql = @import("metawork_storage_sql");\nconst sqlite = @import("metawork_storage_sqlite");',
    ),
    [],
  );
  assert.deepEqual(
    storageBypassViolations(
      "src/product/control/persistence/schema.zig",
      'pub const sql = @import("metawork_storage_sql");',
    ),
    [],
  );

  const modules = [
    ["app", "src/app.zig"],
    [
      "product_control_history_schema",
      "src/product/control/persistence/schema.zig",
    ],
    ["metawork_storage_sql", "src/foundation/storage/sql.zig"],
    ["metawork_storage_sqlite", "src/foundation/storage/sqlite.zig"],
  ]
    .map(
      ([name, path]) =>
        `const ${name} = b.createModule(.{ .root_source_file = b.path("${path}") });`,
    )
    .join("\n");
  const legal = [
    'app.addImport("metawork_storage_sqlite", metawork_storage_sqlite);',
    'app.addImport("metawork_storage_sql", metawork_storage_sql);',
    'metawork_storage_sqlite.addImport("metawork_storage_sql", metawork_storage_sql);',
    'product_control_history_schema.addImport("metawork_storage_sql", metawork_storage_sql);',
  ].join("\n");
  assert.deepEqual(
    foundationEngineImportViolations(`${modules}\n${legal}`, foundationEngines),
    [],
  );
  for (const edge of [
    'product_control_history_schema.addImport("metawork_storage_sqlite", metawork_storage_sqlite);',
    'metawork_storage_sql.addImport("metawork_storage_sqlite", metawork_storage_sqlite);',
  ])
    assert.equal(
      foundationEngineImportViolations(
        `${modules}\n${legal}\n${edge}`,
        foundationEngines,
      ).length,
      1,
      `the rule must reject ${edge}`,
    );
});

test("Product Control is the only composition owner identity", () => {
  const build = read("build.zig");
  const control = read("src/product/control.zig");
  const runtime = read("src/product/control/runtime.zig");
  const accountProjection = read("src/product/control/account_projection.zig");
  const executionState = read("src/product/control/execution_state.zig");
  const ports = read("src/product/control/ports.zig");
  const executor = read("src/product/control/executor.zig");
  const filePreview = read("src/product/control/file_preview.zig");
  const source = [...zigFiles("src/"), ...zigFiles("tests/")]
    .map(read)
    .join("\n");

  assert.match(build, /src\/product\/control\.zig/);
  assert.match(build, /src\/product\/control\/runtime\.zig/);
  assert.match(build, /src\/product\/control\/account_projection\.zig/);
  assert.match(build, /src\/product\/control\/execution_state\.zig/);
  assert.match(build, /src\/product\/models\.zig/);
  assert.match(build, /src\/product\/models\/contract\.zig/);
  assert.match(build, /src\/product\/models\/providers\.zig/);
  assert.match(build, /src\/product\/models\/runtime\.zig/);
  assert.match(build, /src\/product\/control\/executor\.zig/);
  assert.match(build, /src\/product\/control\/file_preview\.zig/);
  assert.match(build, /src\/product\/schedule\.zig/);
  assert.match(build, /src\/product\/schedule\/runtime\.zig/);
  assert.match(build, /src\/product\/schedule\/view\.zig/);
  assert.match(build, /metawork_product_control/);
  assert.match(build, /product_control_executor/);
  assert.match(build, /product_control_account_projection/);
  assert.match(build, /product_control_execution_state/);
  assert.match(build, /metawork_product_models_contract/);
  assert.match(build, /metawork_product_models/);
  assert.match(build, /product_models_runtime/);
  assert.match(build, /product_control_file_preview/);
  assert.match(build, /metawork_product_schedule/);
  assert.match(build, /product_schedule_runtime/);
  assert.match(control, /pub const Runtime = runtime_impl\.Runtime/);
  assert.match(runtime, /pub const Runtime = struct/);
  assert.match(runtime, /@import\("product_control_account_projection"\)/);
  assert.match(runtime, /@import\("product_control_execution_state"\)/);
  assert.match(runtime, /account_projection: account_projection\.Projection/);
  assert.match(runtime, /execution_generations: execution_state\.Generations/);
  assert.match(accountProjection, /@import\("metawork_account_contract"\)/);
  assert.doesNotMatch(accountProjection, /metawork_product_models/);
  assert.match(accountProjection, /pub const Projection = struct/);
  assert.doesNotMatch(
    accountProjection,
    /authority_protocol|metask_source_generation|catalog_state|selected_model/,
  );
  assert.doesNotMatch(
    executionState,
    /metawork_account_contract|AccountProjection|AccountFact|AccountView|account_id|catalog_generation|selected_model/,
  );
  assert.match(executionState, /pub const Generations = struct/);
  assert.doesNotMatch(
    executionState,
    /OwnedConfig|ActiveExecution|api_key|prepareInstall|prepareClear/,
  );
  assertNoImports(
    ["src/product/control/execution_state.zig"],
    [
      "metawork_product_control",
      "metawork_product_task",
      "metawork_product_skill",
      "metawork_product_mcp",
      "metawork_product_schedule",
      "metawork_product_workspace",
      "metawork_account_contract",
      "metawork_agent",
      "metawork_app",
      "metawork_bridge",
      "metask_agentcore",
      "native_sdk",
    ],
  );
  assertNoImports(
    ["src/product/control/account_projection.zig"],
    [
      "metawork_product_control",
      "metawork_product_task",
      "metawork_product_skill",
      "metawork_product_mcp",
      "metawork_product_schedule",
      "metawork_product_workspace",
      "metawork_agent",
      "metawork_app",
      "metawork_bridge",
      "metask_agentcore",
      "native_sdk",
    ],
  );
  assert.doesNotMatch(
    executionState,
    /std\.Thread|product_control_executor|rawState|rawExecution|\*Runtime|\*Control/,
  );
  assert.doesNotMatch(
    runtime,
    /const AccountProjection = struct|const ActiveExecution = struct|const ReplacementKind = enum|const RedactionPreparation = union|custom_execution_binding:|execution_replacement:|execution_redaction_preparation:/,
  );
  assert.doesNotMatch(runtime, /pub const PreparedCustomProviderBinding/);
  assert.doesNotMatch(
    ports,
    /PreparedCustomProviderBinding|execution_state\.State|AccountProjection|ActiveExecution/,
  );
  assert.doesNotMatch(
    control,
    /execution_state|AccountProjection|ActiveExecution/,
  );
  assert.doesNotMatch(runtime, /\bworkbench(?:\b|_)/);
  assert.doesNotMatch(build, /metawork_workbench|workbench_projection/);
  assert.doesNotMatch(
    source,
    /@import\("metawork_workbench"\)|@import\("workbench_projection"\)/,
  );
  assert.doesNotMatch(
    source,
    /pub const Workbench\s*=|pub const Workbench = struct/,
  );
  assert.doesNotMatch(build, /workbench_contract_fixture/);
  assert.doesNotMatch(
    build,
    /src\/workbench\/(?:executor|file_preview)\.zig|workbench_executor/,
  );
  assert.match(filePreview, /pub const Executor = struct/);
  assert.match(filePreview, /context: \*anyopaque/);
  assert.match(filePreview, /enqueue_fn:/);
  assert.doesNotMatch(
    filePreview,
    /@import\("product_control_executor"\)|\*Runtime|\*Control|std\.Thread/,
  );
  const job = executor.match(/pub const Job = struct \{([\s\S]*?)\n\};/)?.[1];
  assert.ok(job, "executor Job must remain inspectable");
  assert.doesNotMatch(job, /Runtime|Control|Application|App|Task|Skill|Mcp/);
  assert.doesNotMatch(
    executor,
    /@import\("(?:metawork_product_control|metawork_app)"\)|\*Runtime|\*Control/,
  );
});

test("Product Schedule owns its aggregate state and persistence", () => {
  const build = read("build.zig");
  const control = read("src/product/control.zig");
  const runtime = read("src/product/control/runtime.zig");
  const lifecycle = read("src/product/control/lifecycle.zig");
  const executionState = read("src/product/control/execution_state.zig");
  const scheduleRoot = read("src/product/schedule.zig");
  const scheduleRuntime = read("src/product/schedule/runtime.zig");
  const scheduleState = read("src/product/schedule/state.zig");
  const scheduleView = read("src/product/schedule/view.zig");
  const persistence = read("src/product/schedule/persistence.zig");
  const stores = read("src/app/stores.zig");
  const ports = read("src/product/control/ports.zig");
  const accountCoordinator = read("src/app/account_coordinator.zig");
  const taskRuntime = read("src/product/task/runtime.zig");

  assert.match(runtime, /@import\("metawork_product_schedule"\)/);
  assert.doesNotMatch(
    runtime,
    /\b(?:input_continuation_schedule_gate|completion_confirmation_failed_task)\b/,
  );
  assert.doesNotMatch(
    runtime,
    /product_schedule_(?:state|persistence|runtime)/,
  );
  assert.match(scheduleRoot, /pub const Runtime = runtime_impl\.Runtime/);
  assert.match(scheduleRuntime, /@import\("product_schedule_state"\)/);
  assert.match(scheduleRuntime, /@import\("product_schedule_persistence"\)/);
  assert.match(scheduleRuntime, /@import\("product_schedule_view"\)/);
  assert.match(scheduleView, /@import\("product_schedule_state"\)/);
  assert.match(persistence, /@import\("product_schedule_state"\)/);
  assert.match(persistence, /@import\("config_file"\)/);
  assert.doesNotMatch(persistence, /deleteFile\(\s*self\.io,\s*file_name\s*\)/);
  assert.match(stores, /@import\("product_schedule_persistence"\)/);
  assert.doesNotMatch(
    control,
    /ScheduledTaskFileStore|scheduled_task_store_max_bytes|product_schedule_persistence/,
  );
  assert.doesNotMatch(
    `${scheduleRoot}\n${scheduleRuntime}\n${scheduleState}\n${scheduleView}\n${persistence}`,
    /@import\("(?:metawork_app|metawork_bridge|metawork_agent|metawork_product_task|metawork_product_skill|metawork_product_mcp)"\)|std\.Thread/,
  );
  assert.doesNotMatch(
    build,
    /workbench_scheduled_tasks|workbench_scheduled_task_persistence|metawork-scheduled-task-persistence/,
  );
  assert.doesNotMatch(runtime, /scheduled_tasks_impl|\.scheduled_tasks\b/);
  assert.doesNotMatch(
    runtime,
    /ItemView|forEachView|plannedAtUnixSeconds|nextRunAtUnixSeconds|titleRedacted|previousTaskId|beginOccurrence|finishSubmitted|finishRejectedNoFail|nextPendingCompletion|finishCompletionNoFail|dueNow|validateManual/,
  );
  assert.doesNotMatch(
    scheduleRoot,
    /ItemView|forEachView|OccurrenceSource|OccurrenceTaskOutcome|Claim|BeginOutcome|PendingCompletion|pub const Due/,
  );
  assert.match(scheduleRuntime, /pub const TaskEffects = struct/);
  assert.match(scheduleRuntime, /context: \*anyopaque/);
  assert.match(scheduleRuntime, /pub fn runNow/);
  assert.match(scheduleRuntime, /pub fn onTimer/);
  assert.match(scheduleRuntime, /pub fn reconcileNoFail/);
  assert.match(scheduleView, /pub const TextProjection = struct/);
  assert.match(scheduleView, /pub fn writeProjection/);
  assert.match(
    scheduleRuntime,
    /fn commitCandidate[\s\S]*?redactStore[\s\S]*?redaction\.contains/,
  );
  assert.match(runtime, /schedule\.prepareCredentialRedaction/);
  assert.match(runtime, /schedule\.runNow/);
  assert.match(lifecycle, /schedule\.onTimer/);
  assert.match(lifecycle, /schedule\.reconcileNoFail/);
  assert.match(runtime, /product_schedule\.TaskEffects/);
  assert.match(runtime, /schedule\.writeProjection/);
  assert.match(runtime, /prepareTaskCredential/);
  assert.match(runtime, /schedule\.prepareCredentialRelease/);
  assert.doesNotMatch(
    executionState,
    /consumeInstallPreparation|consumeClearPreparation/,
  );
  assert.match(runtime, /redactWithExecutionCredentialsNoFail/);
  assert.match(taskRuntime, /pub fn redactWithExecutionCredentialsNoFail/);
  assert.match(ports, /pub const AccountCommitSink = struct/);
  assert.match(ports, /commit_fn:/);
  assert.doesNotMatch(
    ports,
    /prepareMetaskExecutionCandidate|prepareMetaskExecutionClear|finalizeMetaskStageNoFail|abortMetaskStageNoFail/,
  );
  assert.doesNotMatch(
    accountCoordinator,
    /prepareExecutionInstall|prepareExecutionClear/,
  );
});

test("Product Workspace owns the bounded registry without owning the shared commit", () => {
  const build = read("build.zig");
  const control = read("src/product/control/runtime.zig");
  const workspaceRoot = read("src/product/workspace.zig");
  const workspaceRuntime = read("src/product/workspace/runtime.zig");
  const workspaceView = read("src/product/workspace/view.zig");
  const automaticRoot = read("src/product/workspace/automatic_root.zig");
  const automaticRootConfiguration = read(
    "src/product/workspace/configuration.zig",
  );

  assert.match(build, /src\/product\/workspace\.zig/);
  assert.match(build, /src\/product\/workspace\/runtime\.zig/);
  assert.match(build, /src\/product\/workspace\/view\.zig/);
  assert.match(build, /src\/product\/workspace\/automatic_root\.zig/);
  assert.match(build, /src\/product\/workspace\/configuration\.zig/);
  assert.match(build, /metawork_product_workspace/);
  assert.match(build, /product_workspace_view/);
  assert.match(build, /product_workspace_automatic_root/);
  assert.match(build, /product_workspace_configuration/);
  assert.match(control, /@import\("metawork_product_workspace"\)/);
  assert.match(control, /workspace: product_workspace\.Runtime/);
  assert.match(workspaceRoot, /pub const Runtime = runtime_impl\.Runtime/);
  assert.match(workspaceRoot, /pub const Projection = view_impl\.Projection/);
  assert.match(
    workspaceRoot,
    /pub const AutomaticRoot = runtime_impl\.AutomaticRoot/,
  );
  assert.match(
    workspaceRoot,
    /pub const AutomaticRootConfiguration = configuration_impl\.Configuration/,
  );
  assert.match(
    workspaceRoot,
    /pub const PreparedAutomaticWorkspace = runtime_impl\.PreparedAutomaticWorkspace/,
  );
  assert.doesNotMatch(
    workspaceRoot,
    /AutomaticAllocator|AutomaticAllocation|AutomaticError|automatic_root_impl/,
  );
  assert.match(workspaceRuntime, /records: \[\]\?Record/);
  assert.match(workspaceRuntime, /pub fn prepareOpen/);
  assert.match(workspaceRuntime, /pub fn prepareRemoval/);
  assert.match(workspaceRuntime, /pub fn prepareOrder/);
  assert.match(workspaceRuntime, /pub fn taskCreateAuthority/);
  assert.match(workspaceRuntime, /pub fn taskRunAuthority/);
  assert.match(workspaceRuntime, /pub fn recoveryAuthority/);
  assert.match(workspaceRuntime, /pub fn filePreviewAuthorized/);
  assert.match(workspaceRuntime, /pub fn visibleManualBindingAt/);
  assert.match(
    workspaceRuntime,
    /automatic_allocator: \?automatic_root\.Allocator/,
  );
  assert.match(workspaceRuntime, /pub fn prepareAutomatic/);
  assert.match(workspaceRuntime, /pub fn completeAutomatic/);
  assert.match(workspaceRuntime, /pub fn rollbackPreparedAutomatic/);
  assert.match(workspaceRuntime, /pub fn abandonPreparedAutomatic/);
  assert.doesNotMatch(
    control,
    /@typeInfo[\s\S]{0,200}(?:allocateAutomatic|AutomaticAllocation)/,
  );
  const preparedTaskSource = control.slice(
    control.indexOf("fn prepareTaskInWorkspaceInternal("),
    control.indexOf("fn createAutomaticTask("),
  );
  const scheduledAdmissionSource = control.slice(
    control.indexOf("fn prepareScheduledAdmission("),
    control.indexOf("pub fn restoreTaskConversation("),
  );
  assert.doesNotMatch(preparedTaskSource, /syncLifecycle\(\)/);
  assert.doesNotMatch(scheduledAdmissionSource, /syncLifecycle\(\)/);
  assert.doesNotMatch(
    workspaceRuntime,
    /commitTaskState|TaskPersistence|FileStore|Executor|std\.Thread|@import\("(?:metawork_product_control|metawork_product_task|metawork_product_skill|metawork_product_mcp|metawork_product_schedule|metawork_agent|metawork_app|metawork_bridge|metawork_account)"\)/,
  );
  assert.match(workspaceView, /pub const Provider = struct/);
  assert.match(workspaceView, /context: \*const anyopaque/);
  assert.match(workspaceView, /pub fn copyProjections/);
  assert.match(workspaceView, /pub fn writeProjectionList/);
  assert.doesNotMatch(workspaceView, /skillCatalog|skillSourceDiscovery/);
  assert.doesNotMatch(
    workspaceView,
    /@import\("(?:metawork_product_control|metawork_product_task|metawork_product_skill|metawork_product_mcp|metawork_product_schedule|metawork_agent|metawork_app|metawork_bridge|metawork_account)"\)|std\.Thread|FileStore|Executor|\*Runtime|\*Control/,
  );
  assert.match(automaticRoot, /pub const Root = struct/);
  assert.match(automaticRoot, /pub const Allocator = struct/);
  assert.doesNotMatch(
    automaticRoot,
    /@import\("(?:metawork_product_control|metawork_product_task|metawork_product_skill|metawork_product_mcp|metawork_product_schedule|metawork_agent|metawork_app|metawork_bridge|metawork_account)"\)|std\.Thread/,
  );
  assert.match(automaticRootConfiguration, /pub const Configuration = struct/);
  assert.match(automaticRootConfiguration, /pub const FileStore = struct/);
  assert.doesNotMatch(
    automaticRootConfiguration,
    /@import\("(?:metawork_product_control|metawork_product_task|metawork_product_skill|metawork_product_mcp|metawork_product_schedule|metawork_agent|metawork_app|metawork_bridge|metawork_account)"\)|std\.Thread/,
  );
  assert.doesNotMatch(
    control,
    /const WorkspaceView = struct|workspaces: \[\]\?Workspace|automatic_workspaces:|AutomaticAllocator|next_workspace_id:|next_workspace_recent_order:|fn upsertWorkspace\(|fn rollbackWorkspaceUpsert\(|fn finishWorkspaceUpsert\(|fn findWorkspace\(|fn findWorkspaceByRoot\(|fn writeWorkspace\(/,
  );
  // The shared commit stays with Control's history writer.
  assert.match(control, /history_writer: history_writer\.Writer/);
  assert.match(
    read("src/product/control/history_writer.zig"),
    /pub fn commitWith\(/,
  );
  assert.match(control, /workspace\.prepareOpen/);
  assert.match(control, /workspace\.prepareRemoval/);
  assert.match(control, /workspace\.prepareOrder/);
  assert.match(control, /workspace\.taskCreateAuthority/);
  assert.match(control, /workspace\.taskRunAuthority/);
  assert.match(control, /workspace\.recoveryAuthority/);
  // File identity moved into control/files.zig (PR 6, S12).
  assert.match(
    control + read("src/product/control/files.zig"),
    /workspace\.filePreviewAuthorized/,
  );
  // Workspace says which directory the user manages here and which
  // Workspace a Task can be filed under (PR 6, S13); Control keeps no
  // copy of either rule.
  assert.match(
    workspaceRuntime,
    /pub fn directoryManageable\(fact: Facts\) bool/,
  );
  assert.match(
    workspaceRuntime,
    /pub fn projectAvailable\(self: \*const Runtime, id: u64\) bool/,
  );
  assert.match(control, /\.directoryManageable\(\)/);
  assert.match(control, /workspace\.projectAvailable\(/);
  assert.doesNotMatch(
    control +
      read("src/product/control/files.zig") +
      read("src/product/control/task_driver.zig"),
    /\.kind (?:==|!=) \.manual (?:and|or) !?\w+\.visible/,
  );
  assert.match(control, /product_workspace\.copyProjections/);
  assert.match(control, /product_workspace\.writeProjectionList/);
  assert.doesNotMatch(
    control,
    /product_workspace_(?:runtime|view|automatic_root)|automatic_workspace_allocator/,
  );
  const registryFields = workspaceRuntime.match(
    /pub const Runtime = struct \{([\s\S]*?)\n\s*pub fn init\(/,
  )?.[1];
  assert.ok(registryFields, "Workspace Runtime fields must remain inspectable");
  assert.doesNotMatch(
    registryFields,
    /Storage|OpenAuthority|TaskAuthority|RecoveryAuthority|Binding/,
  );
  const orderContext = control.match(
    /const TaskWorkspaceOrderContext = struct \{([\s\S]*?)\n\};/,
  )?.[1];
  assert.ok(orderContext, "Workspace order context must remain inspectable");
  assert.doesNotMatch(orderContext, /control:|\*Runtime|Task|Skill|Mcp/);
});

test("Application coordinators consume scoped Product Control capabilities", () => {
  const build = read("build.zig");
  const ports = read("src/product/control/ports.zig");
  const projection = read("src/product/control/runtime.zig");
  const accountCoordinator = read("src/app/account_coordinator.zig");
  const executionCoordinator = read("src/app/models_coordinator.zig");
  const agentEvents = read("src/app/agent_event_coordinator.zig");
  const mcpManagement = read("src/app/mcp_management_coordinator.zig");
  const mcpOauth = read("src/app/mcp_oauth_coordinator.zig");
  const window = read("src/app/window.zig");
  const platform = read("src/app/platform.zig");

  assert.match(build, /src\/product\/control\/ports\.zig/);
  assert.match(build, /metawork_product_control_ports/);
  for (const name of [
    "AccountCommitSink",
    "ModelsManagement",
    "AgentEventConsumer",
    "McpManagementPort",
    "McpOauthPort",
    "ScheduleHost",
  ]) {
    assert.match(ports, new RegExp(`pub const ${name} = struct`));
  }
  assert.match(ports, /context: \*anyopaque/);
  assert.doesNotMatch(
    ports,
    /Workbench|product_control\.Runtime|rawRuntime|rawOwner/,
  );
  assert.match(projection, /pub fn accountCommitSink/);
  assert.match(projection, /pub fn modelsManagement/);
  assert.match(projection, /pub fn agentEventConsumer/);
  assert.match(projection, /pub fn mcpManagementPort/);
  assert.match(projection, /pub fn mcpOauthPort/);
  assert.match(projection, /pub fn scheduleHost/);

  for (const source of [
    accountCoordinator,
    executionCoordinator,
    mcpManagement,
    mcpOauth,
  ]) {
    const coordinator = source.match(
      /pub const Coordinator = struct \{([\s\S]*?)\n    pub fn init/,
    )?.[1];
    assert.ok(coordinator, "coordinator state must be inspectable");
    assert.doesNotMatch(coordinator, /Workbench|workbench_owner|\*workbench/);
  }
  const accountState = accountCoordinator.match(
    /pub const Coordinator = struct \{([\s\S]*?)\n    pub fn init/,
  )?.[1];
  assert.doesNotMatch(
    accountState,
    /CompletionTransport|ProbeJob|ModelsManagement|CredentialVault/,
  );
  assert.doesNotMatch(
    accountCoordinator,
    /CustomProvider|custom_provider|startCustomProviders|stopCustomProviders/,
  );
  assert.doesNotMatch(
    agentEvents,
    /@import\("metawork_product_control"\)|\*workbench/,
  );
  assert.doesNotMatch(
    window,
    /@import\("metawork_product_control"\)|workbench_api|\*workbench/,
  );
  assert.doesNotMatch(
    platform,
    /@import\("metawork_product_control"\)|workbench_api|\*workbench/,
  );
});

test("Account authorization and Models provider state remain separate owners", () => {
  const ports = read("src/product/control/ports.zig");
  const control = read("src/product/control/runtime.zig");
  const accountCoordinator = read("src/app/account_coordinator.zig");
  const modelsCoordinator = read("src/app/models_coordinator.zig");
  const accountRuntime = read("src/product/account/runtime.zig");
  const accountState = read("src/product/account/state.zig");
  const accountContract = read("src/product/account/contract.zig");
  const modelsRuntime = read("src/product/models/runtime.zig");
  const modelsMetask = read("src/product/models/metask.zig");

  assert.match(ports, /pub const AccountCommitSink = struct/);
  assert.doesNotMatch(
    ports,
    /OwnedSourceCandidateTransfer|source_candidate|Account.*Models|Models.*Account/,
  );
  const commitStart = control.indexOf("pub fn commitAccountChangeNoFail");
  const nextMethod = control.indexOf("\n    }", commitStart + 1);
  const accountCommit = control.slice(commitStart, nextMethod);
  assert.match(accountCommit, /self\.commitAccountFactNoFail\(commit\.fact\)/);
  assert.doesNotMatch(accountCommit, /model|Model|source|Source/);
  // Product learns that a token changed and inspects it through its visitor;
  // the commit itself carries no bytes of one.
  const accountCommitFields = ports.match(
    /pub const AccountCommit = struct \{([\s\S]*?)\n    pub fn /,
  )?.[1];
  assert.match(accountCommitFields, /token_changed: bool/);
  assert.doesNotMatch(accountCommitFields, /\[\](?:const )?u8/);

  for (const [start, end, steps] of [
    [
      "fn commitPrepared(",
      "fn publish(self: *Coordinator)",
      [
        "self.runtime.commit(&prepared);",
        "self.control.commitNoFail",
        "self.publish();",
      ],
    ],
    [
      "fn publish(self: *Coordinator)",
      "pub fn beginShutdown(",
      [
        "self.deliverCredential();",
        "follower.follow(self.runtime.authorization());",
        "self.control.settleNoFail();",
      ],
    ],
  ]) {
    const body = accountCoordinator.slice(
      accountCoordinator.indexOf(start),
      accountCoordinator.indexOf(end),
    );
    const found = steps.map((step) => body.indexOf(step));
    assert.ok(found[0] >= 0);
    for (let step = 1; step < found.length; step++)
      assert.ok(found[step] > found[step - 1]);
  }
  assert.match(accountRuntime, /pub fn credential\(/);
  assert.match(modelsCoordinator, /self\.credentials\.take\(\)/);
  assert.doesNotMatch(modelsCoordinator, /@import\("metawork_account"\)/);
  // Models follows the account Account publishes; signing out empties it.
  assert.match(
    modelsCoordinator,
    /self\.management\.followMetaskPrincipal\(null, 0\)/,
  );
  assert.match(modelsRuntime, /pub fn followMetaskPrincipal/);
  assert.match(modelsRuntime, /self\.clearMetask\(true\)/);
  // The Metask catalog keeps no token: whoever resolves brings the
  // credential of the moment.
  assert.doesNotMatch(modelsMetask, /Secret = struct/);
  assert.doesNotMatch(
    [accountContract, accountRuntime, accountState].join("\n"),
    /ModelView|ModelMetadata|CatalogState|source_resolution|selected_model|OwnedSourceCandidate|execution_generation/,
  );
});

test("Product Skill has one live owner behind narrow composition ports", () => {
  const build = read("build.zig");
  const productSkill = read("src/product/skill.zig");
  const catalog = read("src/product/skill/catalog.zig");
  const enablement = read("src/product/skill/enablement.zig");
  const packageKernel = read("src/product/skill/package.zig");
  const management = read("src/product/skill/management.zig");
  const managementRuntime = read("src/product/skill/management_runtime.zig");
  const policy = read("src/product/skill/policy.zig");
  const ports = read("src/product/skill/ports.zig");
  const runtime = read("src/product/skill/runtime.zig");
  const state = read("src/product/skill/state.zig");
  const view = read("src/product/skill/view.zig");
  const appStores = read("src/app/stores.zig");
  const bridgeDispatcher = read("src/bridge/dispatcher.zig");
  const controlRoot = read("src/product/control.zig");
  const projection = read("src/product/control/runtime.zig");
  const taskAttachment = read("src/product/task/attachment.zig");
  const recoveryJob = read("src/product/task/recovery_job.zig");

  assert.match(productSkill, /@import\("product_skill_catalog"\)/);
  assert.match(productSkill, /@import\("product_skill_enablement"\)/);
  assert.match(productSkill, /@import\("product_skill_management"\)/);
  assert.match(productSkill, /@import\("product_skill_ports"\)/);
  assert.match(productSkill, /@import\("product_skill_runtime"\)/);
  assert.doesNotMatch(
    productSkill,
    /@import\("product_skill_(?:package|policy|state|view|management_runtime)"\)/,
  );
  assert.match(catalog, /@import\("metawork_agent_contract"\)/);
  assert.doesNotMatch(
    catalog,
    /Workbench|Task|Workspace|product_control_executor|std\.Thread|\*agent\.Runtime|\*agent\.Session/,
  );
  for (const source of [projection, taskAttachment]) {
    assert.match(source, /@import\("metawork_product_skill"\)\.catalog/);
    assert.doesNotMatch(source, /@import\("workbench_catalog_snapshot"\)/);
  }
  assert.doesNotMatch(
    recoveryJob,
    /metawork_product_skill|product_skill_catalog/,
  );
  assert.doesNotMatch(
    build,
    /task_recovery_job\.addImport\("metawork_product_skill"/,
  );
  assert.doesNotMatch(
    packageKernel,
    /Workbench|Workspace|Task|product_control_executor|std\.Thread|@import\("metawork_agent"\)/,
  );
  assert.doesNotMatch(
    enablement,
    /Workbench|product_control_executor|std\.Thread|@import\("metawork_agent"\)/,
  );
  assert.match(management, /@import\("product_skill_package"\)/);
  assert.doesNotMatch(
    management,
    /Workbench|product_control_executor|std\.Thread|@import\("metawork_agent"\)/,
  );
  assert.match(managementRuntime, /@import\("product_skill_management"\)/);
  assert.match(managementRuntime, /@import\("product_skill_package"\)/);
  assert.match(managementRuntime, /pub fn installDirectory/);
  assert.match(managementRuntime, /pub fn reimportDirectory/);
  assert.match(managementRuntime, /pub fn uninstall/);
  assert.match(managementRuntime, /pub fn retryVerification/);
  assert.match(managementRuntime, /pub fn recoverNoFail/);
  assert.match(managementRuntime, /pub fn reconcileNoFail/);
  assert.doesNotMatch(
    managementRuntime,
    /Workbench|WorkspaceView|TaskView|product_control_executor|std\.Thread|@import\("metawork_agent"\)|\*agent\.(?:Runtime|Session)/,
  );
  assert.match(state, /@import\("metawork_agent_contract"\)/);
  assert.match(state, /@import\("product_skill_catalog"\)/);
  assert.match(state, /@import\("product_skill_enablement"\)/);
  assert.match(state, /@import\("product_skill_management"\)/);
  assert.doesNotMatch(
    state,
    /Workbench|product_control_executor|std\.Thread|CatalogJob|\*agent\.Runtime|\*agent\.Session/,
  );
  assert.match(state, /pub const State = struct/);
  assert.match(state, /pub const CatalogControl = struct/);
  assert.match(state, /pub const CatalogLeaseRelease = struct/);
  assert.match(policy, /@import\("metawork_agent_contract"\)/);
  assert.match(policy, /@import\("product_skill_catalog"\)/);
  assert.match(policy, /@import\("product_skill_enablement"\)/);
  assert.match(policy, /@import\("product_skill_management"\)/);
  assert.match(policy, /@import\("product_skill_state"\)/);
  assert.match(policy, /pub fn compileCatalogSnapshot/);
  assert.match(policy, /pub fn recompileCatalogSnapshot/);
  assert.match(policy, /pub fn enablementPersistenceFailure/);
  assert.doesNotMatch(
    policy,
    /Workbench|WorkspaceView|TaskView|product_control_executor|std\.Thread|CatalogJob|\*agent\.Runtime|\*agent\.Session|FileStore|\.commit\(|bumpRevision|scheduleSkill/,
  );
  assert.match(ports, /@import\("metawork_agent_contract"\)/);
  assert.match(ports, /pub const Ports = struct/);
  assert.doesNotMatch(
    ports,
    /@import\("(?:metawork_product_control|product_control_executor|metawork_app|native_sdk|metask_agentcore)"\)|\*agent\.(?:Runtime|Session)/,
  );
  assert.match(runtime, /const CatalogJob = struct/);
  assert.match(runtime, /workspaces: \[\]\?WorkspaceCatalog/);
  assert.match(runtime, /personal_job: \?\*CatalogJob/);
  assert.match(runtime, /pub fn registerWorkspaceOwned/);
  assert.match(runtime, /pub fn refreshPersonal/);
  assert.match(runtime, /pub fn refreshWorkspace/);
  assert.match(runtime, /pub fn setEnabled/);
  assert.match(runtime, /pub const CatalogAuthority = union\(enum\)/);
  assert.match(runtime, /pub fn workspaceCatalogAuthority/);
  assert.match(runtime, /pub fn ensureWorkspaceCatalog/);
  assert.match(runtime, /pub fn redactCatalogsNoFail/);
  assert.match(runtime, /fn commitEnablementCandidate/);
  assert.match(runtime, /pub fn identitySourceTrusted/);
  assert.match(runtime, /pub fn workspaceRetirementAllowed/);
  assert.match(runtime, /pub fn retireWorkspace/);
  assert.match(runtime, /pub fn resolveOwnerScope/);
  assert.match(runtime, /@import\("product_skill_management_runtime"\)/);
  assert.match(runtime, /@import\("product_skill_package"\)/);
  assert.match(runtime, /pub fn previewDirectory/);
  assert.match(runtime, /pub fn previewArchive/);
  assert.match(runtime, /pub fn readDefinition/);
  assert.match(runtime, /pub fn exportPackage/);
  assert.match(runtime, /pub fn beginShutdown/);
  assert.doesNotMatch(
    runtime,
    /@import\("(?:metawork_product_control|product_control_executor|metawork_app|native_sdk|metask_agentcore)"\)|\*agent\.(?:Runtime|Session)|std\.Thread/,
  );
  assert.doesNotMatch(
    runtime,
    /pub const Catalog(?:Slot|Control)|pub const Scope =|pub fn (?:personal|workspace)Control(?:Const)?|pub fn requestWorkspaceReschedule/,
  );
  assert.match(projection, /skill: skill_runtime\.Runtime/);
  assert.match(projection, /@import\("metawork_product_skill"\)\.ports/);
  assert.match(projection, /@import\("metawork_product_skill"\)\.runtime/);
  assert.doesNotMatch(
    projection,
    /@import\("metawork_product_skill"\)\.(?:enablement|management|package|policy|state|view)/,
  );
  assert.doesNotMatch(
    projection,
    /fn compileCatalogSnapshot|fn recompileCatalogSnapshot|fn inventoryHasInvocationInScope/,
  );
  assert.match(projection, /fn productSkillPorts/);
  assert.match(projection, /fn syncSkillCatalogsNoFail/);
  assert.match(
    projection,
    /pub fn prepareSkillImport[\s\S]*?self\.skill\.prepareImport\(path, kind, target\)[\s\S]*?pub fn retargetSkillImport[\s\S]*?self\.skill\.retargetImport\(id, revision, target\)/,
  );
  assert.match(
    projection,
    /pub fn readSkillDefinition[\s\S]*?requireSkillAssetAuthority\(try self\.skill\.assetScope\(install_id\)\)[\s\S]*?return self\.skill\.readDefinition\(install_id\);[\s\S]*?pub fn exportSkill[\s\S]*?requireSkillAssetAuthority\(try self\.skill\.assetScope\(install_id\)\)[\s\S]*?return self\.skill\.exportPackage\(install_id, absolute_destination\);/,
  );
  assert.doesNotMatch(
    projection,
    /fn openSkillRoot|skill_runtime\.CanonicalRoot|\.skill\.(?:definitionScope|exportScope|mutationScope)\(/,
  );
  assert.doesNotMatch(runtime, /pub const CanonicalRoot/);
  assert.doesNotMatch(
    projection,
    /const CatalogJob = struct|fn scheduleCatalogQuery|fn scheduleSkillCatalogQuery|fn commitCatalogJobsNoFail|fn commitSkillEnablementCandidate|fn noteSkillEnablementPersistenceFailure|fn installSkillSource|fn reimportSkillSource|fn scheduleSkillReconciliation|fn noteSkillPersistenceFailure|fn reconcileSkillCatalogResultNoFail|skill_package_impl\.(?:previewDirectory|inspectDirectory|inspectArchive|extractArchive|exportArchive)|\.skill\.state\.(?:transactions|staging_root)|\.skill\.state\.enablement_(?:store|health|file_store)/,
  );
  assert.doesNotMatch(
    projection,
    /pub fn (?:previewSkillDirectory|previewSkillArchive|installSkillDirectory|installSkillArchive|reimportSkillDirectory|reimportSkillArchive)/,
  );
  assert.match(
    projection,
    /pub fn preflightSkillImport[\s\S]*?requireSkillMutationAuthority[\s\S]*?self\.skill\.validatePreparedImport/,
  );
  assert.match(
    projection,
    /pub fn commitSkillImport[\s\S]*?checkSkillMutationAuthority[\s\S]*?self\.skill\.commitPreparedImport/,
  );
  assert.match(projection, /fn requireSkillMutationAuthority/);
  assert.match(view, /@import\("product_skill_catalog"\)/);
  assert.match(view, /@import\("product_skill_management"\)/);
  assert.match(view, /@import\("product_skill_policy"\)/);
  assert.match(view, /@import\("product_skill_state"\)/);
  assert.doesNotMatch(view, /@import\("metawork_agent"\)/);
  assert.match(view, /pub const TextProjection = struct/);
  assert.match(view, /workspace_catalog: \?ScopedCatalog/);
  assert.match(view, /pub fn writeCatalogProjection/);
  assert.match(view, /pub fn writeManagementProjection/);
  assert.doesNotMatch(
    view,
    /Workbench|WorkspaceView|TaskView|product_control_executor|std\.Thread|CatalogJob|Agent Runtime|Session|FileStore|credential|bumpRevision|projection_bytes/,
  );
  assert.match(projection, /fn readSkillScope/);
  assert.doesNotMatch(projection, /fn skillManagementInput|\.skill\.state/);
  assert.doesNotMatch(
    projection,
    /\.skill\.(?:personal|workspace)Control(?:Const)?\(|skill_runtime\.Catalog(?:Slot|Control)/,
  );
  assert.doesNotMatch(
    projection,
    /fn writeCatalogProjection|fn writeManagedSkillAsset|fn writeExternalSkillAsset|fn writeSkillAssetTail|fn writeSkillScope|fn catalogProjection|fn catalogContainsKnownCredential/,
  );
  assert.doesNotMatch(projection, /skill_catalog: skill_state\.CatalogControl/);
  assert.doesNotMatch(
    projection,
    /const SkillManagementHealth = enum|const SkillEnablementHealth = enum|const SkillReconciliation = struct|const CatalogSlot = union/,
  );
  assert.doesNotMatch(
    projection,
    /\n\s+skill_(?:inventory|transactions|management_health|enablement_file_store|enablement_health|staging_root|reconciliation|catalog_slot|catalog_request_generation):/,
  );
  assert.doesNotMatch(projection, /@import\("workbench_skill_enablement"\)/);
  assert.match(appStores, /@import\("metawork_product_skill"\)\.enablement/);
  assert.doesNotMatch(appStores, /workbench_api\.SkillEnablementFileStore/);
  assert.doesNotMatch(
    controlRoot,
    /SkillEnablementFileStore|skill_enablement_store_max_bytes|workbench_skill_enablement/,
  );
  assert.doesNotMatch(projection, /@import\("workbench_skill_management"\)/);
  assert.match(appStores, /@import\("metawork_product_skill"\)\.management/);
  assert.doesNotMatch(appStores, /workbench_api\.SkillManagementFileStore/);
  assert.match(
    bridgeDispatcher,
    /@import\("metawork_product_skill"\)\.management/,
  );
  assert.doesNotMatch(
    bridgeDispatcher,
    /workbench_api\.Skill(?:SourceKind|Scope|InstallId)/,
  );
  assert.doesNotMatch(
    controlRoot,
    /SkillManagementFileStore|skill_management_store_max_bytes|SkillSourceKind|SkillScope|SkillInstallId|workbench_skill_management/,
  );
  for (const source of [projection, controlRoot])
    assert.doesNotMatch(
      source,
      /@import\("metawork_product_skill"\)\.package|@import\("workbench_skill_package"\)/,
    );
  assert.match(build, /src\/product\/skill\/catalog\.zig/);
  assert.match(build, /src\/product\/skill\/enablement\.zig/);
  assert.match(build, /src\/product\/skill\/management\.zig/);
  assert.match(build, /src\/product\/skill\/management_runtime\.zig/);
  assert.match(build, /src\/product\/skill\/package\.zig/);
  assert.match(build, /src\/product\/skill\/policy\.zig/);
  assert.match(build, /src\/product\/skill\/ports\.zig/);
  assert.match(build, /src\/product\/skill\/runtime\.zig/);
  assert.match(build, /src\/product\/skill\/state\.zig/);
  assert.match(build, /src\/product\/skill\/view\.zig/);
  assert.match(
    build,
    /product_skill\.addImport\("product_skill_catalog", catalog_snapshot\)/,
  );
  assert.match(build, /addImport\("metawork_product_skill", product_skill\)/);
  assert.match(
    build,
    /product_skill\.addImport\("product_skill_enablement", skill_enablement\)/,
  );
  assert.match(
    build,
    /product_skill\.addImport\("product_skill_management", skill_management\)/,
  );
  assert.match(
    build,
    /product_skill\.addImport\("product_skill_ports", product_skill_ports\)/,
  );
  assert.match(
    build,
    /product_skill\.addImport\("product_skill_runtime", product_skill_runtime\)/,
  );
  assert.match(
    build,
    /product_skill_runtime\.addImport\("product_skill_enablement", skill_enablement\)/,
  );
  assert.match(
    build,
    /product_skill_runtime\.addImport\([\s\S]*?"product_skill_management_runtime"[\s\S]*?product_skill_management_runtime[\s\S]*?\)/,
  );
  assert.match(
    build,
    /product_skill_runtime\.addImport\("product_skill_package", skill_package\)/,
  );
  assert.doesNotMatch(
    build,
    /product_skill\.addImport\("product_skill_(?:package|policy|state|view)"/,
  );
  assert.match(build, /name = "metawork-product-skill-policy"/);
  assert.match(build, /name = "metawork-product-skill-runtime"/);
  assert.match(
    build,
    /product_skill_runtime\.addImport\("product_skill_view", product_skill_view\)/,
  );
  assert.match(build, /name = "metawork-product-skill-view"/);
  assert.match(build, /name = "metawork-product-skill-state"/);
  assert.doesNotMatch(
    build,
    /src\/workbench\/skill_(?:package|enablement|management)\.zig|workbench_skill_(?:package|enablement|management)|metawork-skill-(?:package|enablement|management)/,
  );
});

test("Control review and title jobs own their data without holding Task lifecycle leases", () => {
  // Both run on the auxiliary call lane, which joins a job's thread before
  // it releases what the job owns.
  const lane = read("src/agent/completion/auxiliary.zig");
  assert.match(
    lane,
    /pub fn destroy\(job: \*Job\) void \{[\s\S]*?thread\.join\(\);[\s\S]*?job\.work\.deinit\(\);/,
  );
  for (const path of [
    "src/product/control/permission_job.zig",
    "src/product/control/title_job.zig",
    "src/product/control/shared_change_job.zig",
  ]) {
    const job = read(path);
    assert.doesNotMatch(
      job,
      /\*(?:const )?(?:Task|Run|Runtime)|WorkerLease|SessionAccess/,
    );
    assert.match(job, /agent\.auxiliary\.Jobs\(Work, capacity\)/);
  }
  for (const [path, marker] of [
    [
      "src/product/task/permission.zig",
      "pub const PreparedPermissionReview = struct {",
    ],
    ["src/product/task/automatic_title.zig", "pub const Prepared = struct {"],
    ["src/product/task/shared_changes.zig", "pub const Prepared = struct {"],
  ]) {
    const preparation = read(path).split(marker)[1]?.split("pub fn deinit")[0];
    assert.ok(preparation);
    assert.doesNotMatch(
      preparation,
      /\*(?:const )?(?:Task|Run|Runtime)|WorkerLease|SessionAccess/,
    );
  }
});

test("Product Task kernels have one physical home without taking the executor", () => {
  const build = read("build.zig");
  const productTask = read("src/product/task.zig");
  const taskPersistence = read("src/product/task/persistence.zig");
  const taskState = read("src/product/task/state.zig");
  const taskPolicy = read("src/product/task/policy.zig");
  const taskExecution = read("src/product/task/execution.zig");
  const taskView = read("src/product/task/view.zig");
  const taskAgentSession = read("src/product/task/agent_session.zig");
  const taskAttachment = read("src/product/task/attachment.zig");
  const taskRuntime = read("src/product/task/runtime.zig");
  const taskKernelFiles = zigFiles("src/product/task/");
  const projection = read("src/product/control/runtime.zig");
  const executor = read("src/product/control/executor.zig");
  const controlRoot = read("src/product/control.zig");
  const appStores = read("src/app/stores.zig");
  const recoveryJob = read("src/product/task/recovery_job.zig");

  assert.match(productTask, /pub const Runtime = runtime\.Runtime;/);
  assert.match(
    productTask,
    /pub const history = @import\("product_task_persistence"\)/,
  );
  assert.match(
    productTask,
    /pub const checkpoint_store = @import\("product_task_checkpoint_store"\)/,
  );
  assert.match(
    productTask,
    /pub const testing = if \(builtin\.is_test\) struct/,
  );
  assert.doesNotMatch(
    productTask,
    /pub const (?:state|policy|view|attachment|agent_session|execution|execution_binding|deletion|recovery|recovery_job|runtime) =/,
  );
  assert.match(projection, /@import\("metawork_product_task"\)/);
  assert.doesNotMatch(
    projection,
    /\.task_runtime\.(?:adoptTerminalReceipts|finishRetainedOutput)\(/,
  );
  assert.doesNotMatch(
    projection,
    /\.task_runtime\.(?:advanceWaitingInput|submitWaitingInput|inputContinuation|pendingInput)\(/,
  );
  // A restore has one start, in Task's one admission (PR 2b): the compiler
  // keeps `startRecovery` to recovery_runtime.zig while it is private, and
  // Control reaches the admission only through the driver's protocol (G1).
  const recoveryRuntime = read("src/product/task/recovery_runtime.zig");
  assert.match(recoveryRuntime, /^fn startRecovery\(/m);
  assert.doesNotMatch(recoveryRuntime, /pub fn startRecovery\(/);
  assert.doesNotMatch(
    read("src/product/task/runtime.zig"),
    /fn startRecovery\(/,
  );
  const modelAuthority = projection.match(
    /fn taskModelIntentAuthority\([^\n]*\{([\s\S]*?)\n    \}/,
  );
  assert.ok(modelAuthority);
  assert.doesNotMatch(modelAuthority[1], /\bmodelsView\(/);
  assert.doesNotMatch(
    projection,
    /\.task_runtime\.find\([^\n]*\.source_generation\s*=/,
  );
  const restoreCoordination = projection.match(
    /fn prepareTaskRestoreFilters\([\s\S]*?\n    \}\n/,
  );
  assert.ok(restoreCoordination);
  assert.doesNotMatch(
    restoreCoordination[0],
    /\b(?:restore_job|pinnedCatalogConst|restore_catalog)\b/,
  );
  for (const file of [
    "src/product/control.zig",
    ...zigFiles("src/product/control/"),
  ]) {
    assert.doesNotMatch(
      read(file),
      /\.\s*task_runtime\s*\.\s*(?:find(?:Const)?|tasks|inputContinuation|pendingInput)\b/,
      `${file} reaches into Task records`,
    );
  }
  assert.doesNotMatch(
    taskRuntime,
    /\bpub fn (?:find(?:Const)?|inputContinuation|pendingInput)\(/,
  );
  assert.doesNotMatch(
    projection,
    /@import\("(?:workbench_task_|workbench_checkpoint_|workbench_owned_task_execution|product_task_(?:state|policy|view|attachment|agent_session|execution|execution_binding|deletion|recovery|recovery_job|runtime|persistence|checkpoint_record|checkpoint_store))/,
  );
  assert.doesNotMatch(
    controlRoot,
    /\b(?:TaskFileStore|CheckpointFileStore|CheckpointStoreHealth|CheckpointBlobIdentity|task_store_max_bytes)\b/,
  );
  assert.match(appStores, /@import\("metawork_product_task"\)/);
  assert.match(appStores, /history_store\.Store/);
  const appHistory = read("src/app/history_store.zig");
  assert.match(appHistory, /legacy: wire\.FileStore/);
  const businessWrites = appHistory.slice(
    appHistory.indexOf("    pub fn commit("),
    appHistory.indexOf("    pub fn credential("),
  );
  assert.doesNotMatch(businessWrites, /self\.legacy\.(?:commit|recover)\(/);
  assert.doesNotMatch(appHistory, /self\.legacy\.recover\(/);
  assert.match(appStores, /product_task\.checkpoint_store\.FileStore/);
  assert.doesNotMatch(
    recoveryJob,
    /product_control_executor|@import\("metawork_product_control"\)/,
  );
  assert.match(build, /src\/product\/task\/recovery_job\.zig/);
  assert.match(build, /src\/product\/task\/agent_session\.zig/);
  assert.match(build, /src\/product\/task\/attachment\.zig/);
  assert.match(build, /src\/product\/task\/runtime\.zig/);
  assert.match(build, /src\/product\/task\/state\.zig/);
  assert.match(build, /src\/product\/task\/policy\.zig/);
  assert.match(build, /src\/product\/task\/execution\.zig/);
  assert.match(build, /src\/product\/task\/view\.zig/);
  assert.match(
    build,
    /task_persistence\.addImport\("product_task_state", task_state\)/,
  );
  assert.match(
    build,
    /product_control_runtime\.addImport\("metawork_product_task", product_task\)/,
  );
  assert.match(
    build,
    /app\.addImport\("metawork_product_task", product_task\)/,
  );

  const runRecord = taskState.match(
    /pub const RunRecord = struct \{[\s\S]*?\n\};/,
  )?.[0];
  const compactRecord = taskState.match(
    /pub const CompactRecord = struct \{[\s\S]*?\n\};/,
  )?.[0];
  assert.ok(runRecord, "Task state must own the concrete RunRecord");
  assert.ok(compactRecord, "Task state must own the concrete CompactRecord");
  for (const record of [runRecord, compactRecord]) {
    assert.doesNotMatch(record, /\b(?:workbench|task|session):\s*\*/);
  }
  assert.match(taskState, /pub const Task = struct/);
  assert.match(taskState, /pub fn applyEvent\(/);
  assert.match(taskState, /pub fn markTerminalRunsBeforeEventDrain\(/);
  assert.match(taskState, /pub fn finalizeMarkedTerminalRunAfterEventDrain\(/);
  assert.match(taskState, /pub fn compactProjectionFacts\(/);
  for (const consumer of [taskPolicy, taskPersistence, taskView]) {
    assert.match(consumer, /task_state\.compactProjectionFacts\(/);
    assert.doesNotMatch(consumer, /task_state\.compactTerminalPayload\(/);
  }
  assert.match(taskState, /@import\("metawork_agent_contract"\)/);
  assert.doesNotMatch(
    taskState,
    /Workbench|product_control_executor|std\.Thread|@import\("(?:metawork_app|metawork_bridge|native_sdk|metask_agentcore)"\)/,
  );
  assert.doesNotMatch(projection, /const RunRecord = task_model\.RunRecord;/);
  assert.doesNotMatch(
    projection,
    /const CompactRecord = task_model\.CompactRecord;/,
  );
  assert.doesNotMatch(projection, /const RunRecord = struct/);
  assert.doesNotMatch(projection, /const CompactRecord = struct/);
  assert.doesNotMatch(build, /projection\.addImport\("product_task_/);
  assert.match(projection, /const task_testing = product_task\.testing;/);
  assert.match(
    projection,
    /if \(builtin\.is_test\) task_testing\.state_module else struct \{\}/,
  );
  assert.match(taskExecution, /pub const RunJob = struct/);
  assert.match(taskExecution, /pub const CompactJob = struct/);
  assert.match(taskExecution, /pub fn executeRun\(/);
  assert.match(taskExecution, /pub fn cancelRun\(/);
  assert.match(taskExecution, /pub fn executeCompact\(/);
  assert.match(taskExecution, /pub fn cancelCompact\(/);
  // The automatic title is not the Run worker's: Product Control requests
  // it as an auxiliary call of its own, from data Task prepared for it.
  assert.doesNotMatch(
    taskExecution,
    /title_execution|title_credential|generateAutomaticTitle|CompletionFactory/,
  );
  const automaticTitle = taskState.match(
    /pub const AutomaticTitle = struct \{[\s\S]*?\n\};/,
  )?.[0];
  assert.ok(automaticTitle, "Task state must own AutomaticTitle facts");
  assert.doesNotMatch(
    automaticTitle,
    /OwnedTaskExecution|credential|secret|execution:/,
  );
  assert.doesNotMatch(
    taskExecution,
    /Workbench|TaskView|\*task_runtime\.|product_control_executor|@import\("(?:metawork_product_control|metawork_app|metawork_bridge|native_sdk|metask_agentcore)"\)/,
  );
  assert.doesNotMatch(taskExecution, /\b(?:workbench|task|runtime):\s*\*/);
  assert.match(taskRuntime, /task_execution\.executeRun,/);
  assert.match(taskRuntime, /task_execution\.cancelRun,/);
  assert.match(taskRuntime, /task_execution\.executeCompact,/);
  assert.match(taskRuntime, /task_execution\.cancelCompact,/);
  assert.doesNotMatch(projection, /fn (?:execute|cancel)(?:Run|Compact)Job\(/);
  assert.match(projection, /fn drainAgentEventPass\(/);
  assert.match(projection, /agent_runtime\.takeEvent\(\)/);
  assert.match(projection, /task_runtime\.applyEvent\(/);
  assert.doesNotMatch(projection, /task_model\.applyEvent\(/);
  assert.doesNotMatch(projection, /fn taskEventProjection\(/);
  for (const policyFn of [
    "classifyAgentTerminal",
    "classifyCompactTerminal",
    "classifyBeginFailure",
    "decisionForSignal",
    "checkpointFailureAttempt",
    "hasActiveOperation",
    "checkpointMatchesCurrentHistory",
    "foldTerminalDisposition",
  ]) {
    assert.match(taskPolicy, new RegExp(`pub fn ${policyFn}\\(`));
    assert.doesNotMatch(projection, new RegExp(`fn ${policyFn}\\(`));
  }
  assert.match(taskPolicy, /@import\("product_task_state"\)/);
  assert.match(taskPolicy, /@import\("metawork_agent_contract"\)/);
  assert.doesNotMatch(
    taskPolicy,
    /Workbench|product_control_executor|std\.Thread|commitTaskState|bumpRevision|agent_runtime\.takeEvent|@import\("(?:metawork_app|metawork_bridge|native_sdk|metask_agentcore)"\)/,
  );
  for (const operation of [
    "openTask",
    "startRun",
    "startCompact",
    "cancelRun",
    "cancelCompact",
    "respondUi",
    "prepareModelIntent",
    "beginDetach",
    "applyEvent",
    "writeProjectionList",
    "prepareShutdown",
  ]) {
    // Task's own modules: a Run starts in run_admission.zig, reached only
    // through Task's protocol, not as a Runtime method.
    assert.match(
      [
        taskRuntime,
        read("src/product/task/run_admission.zig"),
        read("src/product/task/input_queue.zig"),
      ].join("\n"),
      new RegExp(`pub fn ${operation}\\(`),
    );
  }
  for (const persistenceType of [
    "Commit",
    "Capability",
    "Health",
    "TaskStateWireScratch",
    "RestoreProjection",
  ]) {
    assert.match(taskPersistence, new RegExp(`pub const ${persistenceType} =`));
  }
  for (const persistenceFn of ["projectTask", "restoreTask", "parseEnum"]) {
    assert.match(taskPersistence, new RegExp(`pub fn ${persistenceFn}\\(`));
  }
  for (const retiredProjectionFn of [
    "restoreTask",
    "restoreCheckpointRecord",
    "restoreRun",
    "restoreRunInput",
    "restoreTool",
    "restoreFileReference",
    "restoreCompact",
    "taskWireWithCheckpoint",
    "runWire",
    "restoreUiRecord",
    "parsePersistedEnum",
  ]) {
    assert.doesNotMatch(
      projection,
      new RegExp(`(?:^|\\n)\\s*fn ${retiredProjectionFn}\\(`),
    );
  }
  assert.match(taskRuntime, /task_persistence\.restoreTask\(/);
  assert.match(taskRuntime, /task_persistence\.projectTask\(/);
  assert.doesNotMatch(
    projection,
    /task_persistence\.(?:restoreTask|projectTask)\(/,
  );
  assert.match(projection, /fn taskRestoreProjection\(/);
  assert.match(projection, /fn buildTaskStateWireWithCheckpoint\(/);
  assert.match(
    read("src/product/control/history_writer.zig"),
    /pub fn commitWith\(/,
  );
  assert.doesNotMatch(
    taskPersistence,
    /Workbench|product_control_executor|std\.Thread|commitTaskState|bumpRevision|writeSnapshot|@import\("(?:metawork_app|metawork_bridge|native_sdk|metask_agentcore)"\)/,
  );
  for (const viewFn of [
    "writeProjection",
    "writePendingUi",
    "catalogProjection",
  ]) {
    assert.match(taskView, new RegExp(`pub fn ${viewFn}\\(`));
  }
  assert.match(taskView, /pub const TextProjection = struct/);
  assert.match(taskView, /pub const CatalogProjection = struct/);
  assert.match(taskView, /pub const PendingUiProjection = struct/);
  assert.match(taskView, /task: \*const task_state\.Task/);
  assert.match(taskView, /@import\("product_task_state"\)/);
  assert.match(taskView, /@import\("product_task_policy"\)/);
  assert.match(taskView, /@import\("product_task_recovery"\)/);
  assert.match(taskView, /@import\("metawork_product_skill"\)/);
  assert.doesNotMatch(
    taskView,
    /\*Workbench|:\s*Workbench\b|product_control_executor|std\.Thread|\*agent\.Session|commitTaskState|bumpRevision|writeSnapshot|@import\("(?:metawork_product_control|metawork_app|metawork_bridge|native_sdk|metask_agentcore)"\)/,
  );
  for (const retiredViewFn of [
    "writeCompact",
    "writeRun",
    "writeUiHistory",
    "writePendingUiProjection",
    "taskCatalogProjection",
  ]) {
    assert.doesNotMatch(
      projection,
      new RegExp(`(?:^|\\n)\\s*fn ${retiredViewFn}\\(`),
    );
  }
  assert.match(taskRuntime, /task_view\.writeProjection\(/);
  assert.match(taskRuntime, /task_view\.writePendingUi\(/);
  assert.match(taskRuntime, /access\.copyPendingUiRequest\(/);
  assert.match(taskAgentSession, /session: \?agent\.SessionPort/);
  assert.match(taskAgentSession, /pub const Binding = struct/);
  assert.match(taskAgentSession, /pub const Access = struct/);
  assert.match(taskAgentSession, /session\.retainReference\(\)/);
  assert.match(taskAgentSession, /session\.releaseReference\(\)/);
  assert.match(taskAgentSession, /releaseClosedSession\(value\.session\)/);
  assert.doesNotMatch(taskAgentSession, /rawSession/);
  assert.doesNotMatch(
    projection,
    /\*(?:lifecycle|agent)\.Session|createSessionRoute|restoreSessionRoute|releaseClosedSession|SessionRestoreRoute|SessionRoute|\.session\.(?:prepareRun|prepareCompact|copyPendingUiRequest|respondPermission|setModel|refreshSkillCatalog|closeOutcome)/,
  );
  for (const file of taskKernelFiles) {
    if (file === "src/product/task/agent_session.zig") continue;
    const source = read(file);
    assert.doesNotMatch(
      source,
      /\*(?:agent|lifecycle)\.Session|(?:agent|lifecycle)\.SessionRoute|(?:agent|lifecycle)\.SessionRestoreRoute|createSessionRoute|restoreSessionRoute|releaseClosedSession/,
      `${file} must consume Binding, Access, or typed Session facts only`,
    );
  }
  assert.doesNotMatch(
    productTask,
    /\*(?:agent|lifecycle)\.Session|(?:agent|lifecycle)\.SessionRoute|(?:agent|lifecycle)\.SessionRestoreRoute/,
  );
  assert.match(taskAttachment, /binding: agent_session\.Binding/);
  assert.doesNotMatch(taskAttachment, /session: \*agent\.Session/);
  const liveAttachment = taskAttachment.match(
    /pub const LiveAttachment = struct \{[\s\S]*?\n\};/,
  )?.[0];
  assert.ok(liveAttachment, "Task LiveAttachment must remain explicit");
  assert.doesNotMatch(liveAttachment, /route_id: u64/);
  assert.match(
    taskAttachment,
    /pub const ClosingAttachment = struct \{[\s\S]*?route_id: u64,[\s\S]*?worker_binding: agent_session\.Binding,[\s\S]*?\n\};/,
  );
  assert.match(
    taskAttachment,
    /const worker_binding = value\.binding\.take\(\);/,
  );
  assert.match(taskAttachment, /\.closing => \|\*value\| value\.route_id/);
  assert.match(
    taskAttachment,
    /\.closing => \|value\| closing: \{[\s\S]*?std\.debug\.assert\(self\.close_thread == null\);[\s\S]*?\.owned, \.closed, \.fixture => closing_value\.live\.binding =[\s\S]*?closing_value\.worker_binding\.take\(\)/,
  );
  assert.match(taskRuntime, /pub const Runtime = struct/);
  assert.match(taskRuntime, /tasks: \[\]\?\*task_state\.Task/);
  assert.match(taskRuntime, /failures: std\.ArrayList\(FailureRecord\)/);
  assert.match(taskRuntime, /next_task_id: u64/);
  assert.match(taskRuntime, /next_restore_attempt_id: u64/);
  assert.match(taskRuntime, /late_terminal_event_count: u64/);
  assert.doesNotMatch(
    taskRuntime,
    /durable_mutation_state: DurableMutationState/,
  );
  assert.doesNotMatch(taskRuntime, /pub fn observeDurableCommit\(/);
  assert.doesNotMatch(
    taskRuntime,
    /Workbench|product_control_executor|@import\("(?:metawork_app|metawork_bridge|native_sdk|metask_agentcore)"\)/,
  );
  assert.match(projection, /task_runtime: task_runtime\.Runtime/);
  assert.doesNotMatch(
    projection,
    /\n\s+(?:tasks|task_failures|next_task_id|next_task_recent_order|next_restore_attempt_id|late_terminal_event_count|recovery_poisoned|agent_runtime_shutdown_complete):/,
  );
  assert.match(recoveryJob, /pub const CommitAuthority = struct/);
  assert.match(recoveryJob, /pub fn commitAllowed\(/);
  // Recovery settles its candidates in recovery_runtime.zig, Task's own
  // module.
  assert.match(
    read("src/product/task/recovery_runtime.zig"),
    /recovery_job\.commitAllowed\(/,
  );
  assert.doesNotMatch(
    recoveryJob,
    /route: agent\.SessionRestoreRoute|candidate\.route/,
  );
  assert.match(projection, /pub fn writeSnapshot\(/);
  assert.match(
    projection,
    /test "Product Control snapshot serializer matches the Renderer contract fixture"/,
  );
  assert.doesNotMatch(
    controlRoot,
    /pub const TaskPersistence(?:Commit|Health)?\b/,
  );
  assert.match(appStores, /product_task\.history\.Commit/);
  assert.match(executor, /identity: \*anyopaque,[\s\S]*context: \*anyopaque,/);
  assert.match(executor, /if \(item\.identity != identity\) continue;/);
});

test("Product MCP kernels have one physical home and isolate refresh workers", () => {
  const build = read("build.zig");
  const productMcp = read("src/product/mcp.zig");
  const configuration = read("src/product/mcp/configuration.zig");
  const state = read("src/product/mcp/state.zig");
  const policy = read("src/product/mcp/policy.zig");
  const view = read("src/product/mcp/view.zig");
  const ports = read("src/product/mcp/ports.zig");
  const refreshJob = read("src/product/mcp/refresh_job.zig");
  const runtime = read("src/product/mcp/runtime.zig");
  const controlRoot = read("src/product/control.zig");
  const controlRuntime = read("src/product/control/runtime.zig");

  assert.equal(
    existsSync(
      new URL("src/product/mcp/testdata/mcp-http-endpoints.json", root),
    ),
    true,
  );
  assert.match(
    productMcp,
    /pub const contract = @import\("product_mcp_configuration"\)/,
  );
  assert.match(productMcp, /@import\("product_mcp_ports"\)/);
  assert.match(productMcp, /@import\("product_mcp_runtime"\)/);
  assert.match(productMcp, /pub const Runtime = runtime_module\.Runtime/);
  assert.match(productMcp, /pub const Ports = ports_module\.Ports/);
  assert.match(productMcp, /pub const testing = runtime_module\.testing/);
  assert.doesNotMatch(
    productMcp,
    /product_mcp_(?:state|policy|view|refresh_job)|pub const (?:state|policy|view|refresh_job|runtime|ports)\b/,
  );
  assert.match(configuration, /@import\("agent_mcp_http_protocol"\)/);
  assert.doesNotMatch(configuration, /@import\("metawork_agent"\)/);
  // Product MCP state intentionally consumes MetaWork Agent's public
  // Activation/Selection surface; the AgentCore SDK remains forbidden here.
  assert.match(state, /@import\("metawork_agent_contract"\)/);
  assert.match(state, /@import\("product_mcp_configuration"\)/);
  assert.doesNotMatch(
    state,
    /McpRefreshJob|product_control_executor|std\.Thread/,
  );
  for (const field of [
    "refresh_request_generation",
    "refresh_pending",
    "refresh_deadline_ms",
  ]) {
    assert.match(state, new RegExp(`\\b${field}\\b`));
  }
  assert.doesNotMatch(state, /\brefresh_pending_blocks_admission\b/);
  assert.doesNotMatch(runtime, /\bblocksNewTaskAdmission\b/);
  assert.match(state, /pub fn mcpRefreshDelayMs/);
  assert.match(state, /pub fn mcpRefreshDeadlineMs/);
  // Product MCP policy prepares Agent-owned allowlist values and returns
  // borrowed Selection facts, but never owns an Agent runtime or worker.
  assert.match(policy, /@import\("metawork_agent_contract"\)/);
  assert.match(policy, /@import\("product_mcp_configuration"\)/);
  assert.match(policy, /@import\("product_mcp_state"\)/);
  assert.doesNotMatch(
    policy,
    /McpRefreshJob|product_control_executor|std\.Thread|pub const Workbench|createMcpAdmissionSelection|commitPrepared|bumpRevision|mcp_refresh_timer/,
  );
  for (const name of [
    "validAuthorizationTransition",
    "serverMutationBusy",
    "preparePendingReauthorization",
    "serverToolsForAdmission",
    "buildOauthRefreshBinding",
    "buildRefreshAllowlists",
    "replaceAdmission",
    "blockAdmissionForCurrentState",
    "nextOauthExpiry",
    "selectionForNewTask",
    "recoveryGeneration",
  ]) {
    assert.match(policy, new RegExp(`pub fn ${name}\\b`));
  }
  assert.match(view, /@import\("product_mcp_configuration"\)/);
  assert.match(view, /@import\("product_mcp_state"\)/);
  assert.doesNotMatch(view, /@import\("metawork_agent"\)/);
  assert.match(view, /pub fn writeProjection/);
  assert.match(view, /pub const TextProjection/);
  assert.match(view, /refresh_job_active: bool/);
  assert.doesNotMatch(view, /mcp_refresh_job/);
  assert.doesNotMatch(
    view,
    /McpRefreshJob|product_control_executor|std\.Thread|pub const McpProductState/,
  );
  assert.match(ports, /pub const Executor = struct/);
  assert.match(ports, /pub const Catalog = struct/);
  assert.match(ports, /pub const Timer = struct/);
  assert.match(ports, /pub const Notifier = struct/);
  assert.doesNotMatch(
    ports,
    /@import\("metawork_product_control"\)|@import\("product_control_executor"\)|std\.Thread|\*agent\.Runtime/,
  );
  assert.match(refreshJob, /pub const Job = struct/);
  assert.match(refreshJob, /pub fn execute/);
  assert.match(refreshJob, /pub fn cancel/);
  assert.match(refreshJob, /executorJob/);
  assert.doesNotMatch(
    refreshJob,
    /\b(?:workbench|runtime|state):\s*\*|@import\("product_control_executor"\)|std\.Thread/,
  );
  assert.match(runtime, /pub const Runtime = struct/);
  assert.match(runtime, /state: state_module\.McpProductState/);
  assert.match(runtime, /refresh_job: \?\*refresh_job\.Job/);
  assert.match(runtime, /pub const testing = if \(builtin\.is_test\) struct/);
  assert.match(runtime, /pub const State = state_module\.McpProductState/);
  assert.match(runtime, /pub const RefreshJob = refresh_job\.Job/);
  for (const name of [
    "requestRefresh",
    "syncRefreshJob",
    "beginConnectionTest",
    "beginConfigurationApply",
    "completeConfigurationApply",
    "rearmRefreshTimer",
    "beginShutdown",
    "finishShutdownAfterExecutorJoin",
    "requireOauthReauthorization",
    "beginAuthorization",
    "authorizeOauth",
    "beginOauthDynamicRegistration",
    "completeOauthCodeExchange",
    "beginOauthRefresh",
    "completeOauthRefresh",
    "clearOauthOperation",
    "recoverOauthOperation",
    "createHttpServer",
    "updateHttpConnection",
    "captureStaticSecret",
    "removeServer",
  ]) {
    assert.match(runtime, new RegExp(`pub fn ${name}\\b`));
  }
  assert.doesNotMatch(
    runtime,
    /@import\("metawork_product_control"\)|@import\("metawork_app"\)|@import\("metawork_bridge"\)|@import\("metawork_account"\)|native_sdk|std\.Thread|\bworkbench:\s*\*/,
  );
  assert.match(build, /addImport\("metawork_product_mcp", product_mcp\)/);
  assert.match(build, /src\/product\/mcp\/view\.zig/);
  assert.match(build, /src\/product\/mcp\/policy\.zig/);
  assert.match(
    build,
    /product_mcp_policy\.addImport\("metawork_agent_contract", agent_contract\)/,
  );
  assert.match(
    build,
    /product_mcp_policy\.addImport\("product_mcp_configuration", mcp_configuration\)/,
  );
  assert.match(
    build,
    /product_mcp_policy\.addImport\("product_mcp_state", product_mcp_state\)/,
  );
  assert.match(
    build,
    /product_mcp_view\.addImport\("product_mcp_configuration", mcp_configuration\)/,
  );
  assert.match(
    build,
    /product_mcp_view\.addImport\("product_mcp_state", product_mcp_state\)/,
  );
  assert.match(build, /"test-product-mcp-view"/);
  assert.match(build, /"test-product-mcp-policy"/);
  assert.match(build, /"test-product-mcp-refresh-job"/);
  assert.match(build, /"test-product-mcp-runtime"/);
  assert.match(
    build,
    /product_mcp_refresh_job\.addImport\("product_mcp_ports", product_mcp_ports\)/,
  );
  assert.match(
    build,
    /product_mcp_runtime\.addImport\("product_mcp_refresh_job", product_mcp_refresh_job\)/,
  );
  assert.match(
    build,
    /product_mcp_runtime\.addImport\("product_mcp_view", product_mcp_view\)/,
  );
  for (const internal of ["state", "policy", "view", "refresh_job"]) {
    assert.doesNotMatch(
      build,
      new RegExp(`product_mcp\\.addImport\\("product_mcp_${internal}",`),
    );
  }
  assert.match(
    build,
    /product_mcp\.addImport\("product_mcp_ports", product_mcp_ports\)/,
  );
  assert.match(
    build,
    /product_mcp\.addImport\("product_mcp_runtime", product_mcp_runtime\)/,
  );
  assert.match(build, /"Product Control snapshot serializer"/);
  assert.match(
    controlRuntime,
    /const product_mcp = @import\("metawork_product_mcp"\)/,
  );
  assert.match(
    controlRuntime,
    /const mcp_configuration = product_mcp\.contract/,
  );
  assert.match(controlRuntime, /const mcp_ports = product_mcp/);
  assert.match(controlRuntime, /const mcp_runtime = product_mcp/);
  assert.match(controlRuntime, /const mcp_testing = product_mcp\.testing/);
  assert.doesNotMatch(
    controlRuntime,
    /product_mcp\.(?:configuration|state|policy|view|ports|refresh_job|runtime)|\bMcpProductState\b|\bMcpRefreshJob\b|\bmcp_policy\b/,
  );
  assert.match(controlRuntime, /mcp_runtime\.writeProjection/);
  for (const name of [
    "selectionForNewTask",
    "recoveryAuthority",
    "authorityStable",
    "recoveryGeneration",
    "writeConnectionApprovalDetails",
    "validateSecretCapture",
    "capabilities",
  ]) {
    assert.match(runtime, new RegExp(`pub fn ${name}\\b`));
  }
  assert.doesNotMatch(
    controlRuntime,
    /fn mcpAvailability|fn mcpRuntimeServerStatus|fn mcpProjectionRedacted|fn mcpAuthorizationStatus|fn mcpNewTaskAccess/,
  );
  assert.doesNotMatch(
    controlRuntime,
    /fn validMcpAuthorizationTransition|fn mcpServerMutationBusy|fn mcpPendingReauthorization|fn mcpScopeSetAddsRequirement|fn prepareMcpPendingReauthorization|fn installMcpPendingReauthorization|fn mcpServerToolsForAdmission|fn buildMcpOauthRefreshBinding|fn buildMcpRefreshAllowlists|fn mcpExpectedGenerationMatches|fn replaceMcpAdmission|fn blockMcpAdmissionForCurrentState|fn recoveryMcpGeneration/,
  );
  // The refresh job's outcome, the catalog's freshness and the refresh
  // timer are MCP's: Control only forwards a wake to them (PR 5, S11). It
  // used to pin Control's own forwarders by name.
  for (const name of ["syncRefreshJob", "syncFreshness", "rearmRefreshTimer"]) {
    assert.match(runtime, new RegExp(`pub fn ${name}\\b`));
  }
  assert.doesNotMatch(
    controlRuntime,
    /fn (?:armRefreshRetry|armRefreshAt|refreshRetryDelay)\b|refresh_timer\.arm/,
  );
  assert.doesNotMatch(
    controlRuntime,
    /fn commitMcpMutation|fn mcpAdmissionForTarget|\.prepare(?:Create|Update|Remove|Approve|Capture|Oauth|Begin|Complete|Clear|Require)[A-Z]|\.commitPrepared(?:Mutation|OauthOperationState)/,
  );
  assert.doesNotMatch(
    controlRuntime,
    /fn executeMcpRefreshJob|fn cancelMcpRefreshJob/,
  );
  assert.doesNotMatch(
    controlRuntime,
    /fn requestMcpCatalogRefresh|fn startPendingMcpCatalogRefresh/,
  );
  assert.doesNotMatch(
    controlRuntime,
    /agent_runtime\.createMcpAdmissionSelection/,
  );
  assert.doesNotMatch(controlRoot, /workbench_mcp_configuration/);
  assert.doesNotMatch(controlRoot, /pub const McpConfigurationFileStore/);
  assert.doesNotMatch(controlRoot, /pub const McpManagementOutcome/);
  assert.doesNotMatch(controlRoot, /pub const McpRefreshTimer/);
  assert.doesNotMatch(controlRoot, /pub const McpOauthRefreshBinding/);
  assert.match(controlRuntime, /mcp: \?mcp_runtime\.Runtime/);
  assert.doesNotMatch(controlRuntime, /mcp_refresh_job: \?\*McpRefreshJob/);
  assert.doesNotMatch(
    controlRuntime,
    /^\s*mcp_refresh_timer: McpRefreshTimer,/m,
  );
});

test("Product Account owns Metask protocol without a concrete HTTP client", () => {
  const accountSource = [
    "src/product/account.zig",
    ...zigFiles("src/product/account/"),
  ]
    .map(read)
    .join("\n");
  const adapter = read("src/app/metask_http_transport.zig");
  const http = read("src/foundation/http/transport.zig");
  const app = read("src/app.zig");

  assert.doesNotMatch(accountSource, /std\.http\.Client|StdHttpTransport/);
  assert.match(adapter, /@import\("metawork_http_transport"\)/);
  assert.match(http, /std\.http\.Client/);
  assert.doesNotMatch(adapter, /std\.http\.Client/);
  assert.match(adapter, /pub const Adapter = struct/);
  assert.match(app, /account_http\.accountTransport\(\)/);
});

test("Account owns platform ports while Application binds Native SDK effects", () => {
  const accountSource = [
    "src/product/account.zig",
    ...zigFiles("src/product/account/"),
  ]
    .map(read)
    .join("\n");
  const ports = read("src/product/account/ports.zig");
  const runtime = read("src/product/account/runtime.zig");
  const binding = read("src/app/account_platform_binding.zig");
  const app = read("src/app.zig");

  assert.doesNotMatch(
    accountSource,
    /@import\("native_sdk"\)|PlatformServices/,
  );
  assert.doesNotMatch(accountSource, /account_platform_binding|src\/app\//);
  assert.match(ports, /pub const Platform = struct/);
  assert.match(ports, /credentials: credential_store\.Backend/);
  assert.match(ports, /authorization_url: AuthorizationUrl/);
  assert.match(ports, /timer: Timer/);
  assert.doesNotMatch(ports, /ModelCredentialVault|model_credentials/);
  assert.match(runtime, /@import\("account_ports"\)/);
  assert.doesNotMatch(
    runtime,
    /account_path|account_dir|AccountDirectoryUnavailable/,
  );
  assert.match(binding, /runtime: \*native_sdk\.Runtime/);
  assert.match(binding, /pub fn ports\(self: \*Adapter\) ports_api\.Platform/);
  assert.doesNotMatch(
    binding,
    /account_path|account_dir|createDirPathOpen|AccountDirectoryUnavailable/,
  );
  assert.doesNotMatch(binding, /preference|Preference|model|Model/);
  assert.match(binding, /\.set_refresh_token_fn = setRefreshToken/);
  assert.match(binding, /\.get_refresh_token_fn = getRefreshToken/);
  assert.match(binding, /\.delete_refresh_token_fn = deleteRefreshToken/);
  assert.match(app, /account_platform_binding\.Adapter\.init/);
  assert.match(app, /models_management\.start\(\s*self\.modelsFiles\(\),/);
  assert.match(
    app,
    /coordinator\.shutdown\(\);[\s\S]*coordinator\.drain\(\);[\s\S]*binding\.deinit\(\)/,
  );
});

test("OAuth mechanics are neutral while callers own policy and Application owns sockets", () => {
  const accountSource = [
    "src/product/account.zig",
    ...zigFiles("src/product/account/"),
  ]
    .map(read)
    .join("\n");
  const policy = read("src/product/account/loopback.zig");
  const transport = read("src/foundation/oauth/loopback_transport.zig");
  const loginAttempt = read("src/product/account/login_attempt.zig");
  const mcpOauth = read("src/app/mcp_oauth.zig");
  const oauthMechanics = read("src/foundation/oauth/mechanics.zig");
  const oauthLoopback = read("src/foundation/oauth/loopback.zig");
  const build = read("build.zig");

  assert.doesNotMatch(
    accountSource,
    /std\.Io\.net\.Server|\.listen\(|\.accept\(|std\.http\.Server/,
  );
  assert.match(policy, /pub const RequestSink = mechanics\.RequestSink/);
  assert.match(policy, /pub const CallbackPolicy = struct/);
  assert.match(policy, /oauth\.parseCallbackTargetValidated/);
  assert.match(transport, /listener: std\.Io\.net\.Server/);
  assert.match(transport, /pub const Adapter = struct/);
  assert.match(transport, /sink\.handle/);
  assert.match(
    transport,
    /var read_buffer:[\s\S]*?defer std\.crypto\.secureZero\(u8, &read_buffer\);/,
  );
  assert.match(loginAttempt, /loopback_endpoint: loopback\.Endpoint/);
  assert.match(mcpOauth, /oauth_loopback_transport\.Server/);
  assert.match(oauthMechanics, /pub const AttemptMaterial = struct/);
  assert.match(oauthMechanics, /std\.crypto\.timing_safe\.eql/);
  assert.match(oauthLoopback, /pub const RequestSink = struct/);
  assert.match(mcpOauth, /const CallbackPolicy = struct/);
  assert.match(mcpOauth, /const callback_path = "\/auth\/callback"/);
  assert.doesNotMatch(
    [mcpOauth, transport].join("\n"),
    /@import\("account_(?:oauth|loopback)"\)/,
  );
  assert.doesNotMatch(
    build,
    /mcp_oauth\.addImport\("account_(?:oauth|loopback)"/,
  );
  assert.match(build, /mcp_oauth\.addImport\("metawork_oauth_mechanics"/);
  assert.match(build, /mcp_oauth\.addImport\("metawork_oauth_loopback"/);
});

test("Product history schema consumes only the Foundation SQL contract", () => {
  const build = read("build.zig");
  const schemaFile = "src/product/control/persistence/schema.zig";

  // Product reaches SQL only through the history schema, and never the backend.
  assert.deepEqual(
    zigFiles("src/product/").filter((file) =>
      /@import\("metawork_storage_sql"\)/.test(read(file)),
    ),
    [schemaFile],
  );
  assertNoImports(
    [schemaFile],
    [
      "metawork_storage_sqlite",
      "metawork_storage",
      "metawork_app",
      "metawork_agent",
      "metawork_product_control",
      "native_sdk",
    ],
  );
  assert.doesNotMatch(
    read(schemaFile),
    /@cImport|sqlite3|Database\.create|\.mutate\(|\.query\(/,
  );
  assert.match(read(schemaFile), /sql\.validMigrations\(migrations\)/);
  assert.match(
    read(schemaFile),
    /@embedFile\("migrations\/0001_task_history\.sql"\)/,
  );

  const sources = moduleRootSources(build);
  assert.deepEqual(
    moduleImportEdges(build)
      .filter(
        (edge) =>
          edge.target === "metawork_storage_sql" &&
          (sources.get(edge.owner) ?? "").startsWith("src/product/"),
      )
      .map((edge) => edge.owner),
    ["product_control_history_schema"],
  );
  assert.deepEqual(
    [
      ...build.matchAll(
        /\b([A-Za-z_]\w*)\.addImport\("product_control_history_schema",/g,
      ),
    ].map((match) => match[1]),
    [
      "history_schema_fixture_module",
      "history_schema_tests_module",
      "product_control",
    ],
  );
  assert.match(build, /"test-product-history-schema"/);
  assert.match(
    build,
    /artifacts\.tests\.step\.dependOn\(&history_schema_tests_run\.step\)/,
  );
});

test("AgentCore SDK access is restricted to Agent modules and the test fixture", () => {
  const nonAgentFiles = zigFiles("src/").filter(
    (file) => file !== "src/agent.zig" && !file.startsWith("src/agent/"),
  );
  assertNoImports(nonAgentFiles, ["metask_agentcore"]);
  // Product reaches Agent only through the contract module. Naming the
  // implementation would put the AgentCore archive back on Product's link
  // line, which is the whole reason the contract module exists.
  assertNoImports(zigFiles("src/product/"), ["metawork_agent"]);

  const build = read("build.zig");
  const bundleVerifier = read("build_support/agentcore_bundle.zig");
  const bundlePolicy = read("scripts/agentcore-package.mjs");
  const receivers = [
    ...build.matchAll(
      /\b([A-Za-z_]\w*)\s*\.\s*addImport\s*\(\s*"metask_agentcore"\s*,/g,
    ),
  ]
    .map((match) => match[1])
    .sort();
  assert.deepEqual(
    receivers,
    [
      "agent_catalog",
      "agent_checkpoint",
      "agent_checkpoint_restore",
      "agent_contract",
      "agent_mcp_connector",
      "agent_mcp_catalog",
      "agent_mcp_runtime",
      "event_pump",
      "event_sink",
      "fixture",
      "session",
    ].sort(),
  );
  // The archive belongs to the one module that reaches the ABI entry point.
  // Every other receiver above needs the declarations or the JSON codec only,
  // and must not drag a 9.8 MB static archive onto its consumers' link lines:
  // that is what lets Product compile without it.
  const archiveReceivers = [
    ...build.matchAll(/([A-Za-z_]\w*)\s*\.\s*addObjectFile\s*\(/g),
  ].map((match) => match[1]);
  assert.deepEqual(archiveReceivers, ["session"]);
  assert.match(
    build,
    /session\.addObjectFile\(\.\{ \.cwd_relative = bundle\.static_library \}\)/,
  );
  const buildManifest = read("build.zig.zon");
  assert.match(build, /target\.abi != \.msvc/);
  for (const source of [build, buildManifest, bundleVerifier, bundlePolicy]) {
    assert.doesNotMatch(
      source,
      /(?:aarch64|x86_64)-windows-gnu|windows-gnullvm/,
    );
  }
});

test("the locked AgentCore bindings assemble the module build.zig replicates", () => {
  const { root: packageRoot, id: target } = agentCoreLocation(
    fileURLToPath(root),
  );
  const drift = "Review wireAgentCore against the installed SDK module graph";
  const source = readFileSync(
    join(packageRoot, "bindings/zig/build.zig"),
    "utf8",
  );
  // The binding's module graph: the module it exports as `metask_agentcore`,
  // its root source and the source of every module it imports, by import
  // name. A source is named relative to the binding's own directory, either
  // as `b.path("src/x.zig")` or from the package root as
  // `root.path(b, x_file)`, where `root` is the package root and
  // `const x_file = "bindings/zig/src/x.zig"`. Any other spelling stays
  // unresolved and fails the comparison below.
  const packageRoots = new Set(
    [
      ...source.matchAll(
        /\bconst (\w+): std\.Build\.LazyPath = \.\{ \.cwd_relative = package_root \};/g,
      ),
    ].map((match) => match[1]),
  );
  const constants = new Map(
    [...source.matchAll(/\bconst (\w+) = "([^"]+)";/g)].map((match) => [
      match[1],
      match[2],
    ]),
  );
  const bindingSource = (expression) => {
    const own = /^b\.path\("([^"]+)"\)$/.exec(expression);
    if (own) return own[1];
    const named = /^(\w+)\.path\(b, (\w+)\)$/.exec(expression);
    const path = named && packageRoots.has(named[1]) && constants.get(named[2]);
    return path && path.startsWith("bindings/zig/")
      ? path.slice("bindings/zig/".length)
      : `unresolved ${expression}`;
  };
  const sdkModules = new Map(
    [
      ...source.matchAll(
        /\bconst (\w+) = b\.(?:createModule\(|addModule\("[^"]+", )\.\{\s*\.root_source_file = ([^\n]+?),\n/g,
      ),
    ].map((match) => [match[1], bindingSource(match[2])]),
  );
  const exported =
    /\bconst (\w+) = b\.addModule\("metask_agentcore", \.\{/.exec(source)?.[1];
  assert.ok(exported, `${target}: ${drift}`);
  const sdkGraph = {
    root: sdkModules.get(exported),
    imports: Object.fromEntries(
      [
        ...source.matchAll(
          new RegExp(`\\b${exported}\\.addImport\\("([^"]+)", (\\w+)\\)`, "g"),
        ),
      ]
        .map((match) => [match[1], sdkModules.get(match[2])])
        .sort(([a], [b]) => a.localeCompare(b)),
    ),
  };
  assert.deepEqual(
    [sdkGraph.root, ...Object.values(sdkGraph.imports)].sort(),
    ["src/protocol.zig", "src/root.zig", "src/types.zig"],
    `${target}: ${drift}`,
  );
  assert.deepEqual(
    sdkGraph,
    {
      root: "src/root.zig",
      imports: {
        metask_agentcore_protocol: "src/protocol.zig",
        metask_agentcore_types: "src/types.zig",
      },
    },
    `${target}: ${drift}`,
  );
  assert.match(
    source,
    new RegExp(`\\b${exported}\\.addObjectFile\\(`),
    `${target}: ${drift}`,
  );
  // And our side composes the same graph from the same three sources.
  const build = read("build.zig");
  const opens = build.indexOf("const sdk_types = b.createModule(");
  const closes = build.indexOf("sdk.link_libc = bundle.link_libc;");
  assert.ok(
    opens >= 0 && closes > opens,
    "build.zig no longer composes the AgentCore module between sdk_types and sdk.link_libc",
  );
  const replication = build.slice(opens, closes);
  const ourModules = new Map(
    [
      ...replication.matchAll(
        /\bconst (\w+) = b\.createModule\(\.\{\s*\.root_source_file = \.\{ \.cwd_relative = b\.pathJoin\(&\.\{ bundle\.bindings_source_root, "([^"]+)" \}\) \},/g,
      ),
    ].map((match) => [match[1], `src/${match[2]}`]),
  );
  const ours = {
    root: ourModules.get("sdk"),
    imports: Object.fromEntries(
      [...replication.matchAll(/\bsdk\.addImport\("([^"]+)", (\w+)\)/g)]
        .map((match) => [match[1], ourModules.get(match[2])])
        .sort(([a], [b]) => a.localeCompare(b)),
    ),
  };
  assert.deepEqual(ours, sdkGraph, `build.zig: ${drift}`);
});

test("MetaWork Agent capability shaping stays private to Agent", () => {
  const agentRoot = read("src/agent.zig");
  const sessionApi = read("src/agent/session.zig");
  const capabilities = read("src/agent/capabilities.zig");
  const agentSource = ["src/agent.zig", ...zigFiles("src/agent/")]
    .map(read)
    .join("\n");
  const applicationAndProduct = [
    "src/app.zig",
    ...zigFiles("src/app/"),
    "src/product/control.zig",
  ]
    .map(read)
    .join("\n");

  assert.match(capabilities, /pub const Builtin = enum/);
  assert.match(capabilities, /\.ask_question => false/);
  assert.doesNotMatch(agentRoot, /capabilities|builtins|allowed_tools/);
  assert.doesNotMatch(
    agentSource,
    /\b(?:[Ww]orkbench(?:\b|_)|Product Control|Product layer|Product owners?|Renderer transport|Application Transport)\b/,
  );
  assert.doesNotMatch(sessionApi, /allowed_tools|respondAnswers/);
  assert.doesNotMatch(
    applicationAndProduct,
    /BuiltinToolProfile|builtin_tool_profile|builtinToolsForProfile|AskUserQuestion/,
  );
});

test("all active test roots are connected without test-count assertions", () => {
  const build = read("build.zig");
  const externalTests = zigFiles("tests/").filter(
    (path) => !path.startsWith("tests/support/"),
  );
  for (const path of externalTests) {
    assert.ok(build.includes(`"${path}"`), `${path} is absent from build.zig`);
  }

  const inlineAgentTests = zigFiles("src/agent/").filter((path) =>
    /^\s*test(?:\s+"|\s*\{)/m.test(read(path)),
  );
  const sessionRoot = read("src/agent/session.zig");
  const completionRoot = read("src/agent/completion.zig");
  const linkRoot = read("src/agent/link.zig");
  for (const path of inlineAgentTests) {
    if (build.includes(`"${path}"`)) continue;
    if (path.startsWith("src/agent/link/")) {
      const relative = path.slice("src/agent/link/".length, -4);
      assert.match(
        linkRoot,
        new RegExp(`@import\\("link/${relative}\\.zig"\\)`),
        `${path} is not aggregated by link.zig`,
      );
      continue;
    }
    if (path.startsWith("src/agent/completion/")) {
      const relative = path.slice("src/agent/completion/".length, -4);
      assert.match(
        completionRoot,
        new RegExp(`@import\\("completion/${relative}\\.zig"\\)`),
        `${path} is not aggregated by completion.zig`,
      );
      continue;
    }
    const relative = path.slice("src/agent/session/".length, -4);
    assert.match(
      sessionRoot,
      new RegExp(`_ = session_${relative}\\s*;`),
      `${path} is not aggregated by session.zig`,
    );
  }
  assert.match(
    build,
    /artifacts\.tests\.step\.dependOn\(&b\.addRunArtifact\(tests\)\.step\)/,
  );
  assert.match(build, /addLifecycleTests\([\s\S]*&artifacts\.tests\.step/);
  assert.match(build, /default_step\.dependOn\(&run\.step\)/);
});

test("Renderer Bridge catalogs and contract identity are exact mirrors", () => {
  const zigCommands = read("src/bridge/commands.zig");
  const rendererCommands = read("frontend/src/contracts/commands.ts");
  const appManifest = read("app.zon");
  const commandPattern =
    /"(metawork\.[A-Za-z][A-Za-z0-9]*(?:\.[A-Za-z][A-Za-z0-9]*)+)"/g;
  const catalog = (source) =>
    [
      ...new Set(
        [...source.matchAll(commandPattern)]
          .map((match) => match[1])
          .filter((name) => name !== "metawork.renderer-bridge"),
      ),
    ].sort();

  assert.deepEqual(catalog(rendererCommands), catalog(zigCommands));
  assert.deepEqual(catalog(appManifest), catalog(zigCommands));
  assert.match(zigCommands, /contract_id = "metawork\.renderer-bridge"/);
  assert.match(zigCommands, /contract_revision: u32 = 1/);
  assert.match(
    rendererCommands,
    /RENDERER_BRIDGE_CONTRACT_ID = "metawork\.renderer-bridge"/,
  );
  assert.match(rendererCommands, /RENDERER_BRIDGE_CONTRACT_REVISION = 1/);
  assert.doesNotMatch(zigCommands + rendererCommands, /metawork\.sessions\./);
});

function usesStandardLog(source) {
  const code = source
    .replace(/@"([A-Za-z_]\w*)"/gu, "$1")
    .replace(/@import\s*\(\s*"std"\s*\)/gu, "std");
  const name = /(?:@"[^"\n]+"|\b[A-Za-z_]\w*)/.source;
  const members = [
    ...code.matchAll(new RegExp(`(${name})\\s*\\.\\s*log\\b`, "gu")),
  ];
  if (!members.length) return false;
  const bindings = [
    ...code.matchAll(
      new RegExp(`\\bconst\\s+(${name})\\s*=\\s*(${name})\\s*;`, "gu"),
    ),
  ];
  const standard = new Set(["std"]);
  // Zig declarations can refer to aliases declared later in the same file.
  for (const parent of standard)
    for (const [, alias, value] of bindings)
      if (value === parent) standard.add(alias);
  return members.some(([, receiver]) => standard.has(receiver));
}

/**
 * Comparisons of the folder a shared Task was saved in, letter by letter. The
 * folder may have been moved since, with a link left in its place: whether it
 * is the one in use, only `saved_change.sameDirectory` tells. Finds a `.root`
 * given to a comparison in a file that knows shared Tasks, also by the name of
 * a constant it was put in, or of a parameter it is passed as in that file.
 */
function storedFolderComparisons(file, source) {
  if (file === "src/agent/session/saved_change.zig") return [];
  const code = zigWithoutTests(source).replace(/\/\/[^\n]*/gu, "");
  if (
    !/\b(?:shared_session|saved_change|[sS]haredTarget|UnmadeSession)\b|\bdurable\.shared\b/u.test(
      code,
    )
  )
    return [];
  // From the bracket at `open` to the one that closes it.
  const bracketed = (open) => {
    const [start, stop] = code[open] === "(" ? "()" : "{}";
    let end = open + 1;
    for (let depth = 1; end < code.length && depth > 0; end += 1)
      depth += code[end] === start ? 1 : code[end] === stop ? -1 : 0;
    return code.slice(open, end);
  };
  const names = [
    ...code.matchAll(
      /\b(?:const|var)\s+(\w+)\s*(?::[^=;]+)?=\s*[^;{]*\.root\b\s*(?:orelse[^;]*)?;/gu,
    ),
  ].map(([, name]) => name);
  const scopes = [{ text: code, names }];
  for (const [declared, name] of code.matchAll(/\bfn\s+(\w+)\(/gu)) {
    const at = code.indexOf(declared) + declared.length - 1;
    const parameters = bracketed(at);
    const calls = [
      ...code.matchAll(new RegExp(`(?<!fn\\s)\\b${name}\\(`, "gu")),
    ].map((call) => bracketed(call.index + call[0].length - 1));
    const passed = [...parameters.matchAll(/(\w+)\s*:/gu)]
      .map(([, parameter]) => parameter)
      .filter((_, index) =>
        calls.some((call) =>
          /\.root$/u.test(call.slice(1, -1).split(",")[index]?.trim() ?? ""),
        ),
      );
    if (passed.length > 0)
      scopes.push({
        text: bracketed(code.indexOf("{", at + parameters.length)),
        names: passed,
      });
  }
  const found = new Set();
  for (const scope of scopes) {
    const stored = new RegExp(
      `\\.root\\b${scope.names.map((name) => `|(?<![.\\w])${name}\\b`).join("")}`,
      "u",
    );
    for (const call of scope.text.matchAll(
      /\b(?:mem\.(?:eql|order|startsWith|endsWith|indexOf)|ascii\.\w*IgnoreCase|spelledAlike)(?=\()/gu,
    )) {
      let end = call.index + call[0].length + 1;
      for (let depth = 1; end < scope.text.length && depth > 0; end += 1)
        depth += scope.text[end] === "(" ? 1 : scope.text[end] === ")" ? -1 : 0;
      const text = scope.text.slice(call.index, end);
      if (stored.test(text)) found.add(`${file}: ${text}`);
    }
  }
  return [...found];
}

/**
 * Where the same spelling saves asking the disk, and another decides nothing:
 * an opening then waits for a look, and folders are listed once more.
 */
const spelledAlikeUses = new Set([
  "src/product/control/shared_watch.zig: spelledAlike(root, target.root)",
  "src/product/control/shared_watch.zig: spelledAlike(known.root, root)",
  "src/product/task/sharing_runtime.zig: spelledAlike(known, saved.root)",
]);

test("only one function tells whether a shared Task's folder is the one in use", () => {
  const found = zigFiles("src/").flatMap((file) =>
    storedFolderComparisons(file, read(file)),
  );
  assert.deepEqual(new Set(found), spelledAlikeUses);
});

test("the shared folder rule rejects comparisons letter by letter", () => {
  const knows = 'const saved_change = @import("x");\n';
  for (const source of [
    "if (std.mem.eql(u8, session.root, directory)) {}",
    "const same = std.mem.eql(u8, folder orelse return, (binding.root));",
    "if (std.ascii.eqlIgnoreCase(task.durable.shared.binding().?.root, root)) {}",
    "const kept = target.root;\nif (!mem.eql(u8, root, kept)) {}",
    "if (saved_change.spelledAlike(binding.root, root)) return .same;",
    "fn elsewhere(root: []const u8, saved: []const u8) bool {\n  return !std.mem.eql(u8, saved, root);\n}\nconst moved = elsewhere(root, target.root);",
  ])
    assert.equal(
      storedFolderComparisons("src/product/x.zig", knows + source).length,
      1,
      source,
    );
  for (const source of [
    "const same = try saved_change.sameDirectory(arena, io, root, binding.root);",
    "if (std.mem.eql(u8, id, &binding.session_id)) use(binding.root);",
    "// std.mem.eql(u8, binding.root, root)",
    'test "a" { try expect(std.mem.eql(u8, binding.root, root)); }',
  ])
    assert.deepEqual(
      storedFolderComparisons("src/product/x.zig", knows + source),
      [],
      source,
    );
  // Folders of something else, in a file that knows nothing of shared Tasks.
  assert.deepEqual(
    storedFolderComparisons(
      "src/product/x.zig",
      "std.mem.eql(u8, info.root, root)",
    ),
    [],
  );
});

test("product logging uses registered events", () => {
  for (const file of zigFiles("src/"))
    assert.equal(usesStandardLog(read(file)), false, file);
});

test("the logging guard rejects standard logging including aliases and other scopes", () => {
  for (const source of [
    'std.log.warn("x", .{});',
    'const L = std.log; L.info("x", .{});',
    "std.log.scoped(.updates)",
    '@import("std").log',
    'const standard = @import("std"); const L = standard.log; L.warn("x", .{});',
    'std.@"log".warn("x", .{});',
    'const L = S.@"log"; const S = @"std lib"; const @"std lib" = @import("std");',
  ])
    assert.equal(usesStandardLog(source), true, source);
  for (const source of [
    "logging.warn(event, fields);",
    "rule.info();",
    "std.log2(x)",
    'const other = @import("other"); other.@"log"();',
  ])
    assert.equal(usesStandardLog(source), false, source);
});

test("only the typed logging contract submits fields to the sink", () => {
  const files = [...zigFiles("src/"), ...zigFiles("tests/")];
  for (const pattern of [
    /\bFields\s*\.\s*legacy\b|\.\s*legacy\s*\(/,
    /\.\s*submitLegacy\b/,
  ]) {
    assert.deepEqual(
      files.filter((file) => pattern.test(read(file))),
      [],
    );
  }
  assert.deepEqual(
    files.filter((file) => /\.emit_log_fn\b/.test(read(file))).sort(),
    ["src/foundation/log/contract.zig", "src/foundation/log/engine.zig"],
  );
  const contract = read("src/foundation/log/contract.zig");
  assert.doesNotMatch(contract, /\bpub\s+fn\s+submit\s*\(|^\s*submit\s*:/m);
  assert.match(
    contract,
    /pub fn record\(self: Sink, level: Level, comptime event: Event,/,
  );
});

test("Native SDK use needs no compatibility seam", () => {
  // Every former seam became a Native SDK path or moved to the owner that
  // needs it: the compatibility directory and its build wiring are gone.
  assert.ok(!existsSync(new URL("src/native_sdk_compat/", root)));
  assert.doesNotMatch(read("build.zig"), /native_sdk_compat|_compat"/);
  const window = read("src/app/window.zig");
  assert.doesNotMatch(window, /system_webview_drag_region|startWindowDrag/);
  assert.doesNotMatch(
    window + read("src/app/platform.zig"),
    /system_webview_resize|system_webview_startup_window|SetWindowsHookEx|SetWindowSubclass/,
  );
  // Single instance is the Native SDK's ownership, scoped to the data root,
  // with Application's own lease and texts; MetaWork's own launch protocol is
  // gone.
  for (const path of [
    "src/app/single_instance.zig",
    "src/app/single_instance_coordinator.zig",
  ])
    assert.ok(!existsSync(new URL(path, root)), `retired: ${path}`);
  assert.doesNotMatch(read("build.zig"), /test-installed-host/);
  // An HTML file opened in the default browser goes as its local web site,
  // through the system opener and only with the URL the site owner built:
  // http://127.0.0.1:<port>/<name>. Only from the root of a directory the
  // user chose does it go as a file, through Runtime.defaultApp and
  // Runtime.openPath.
  const asSite = read("src/app/platform.zig").match(
    /\n {4}fn opensAsSite\([\s\S]*?\n {4}\}\n/,
  )?.[0];
  assert.ok(asSite);
  assert.match(
    asSite,
    /return root == \.own or std\.mem\.indexOfScalar\(u8, relative, '\/'\) != null;/,
  );
  const platformAdapter = read("src/app/platform.zig");
  assert.doesNotMatch(
    platformAdapter,
    /AssocQueryString|ShellExecute|LSCopyDefaultApplication|LSOpenFromURLSpec|metawork_output_browser_handoff/,
  );
  const browserOpen = platformAdapter.match(
    /\.browser => if \(opensAsSite\(self\.root_kind, self\.relative\)\) try self\.openSite\(\) else \{[\s\S]*?\n {16}\},/,
  )?.[0];
  assert.ok(browserOpen);
  assert.match(
    browserOpen,
    /runtime\.defaultApp\("https", &browser\)[\s\S]*runtime\.openPath\(path, app\)/,
  );
  assert.doesNotMatch(browserOpen, /openExternalUrl|services_value/);
  const siteOpen = platformAdapter.match(
    /\n {8}fn openSite\(self: \*FileEffect\) !void \{[\s\S]*?\n {8}\}\n/,
  )?.[0];
  assert.ok(siteOpen);
  assert.match(
    siteOpen,
    /const url = sites\.activate\(site\) catch[\s\S]*services_value\.openExternalUrl\(url\) catch/,
  );
  assert.doesNotMatch(
    siteOpen,
    /openPath|defaultApp|directoryFileUrl|absolutePath|nativePath|"http/,
  );
  // The Task panel's web pages take it from the same site, and are the only
  // other place one goes: the adapter hands them the site and no URL.
  const sitePage = platformAdapter.match(
    /\n {8}fn showIn\(self: \*FileEffect, [\s\S]*?\n {8}\}\n/,
  )?.[0];
  assert.ok(sitePage);
  assert.match(
    sitePage,
    /output_file\.revalidateName\([\s\S]*sites\.activate\(site\);\s*pages\.openFile\(page\.id, page\.bounds, site, self\.relative\)/,
  );
  assert.doesNotMatch(
    sitePage,
    /openExternalUrl|openPath|absolutePath|\.url\(\)|"http/,
  );
  // The adapter activates a site in those two places, with what its worker
  // prepared; the URL is built only from the site owner's port and the name
  // the request rules accept.
  assert.equal([...platformAdapter.matchAll(/\.activate\(/g)].length, 2);
  // A file that is no web page is a site of that one file.
  assert.match(
    platformAdapter,
    /self\.site = if \(output_file\.openKind\(self\.relative\) == \.browser\)\s*try sites\.prepare\(self\.root, self\.root_kind, self\.relative, cancelled\)\s*else\s*try sites\.prepareAlone\(self\.root, self\.relative, cancelled\);/,
  );
  // What a Workspace's root is, and so how an HTML file in it opens and how
  // much of it a site serves, is Product's to say from the Workspace's kind.
  // The Renderer names none.
  assert.match(
    read("src/product/control/files.zig"),
    /fn rootKindOf\(kind: product_workspace\.Kind\) control_ports\.RootKind \{\s*return switch \(kind\) \{\s*\.automatic => \.own,\s*\.manual => \.chosen,/,
  );
  assert.doesNotMatch(
    read("src/bridge/dispatcher.zig").split(/\ntest "/u, 1)[0] +
      read("src/bridge/handlers.zig"),
    /RootKind|root_kind|own_root/,
  );
  // What the files run, before their tests.
  const production = (file) =>
    read(file).split("\nconst testing = std.testing;")[0];
  const siteOwner = production("src/app/web_site.zig");
  const siteRules = production("src/app/web_site_request.zig");
  assert.match(siteRules, /pub const loopback_host = "127\.0\.0\.1";/);
  assert.equal([...siteRules.matchAll(/"http:\/\//g)].length, 1);
  assert.doesNotMatch(siteOwner.replace('"http://".len', ""), /"http:\/\//);
  assert.match(
    siteRules,
    /writer\.print\("http:\/\/" \+\+ loopback_host \+\+ ":\{d\}\/", \.\{port\}\)/,
  );
  // A site listens on the loopback address only, through the exclusive
  // listener, never answers with CORS, and hands nothing to the system
  // itself.
  assert.match(siteOwner, /return loopback_listen\.listen\(port, 16\);/);
  assert.doesNotMatch(siteOwner, /\.listen\(io|reuse_address/);
  const listener = read("src/foundation/loopback_listen.zig").replace(
    /^\s*\/\/.*$/gm,
    "",
  );
  assert.match(listener, /const loopback_address: u32 = 0x7f00_0001;/);
  assert.match(listener, /\.address = \.\{ \.ip4 = \.loopback\(port\) \}/);
  assert.doesNotMatch(listener, /REUSEPORT|INADDR_ANY|\.unspecified/);
  assert.doesNotMatch(
    siteOwner + siteRules,
    /openExternalUrl|openPath|Access-Control-Allow|\.unspecified|0\.0\.0\.0|INADDR_ANY/,
  );
  // The Bridge and the Renderer never name a site, its port or its URL.
  assert.doesNotMatch(
    read("src/bridge/dispatcher.zig") +
      read("src/bridge/web_page.zig") +
      read("src/bridge.zig"),
    /web_site|WebSite|web-sites/,
  );
  // Of a page on its own site Application reports the file alone.
  assert.match(
    read("src/app/web_pages.zig"),
    /\.address = if \(shown == null\) address else null,\s*\.file = shown,/,
  );
  // The WebView engine comes from the SDK, no process reads the system
  // language, and ⌘Q is an ordinary shutdown.
  assert.doesNotMatch(
    zigFiles("src/").map(read).join("\n"),
    /windows_logging|GetUserPreferredUILanguages|preferredLanguages|WebView2Loader|MenuQuit|menu_quit/,
  );
  assert.match(read("src/app.zig"), /native_runtime\.webEngine\(&buffer\)/);
  // The MCP process tree's Windows Job is part of Application's MCP
  // platform, beside the POSIX process group. Job lifecycle and its fallback
  // termination stay here; spawn and pipes stay with std.
  const mcpPlatform = read("src/app/mcp_platform.zig");
  const windowsJob = mcpPlatform.match(
    /\nconst WindowsJob = struct \{[\s\S]*?\n\};\n/,
  )?.[0];
  assert.ok(windowsJob, "the MCP Windows Job lives in mcp_platform.zig");
  assert.deepEqual(externSymbols(windowsJob, ["kernel32"]), [
    "AssignProcessToJobObject",
    "CreateJobObjectW",
    "QueryInformationJobObject",
    "ResumeThread",
    "SetInformationJobObject",
    "TerminateJobObject",
    "TerminateProcess",
  ]);
  // The reaper owns process waits and their errors, plus its OS wakeup.
  assert.deepEqual(
    externSymbols(read("src/app/mcp_child_reaper.zig"), ["kernel32"]),
    [
      "AcquireSRWLockExclusive",
      "CreateEventW",
      "DuplicateHandle",
      "GetTickCount64",
      "ReleaseSRWLockExclusive",
      "SetEvent",
      "Sleep",
      "WaitForSingleObject",
    ],
  );
  assert.doesNotMatch(
    mcpPlatform,
    /extern "kernel32" fn (?:CreateProcess|CreatePipe|ReadFile|WriteFile)/,
  );
  // Office resource publication is gone: the built-in Office Skill ships
  // with the application.
  assert.ok(!existsSync(new URL("src/app/office_skills.zig", root)));
  assert.doesNotMatch(
    mcpPlatform,
    /renameatx_np|renamePreserve\(|\.rename\(|\.hardLink\(|\.copyFile\(/,
  );
  assert.doesNotMatch(
    read("src/product/mcp/configuration.zig"),
    /renameatx_np|renamePreserve\(/,
  );
  // Every damaged configuration file is set aside in one place, by a rename
  // that replaces nothing, through Application's Foundation fs engine.
  const configFile = read("src/product/config_file.zig");
  assert.match(
    configFile,
    /files\.move\(self\.io, dir, self\.name, dir, name, \.exclusive, null\)/,
  );
  const configOwners = [
    "src/product/schedule/persistence.zig",
    "src/product/models/providers.zig",
    "src/product/mcp/configuration.zig",
    "src/product/skill/enablement.zig",
    "src/product/skill/management.zig",
    "src/product/workspace/configuration.zig",
    "src/product/memory/store.zig",
    "src/app/settings.zig",
    "src/app/web_site_registry.zig",
  ];
  for (const path of configOwners) {
    assert.match(read(path), /config_file\.File\b/, path);
  }

  // Window controls are Runtime calls.
  assert.doesNotMatch(window, /system_webview_window_controls/);
  assert.doesNotMatch(window, /\b(?:ShowWindow|IsZoomed|PostMessageW)\b/);
  for (const method of [
    "maximizeWindow",
    "unmaximizeWindow",
    "requestCloseWindow",
  ]) {
    assert.match(window, new RegExp(`runtime\\.${method}\\(window_id\\)`));
  }
  assert.doesNotMatch(
    zigFiles("src/").map(read).join("\n"),
    /(?:services|platform_services)\.context\b|native_sdk\.platform\.windows/,
  );

  assert.doesNotMatch(
    read("build.zig"),
    /window-chrome-probe|window_chrome_probe/,
  );
  assert.doesNotMatch(read("src/app.zig"), /runWindowChromeProbe/);
});

test("AgentCore owns Run dates without a Host clock or timezone seam", () => {
  const session = read("src/agent/session.zig");
  assert.match(
    session,
    /options\.time_context_code = wire\.TIME_CONTEXT_SYSTEM/,
  );
  assert.doesNotMatch(session, /run_time_source|metawork-time-context/);
  // Two exceptions to "no Host context blocks", one block per Run, neither
  // holding a date, time zone or clock reading, so Run dates stay
  // AgentCore's. #201: the Skill the user selected for a multimodal message
  // travels as a block labelled `Selected Skill`, because Core accepts no
  // Skill alongside parts; it holds two catalog facts. #701: a recovery Run
  // carries Product's account of a turn the Conversation lost as a block
  // labelled `MetaWork recovery`, written from the Task's own records. Any
  // other block, or another label, is refused.
  assert.deepEqual(
    [...session.matchAll(/options\.context_block(?:s|_count)\s*=\s*([^;]+);/g)]
      .map((match) => match[0].replace(/\s+/g, " "))
      .sort(),
    [
      "options.context_block_count = 1;",
      "options.context_block_count = 1;",
      "options.context_blocks = @ptrCast(&input.recovery.block);",
      "options.context_blocks = @ptrCast(selected_skill_block);",
    ],
  );
  assert.match(
    session,
    /if \(input\.multimodal\.selected_skill_block\) \|\*selected_skill_block\| \{/,
  );
  assert.match(session, /if \(input\.\* == \.recovery\) \{/);
  const blockOwners = zigFiles("src/").filter((path) =>
    /ContextBlockV1/.test(read(path)),
  );
  assert.deepEqual(blockOwners.sort(), [
    "src/agent/session.zig",
    "src/agent/session/multimodal.zig",
  ]);
  assert.deepEqual(
    [...session.matchAll(/\bblock\.label = ([^;]+);/g)].map(
      (match) => match[1],
    ),
    ["sdk.bytesView(surface.recovery_note_label)"],
  );
  assert.match(
    read("src/agent/session/surface.zig"),
    /pub const recovery_note_label = "MetaWork recovery";/,
  );
  const multimodal = read("src/agent/session/multimodal.zig");
  assert.deepEqual(
    [...multimodal.matchAll(/\.label = ([^;]+);/g)].map((match) => match[1]),
    ["sdk.bytesView(selected_skill_block_label)"],
  );
  assert.match(
    multimodal,
    /pub const selected_skill_block_label = "Selected Skill";/,
  );
  for (const path of [
    "src/agent/session/time_context.zig",
    "src/app/run_time_context.zig",
    "src/native_sdk_compat/run_local_timezone.zig",
    "src/native_sdk_compat/run_local_timezone/macos.zig",
    "src/native_sdk_compat/run_local_timezone/windows.zig",
  ])
    assert.ok(
      !existsSync(new URL(path, root)),
      `retired date implementation: ${path}`,
    );
  assert.doesNotMatch(
    read("src/app.zig") + read("src/agent/session/runtime.zig"),
    /run_time_source/,
  );
});

// docs/data-storage.md, "放哪里": each owner of a user configuration file is
// handed that one file (src/product/config_file.zig, `File`). It never looks
// at where the file is, and writes it in no other way.
const configFileOwners = [
  "src/product/schedule/persistence.zig",
  "src/product/models/providers.zig",
  "src/product/models/runtime.zig",
  "src/product/models/ports.zig",
  "src/product/mcp/configuration.zig",
  "src/product/skill/enablement.zig",
  "src/product/workspace/configuration.zig",
  "src/app/settings.zig",
  "src/app/web_site_registry.zig",
  "src/app/mcp_startup.zig",
  "src/app/stores.zig",
];

function configFileOwnerViolations(file, source) {
  const code = zigWithoutTests(source);
  // An owner's store, where it has one: beside it are its test helpers.
  const store =
    code.match(
      /\npub const (?:FileStore|Store) = struct \{[\s\S]*?\n\};/u,
    )?.[0] ?? code;
  // These two only pass their files on.
  const passesOn = [
    "src/app/stores.zig",
    "src/product/models/runtime.zig",
  ].includes(file);
  return [
    ...store.matchAll(
      /\b(?:file|registry|transaction)\.(?:directory|name|files)\b/gu,
    ),
    ...(passesOn
      ? []
      : store.matchAll(
          /\b(?:createDirPathOpen|openDirAbsolute|createFile|deleteFile)\(|\.rename\(/gu,
        )),
  ].map(([use]) => `${file}: ${use}`);
}

/** Only Application's composition says where a configuration file is. */
function configDirectoryViolations(file, source) {
  if (["src/app/config_files.zig", "src/app/earlier_places.zig"].includes(file))
    return [];
  return [
    ...zigWithoutTests(source).matchAll(
      /\b(?:directory|get|path)\((?:[^()]*,\s*)?\.(?:settings|account|mcp)\)/gu,
    ),
  ].map(([use]) => `${file}: ${use}`);
}

test("a configuration file's owner is handed that one file, and no path", () => {
  for (const file of configFileOwners)
    assert.deepEqual(configFileOwnerViolations(file, read(file)), [], file);
  for (const file of zigFiles("src/"))
    assert.deepEqual(configDirectoryViolations(file, read(file)), [], file);
  for (const source of [
    "const dir = try std.Io.Dir.openDirAbsolute(io, self.file.directory, .{});",
    "try dir.rename(temp_name, dir, target, io);",
    "const file = try dir.createFile(io, temp_name, .{});",
    "const beside = self.registry.name;",
  ])
    assert.notDeepEqual(
      configFileOwnerViolations(configFileOwners[0], source),
      [],
      source,
    );
  for (const source of [
    "const settings = paths_state.directory(.settings);",
    "const mcp = directories.get(.mcp);",
    "const path = try data_directories.path(allocator, root, .account);",
  ])
    assert.notDeepEqual(
      configDirectoryViolations("src/app.zig", source),
      [],
      source,
    );
});

// docs/data-storage.md, "放哪里": a module is handed its own registered
// directory (src/app/data_directories.zig), never the data directory.
const wholeDataDirectoryUses = (source) =>
  source
    .split("\n")
    .map((line) => line.trim())
    .filter((line) => !line.startsWith("//") && /\bdataDir\(\)/u.test(line))
    .sort();

test("only the owners of the whole data directory are handed it", () => {
  const uses = Object.fromEntries(
    zigFiles("src/")
      // The accessor's own file, and tests whose fixture has one of its own.
      .filter(
        (file) =>
          file !== "src/app/paths.zig" &&
          file !== "src/app/identity_migration/tests.zig",
      )
      .map((file) => [file, wholeDataDirectoryUses(read(file))])
      .filter(([, lines]) => lines.length !== 0),
  );
  const lease =
    "var lease = (try instance_lease.tryAcquire(init.io, paths.dataDir())) orelse";
  assert.deepEqual(uses, {
    "src/app.zig": [
      // The sensitive places, and Product's check over the whole directory.
      ".data = paths_state.dataDir(),",
      ".product_data_root = paths_state.dataDir(),",
      // Ownership of the directory itself.
      "const claim = instance.claim(init.io, init.gpa, init.minimal.args, paths_state.dataDir());",
      "var lease = (instance_lease.acquireWithin(init.io, paths_state.dataDir(), instance_lease.wait_ms) catch |err| {",
      // The execution process, which closes it to the Agent.
      ".data_root = paths_state.dataDir(),",
      // The check that sessions shared with MetaCodes stay out of it.
      ".data_root = paths_state.dataDir(),",
      // The identity migration, before and after history, and on request.
      ".data_dir = paths_state.dataDir(),",
      ".data_dir = paths_state.dataDir(),",
      "app.migration_data_dir = paths_state.dataDir();",
      // The message cache earlier releases kept in it (transition T7).
      "config_files.earlier_places.removeMessageCache(init.io, cache_files, paths_state.dataDir());",
    ].sort(),
    // The evaluations take the lease; memory's also protects the directory.
    "src/app/memory_account_eval.zig": [
      ".data = paths.dataDir(),",
      `${lease} {`,
    ],
    "src/app/permission_review_account_eval.zig": [
      `${lease} return error.DataRootLeaseHeld;`,
    ],
    "src/app/title_account_eval.zig": [`${lease} {`],
  });
  // A module given the root under a name already listed still shows.
  const app = read("src/app.zig");
  assert.notDeepEqual(
    wholeDataDirectoryUses(`${app}\n    .data_root = paths_state.dataDir(),`),
    uses["src/app.zig"],
  );
});

test("Application arbitrates single-instance ownership before business owners", () => {
  const app = read("src/app.zig");
  const platform = read("src/app/platform.zig");
  const claim = app.indexOf("instance.claim(init.io");
  const lease = app.indexOf("instance_lease.acquireWithin(");
  const launches = app.indexOf("instance.Launches.open(");
  const frontend = app.indexOf("frontend.resolveAssetRoot(");
  const stores = app.indexOf("stores_state.initRelocating(");
  // A startup migration that moves the data root (the macOS identity
  // migration) finishes before Paths creates it and the SDK claims it.
  const moveRoot = app.indexOf("migration.before_data_root");
  const pathsInit = app.indexOf("paths_state.init(");
  assert.ok(moveRoot >= 0 && pathsInit > moveRoot && claim > pathsInit);
  assert.ok(claim >= 0 && lease > claim && launches > lease);
  assert.ok(frontend > launches);
  assert.ok(stores > launches);
  // A secondary leaves before the lease, the stores and the Runtime.
  const secondary = app.slice(claim, lease);
  assert.match(secondary, /\.secondary => \|result\| \{/u);
  assert.match(
    secondary,
    /if \(result == \.delivered\) \{[\s\S]*?return;\s*\}/u,
  );
  assert.match(secondary, /std\.process\.exit\(result\.exitCode\(\)\);/u);
  // The claim's scope is the canonical data root, never the bundle id: a
  // test's temporary data root must never reach a person's running MetaWork.
  const instance = read("src/app/instance.zig");
  assert.match(
    instance,
    /native_sdk\.single_instance\.claim\(io, gpa, args, \.\{ \.root = canonical_data_root \}\)/u,
  );
  // The startup boxes are Application's own: one file beside instance.zig
  // with the four system calls they need, imported by instance.zig alone.
  assert.ok(!existsSync(new URL("src/foundation/system_alert.zig", root)));
  assert.deepEqual(
    externSymbols(read("src/app/instance_alert.zig"), [
      "user32",
      "CoreFoundation",
    ]),
    [
      "CFRelease",
      "CFStringCreateWithBytes",
      "CFUserNotificationDisplayNotice",
      "MessageBoxW",
    ],
  );
  assert.deepEqual(
    zigFiles("src/").filter((file) =>
      read(file).includes('@import("instance_alert.zig")'),
    ),
    ["src/app/instance.zig"],
  );
  assert.doesNotMatch(instance, /\.app = /u);
  // The runner never claims a second, bundle-scoped ownership.
  assert.doesNotMatch(read("app.zon"), /\.single_instance\s*=/u);

  const start = app.match(/fn start\([\s\S]*?fn stop\(/u)?.[0];
  assert.ok(start, "Application startup must remain explicit");
  const bind = start.indexOf(
    "launches.bind(&native_runtime.options.platform.services);",
  );
  assert.ok(bind > start.indexOf("platform.start(native_runtime)"));
  assert.ok(start.indexOf("self.drainLaunches();") > bind);

  const stop = app.match(/fn stop\([\s\S]*?fn event\(/u)?.[0];
  assert.ok(stop, "Application stop lifecycle must remain explicit");
  const close = stop.indexOf("launches.close();");
  assert.ok(close >= 0);
  assert.ok(close < stop.indexOf("platform.stop(native_runtime);"));
  assert.match(app, /\.effects_wake => \{[\s\S]*?self\.drainLaunches\(\);/u);
  assert.match(
    app,
    /fn drainLaunches\([\s\S]*?launches\.drain\(null\)[\s\S]*?self\.instanceHandoff\(\)/u,
  );
  // Ownership of a write is the lease's, and the exit marker rides on it.
  assert.match(
    app,
    /fault\.adoptInstanceMarker\(lease\.file, fault_options\)/u,
  );
  assert.match(
    app,
    /if \(self\.instance_lease\) \|lease\| fault\.markShutdownComplete\(lease\.file\);/u,
  );
  assert.match(
    read("src/app/instance_lease.zig"),
    /pub const lock_file_name = "\.metawork-instance\.lock";/u,
  );

  assert.match(
    app,
    /if \(result == \.quit_requested\) try self\.quitFromWindow\(\);/u,
  );
  const explicitQuit = app.match(/fn quitFromWindow\([\s\S]*?\n    \}/u)?.[0];
  assert.ok(explicitQuit, "explicit quit lifecycle must remain explicit");
  assert.ok(explicitQuit.indexOf("platform.requestExplicitQuit();") >= 0);
  assert.match(
    platform,
    /app_window\.tray_quit_id => \.quit_requested,[\s\S]*?pub fn requestExplicitQuit/u,
  );
});

test("vendor C and C++ compilation units carry no UBSan instrumentation", () => {
  // Zig instruments the vendored C/C++ units with its C UBSan, and ucrt's
  // inline `wmemcmp` reads 8 bytes at a time from whatever alignment the
  // linker gave a wide literal - deliberate, legal on x86, UB by the
  // standard. It is inline, so it compiles as part of the SDK's Windows C++
  // unit: clicking a system notification reached `parseArguments`
  // (`toast_notifications.h`) and aborted on the alignment check. Under a
  // distributed ReleaseSafe build that abort is a silent trap with no panic
  // text at all, so dropping the assignment ships an app that vanishes when
  // a notification is clicked. Zig's own runtime safety checks are a
  // separate mechanism and stay exactly as the optimization mode sets them.
  // The app executable's root module is the only receiver: tests are never
  // distributed and are the one place the instrumentation earns its keep,
  // and our own C (SQLite) lives on other modules that keep theirs.
  const assignments = [
    ...read("build.zig").matchAll(
      /\b([A-Za-z_][\w.]*)\.sanitize_c\s*=\s*\.(\w+)\s*;/gu,
    ),
  ].map((match) => [match[1], match[2]]);
  assert.deepEqual(
    assignments,
    [["artifacts.exe.root_module", "off"]],
    "build.zig must turn the C UBSan off for the app executable's root module, and for nothing else: without that assignment, clicking a Windows system notification aborts inside the vendored SDK C++ (ucrt's inline wmemcmp reads 8 bytes from a 4-byte-aligned wide literal), and in a ReleaseSafe distribution build it traps silently - no panic text, the app is simply gone. Narrow or remove it only once zogien/native#27 (https://github.com/zogien/native/issues/27) gives the Windows C++ compiles a precise -fno-sanitize=alignment.",
  );
});

test("ordinary build and test entries stay isolated from macOS signing", () => {
  const packageJson = JSON.parse(read("package.json"));
  for (const script of ["check", "test", "build:debug", "build:release"]) {
    assert.doesNotMatch(
      packageJson.scripts[script],
      /codesign|package-macos|macos-distribution|scripts\/dev\.mjs/u,
    );
  }
  for (const entry of ["scripts/build.mjs", "scripts/run-tests.mjs"]) {
    assert.doesNotMatch(
      read(entry),
      /codesign|package-macos|macos-distribution|scripts\/dev\.mjs/u,
    );
  }
});

test("development and macOS distribution signing owners stay isolated", () => {
  const development = read("scripts/dev.mjs");
  const setup = read("scripts/setup-macos-local-signing.mjs");
  const distribution = read("scripts/package-macos.mjs");

  assert.match(setup, /from "\.\/dev\.mjs"/u);
  assert.doesNotMatch(setup, /package-macos\.mjs/u);
  assert.doesNotMatch(
    development,
    /package-macos\.mjs|Developer ID Application|notarytool|hdiutil|distributionDiskImage/u,
  );
  assert.doesNotMatch(
    distribution,
    /from "\.\/dev\.mjs"|setup-macos-local-signing|Apple Development|\.metawork-local-signing|runDevelopment|signWithStableRequirement/u,
  );
});

test("Application SDK bindings retain Runtime dependencies for migrated effects", () => {
  // Wiring checks for these bindings only. Runtime behavior is verified by
  // test-sdk-consumption; these patterns do not resolve arbitrary Zig aliases.
  for (const path of [
    "src/app/account_platform_binding.zig",
    "src/app/models_platform_binding.zig",
    "src/app/mcp_platform.zig",
  ]) {
    const source = read(path);
    assert.match(source, /runtime: \*native_sdk\.Runtime/u, path);
    assert.doesNotMatch(
      source,
      /^\s*(?:platform_)?services:\s*\??native_sdk\.platform\.PlatformServices/mu,
      path,
    );
    for (const method of ["setCredential", "getCredential", "deleteCredential"])
      assert.match(
        source,
        new RegExp(`self\\.runtime\\.${method}\\(`, "u"),
        path,
      );
  }
  const account = read("src/app/account_platform_binding.zig");
  assert.match(account, /self\.runtime\.startTimer\(/u);
  assert.match(account, /self\.runtime\.cancelTimer\(/u);
  const platform = read("src/app/platform.zig");
  for (const method of ["startTimer", "cancelTimer"])
    assert.match(
      platform,
      new RegExp(
        `self\\.native_runtime orelse return error\\.RuntimeUnavailable\\)\\.${method}\\(`,
        "u",
      ),
    );
  const request = platform.match(
    /pub fn requestDialog\([\s\S]*?\n    \}/u,
  )?.[0];
  assert.ok(request);
  assert.match(
    request,
    /const runtime = self\.native_runtime orelse return error\.RuntimeUnavailable/u,
  );
  assert.match(
    request,
    /if \(!self\.supportsAsyncDialogs\(\)\) return error\.UnsupportedService/u,
  );
  for (const method of [
    "requestOpenDialog",
    "requestSaveDialog",
    "requestMessageDialog",
  ])
    assert.match(request, new RegExp(`runtime\\.${method}\\(`, "u"));
  for (const file of zigFiles("src"))
    assert.doesNotMatch(
      read(file),
      /\.show(?:Open|Save|Message)Dialog\s*\(/u,
      file,
    );
  const window = read("src/app/window.zig");
  assert.match(window, /runtime\.showNotification\(/u);
  assert.match(window, /runtime\.windowChrome\(/u);
});

/**
 * Uses of Native SDK Effects in a Zig source: the generic Effects type and
 * the types and calls that only exist to drive it, through whatever name
 * the file imports the SDK as, plus a runner `file_access` binding. The
 * platform's `effects_wake` loop event is not Effects and is not counted.
 */
function sdkEffectsUses(source) {
  const aliases = [
    ...source.matchAll(/const (\w+)\s*=\s*@import\("native_sdk"\)/g),
  ].map(([, alias]) => alias);
  const uses = [];
  for (const alias of aliases)
    for (const [use] of source.matchAll(
      new RegExp(
        `\\b${alias}\\.(?:runtime\\.)?(?:Effects|Effect[A-Z]\\w*|UiApp\\w*|ChannelHandle|FileAccessBinding)\\b`,
        "g",
      ),
    ))
      uses.push(use);
  for (const [use] of source.matchAll(
    /\.(?:startChannelSource|hostRequest|bindFileAccess)\s*\(|\.file_access\s*=/g,
  ))
    uses.push(use);
  return uses;
}

/**
 * SDK Effects deliver the Native SDK's later launches and nothing else:
 * only src/app/instance.zig uses them, it opens the one channel source
 * `native-sdk.app.launches` with no arguments, and every reach into the
 * Effects value is one of the calls that source needs. Effects requests,
 * files, processes, network and the file_access binding stay closed.
 */
const instanceEffectsFile = "src/app/instance.zig";
const instanceEffectsMembers = [
  "bindServices",
  "channelMsg",
  "deinit",
  "drainBoundary",
  "init",
  "openChannel",
  "startChannelSource",
  "takeMsgWithin",
];

function instanceEffectsViolations(source) {
  const code = source.replace(/\/\/[^\n]*/g, "");
  const violations = [];
  for (const use of sdkEffectsUses(code))
    if (
      ![
        "native_sdk.Effects",
        "native_sdk.EffectChannelEvent",
        ".startChannelSource(",
      ].includes(use.replace(/\s+/g, ""))
    )
      violations.push(use);
  for (const [, member] of code.matchAll(/\b[Ee]ffects\.(\w+)/g))
    if (!instanceEffectsMembers.includes(member))
      violations.push(`effects.${member}`);
  for (const [alias] of code.matchAll(
    /(?<!\.effects )=\s*&?(?:self\.)?effects\s*;/g,
  ))
    violations.push(alias);
  const sources = [...code.matchAll(/\.startChannelSource\(([^)]*)\)/g)];
  if (sources.length !== 1)
    violations.push(`${sources.length} channel sources`);
  for (const [call, args] of sources)
    if (!/,\s*launch_source,\s*""\s*$/.test(args)) violations.push(call);
  if (!/const launch_source = "native-sdk\.app\.launches";/.test(code))
    violations.push("launch_source");
  return violations;
}

/** The runtime permissions Application passes to the runner, or null. */
function runnerPermissions(source) {
  const match = source
    .replace(/\/\/[^\n]*/g, "")
    .match(
      /fn securityPolicy\([^)]*\) native_sdk\.SecurityPolicy \{\s*return \.\{\s*\.permissions\s*=\s*&\.\{([^}]*)\}/,
    );
  return match
    ? match[1]
        .split(",")
        .map((entry) => entry.trim())
        .filter(Boolean)
    : null;
}

/** The built-in bridge commands the Renderer policy lists, or null. */
function builtinBridgeCommands(source) {
  const match = source.match(
    /pub const builtin_commands = \[_\]\[\]const u8\{([^}]*)\};/,
  );
  return match
    ? match[1]
        .split(",")
        .map((entry) => entry.trim())
        .filter(Boolean)
    : null;
}

const sdkUpdaterRequests = [
  '"native-sdk.updates.status"',
  '"native-sdk.updates.check"',
  '"native-sdk.updates.download"',
  '"native-sdk.updates.cancel"',
  '"native-sdk.updates.restart"',
];

test("the Runtime grants reach only openPath and the five updater requests", () => {
  // Runtime.openPath needs the filesystem permission, and the SDK updater's
  // requests need `updates`. Together they could unlock more of the SDK's
  // built-in bridge, the JavaScript window API and the Effects file_access
  // binding; the built-in policy lists only the five updater requests, and
  // the rest stay out of use.
  assert.deepEqual(runnerPermissions(read("src/app.zig")), [
    "native_sdk.security.permission_filesystem",
    "native_sdk.security.permission_updates",
  ]);
  assert.notDeepEqual(
    runnerPermissions(
      read("src/app.zig").replace(
        "native_sdk.security.permission_updates }",
        "native_sdk.security.permission_updates, native_sdk.security.permission_window }",
      ),
    ),
    runnerPermissions(read("src/app.zig")),
  );
  assert.match(read("src/app.zig"), /\.js_window_api = false,/);
  // The runner is given that policy itself.
  assert.match(
    read("src/app.zig"),
    /runner\.runWithOptions\([\s\S]*?\n        \.security = securityPolicy\(app\.automation\.allowedOrigins\(bridge_api\.policy\.origins\(mode\)\)\),\n    \}, init\);/,
  );
  const policy = read("src/bridge/policy.zig");
  assert.deepEqual(builtinBridgeCommands(policy), sdkUpdaterRequests);
  assert.match(
    policy,
    /pub fn builtin\(mode: Mode\) native_sdk\.BridgePolicy \{\s*return \.\{\s*\.enabled = true,\s*\.commands = switch \(mode\) \{\s*\.release => &release_builtin_commands,\s*\.development => &development_builtin_commands,\s*\},\s*\};\s*\}/,
  );
  assert.match(
    policy,
    /const release_builtin_commands = commandPolicies\(&builtin_commands, &release_origins\);/,
  );
  assert.match(
    policy,
    /const development_builtin_commands = commandPolicies\(&builtin_commands, &development_origins\);/,
  );
  for (const extra of [
    '"native-sdk.updates.discard"',
    '"native-sdk.updates.channel"',
    '"native-sdk.window.create"',
    '"native-sdk.clipboard.readText"',
  ])
    assert.notDeepEqual(
      builtinBridgeCommands(
        policy.replace(
          '"native-sdk.updates.restart",',
          `"native-sdk.updates.restart",\n    ${extra},`,
        ),
      ),
      sdkUpdaterRequests,
      extra,
    );
  // Automation builds widen the built-in commands' origins, never `enabled`.
  assert.match(
    read("src/automation/enabled.zig"),
    /\.enabled = base\.enabled,/,
  );
  for (const file of zigFiles("src/"))
    if (file !== instanceEffectsFile)
      assert.deepEqual(sdkEffectsUses(read(file)), [], file);
  assert.deepEqual(instanceEffectsViolations(read(instanceEffectsFile)), []);
  const instanceSource = read(instanceEffectsFile);
  for (const sample of [
    instanceSource +
      '\nfn more(effects: *Effects) void { _ = effects.startChannelSource(2, null, "native-sdk.updates", ""); }',
    instanceSource.replace('launch_source, "")', 'launch_source, "confirm")'),
    instanceSource +
      "\nfn read(effects: *Effects) void { effects.readFile(.{}); }",
    instanceSource +
      '\nfn ask(self: *Launches) void { self.effects.hostRequest(.{ .key = 3, .name = "native-sdk.app.launchReply" }); }',
    instanceSource +
      "\nfn alias(self: *Launches) void { const fx = self.effects; fx.spawn(.{}); }",
    instanceSource + "\nconst Handle = native_sdk.ChannelHandle;",
  ])
    assert.notDeepEqual(instanceEffectsViolations(sample), [], sample);
  // The checks bite.
  for (const sample of [
    'const sdk = @import("native_sdk");\nconst Effects = sdk.Effects(Msg);',
    'const native_sdk = @import("native_sdk");\nvar event: native_sdk.EffectChannelEvent = undefined;',
    'const n = @import("native_sdk");\nconst Handle = n.runtime.ChannelHandle;',
    'fx.startChannelSource(1, launches, "native-sdk.app.launches", "confirm");',
    'fx.hostRequest(.{ .key = 3, .name = "native-sdk.app.launchReply" });',
    "options.file_access = .{ .roots = &.{}, .permitted = true };",
  ])
    assert.notDeepEqual(sdkEffectsUses(sample), [], sample);
  assert.deepEqual(
    sdkEffectsUses(
      'const native_sdk = @import("native_sdk");\nswitch (event) { .effects_wake => {}, else => {} }',
    ),
    [],
  );
  assert.deepEqual(
    runnerPermissions(
      'fn securityPolicy(main_origins: []const []const u8) native_sdk.SecurityPolicy {\n    return .{\n    .permissions = &.{ native_sdk.security.permission_filesystem, "window" },',
    ),
    ["native_sdk.security.permission_filesystem", '"window"'],
  );
});

test("only Application's web pages are child WebViews, without a Bridge", () => {
  const owner = "src/app/web_pages.zig";
  const production = (file) =>
    read(file)
      .split(/\n(?:const Fixture = struct|test ")/u, 1)[0]
      .replace(/\/\/[^\n]*/g, "");
  // The SDK's view calls take any label, `main` included, so one owner makes
  // them, and only for its own fixed labels.
  const viewCalls =
    /\.(?:createView|updateView|closeView|focusView|webViewAction|createShellViews)\(/u;
  for (const file of zigFiles("src/"))
    if (file !== owner)
      assert.doesNotMatch(read(file).split(/\ntest "/u, 1)[0], viewCalls, file);
  const pages = production(owner);
  for (const [, label] of pages.matchAll(
    /\.(?:updateView|closeView|webViewAction)\(window_id, ([^,)]+)/gu,
  ))
    assert.equal(label, "labels[index]");
  assert.deepEqual(
    [...pages.matchAll(/\.label = (\S+),/gu)].map(([, label]) => label),
    ["label", "labels[index]"],
  );
  assert.deepEqual(
    [...pages.matchAll(/\.bridge_enabled = (\w+)/gu)].map(([, on]) => on),
    ["false"],
  );
  assert.match(
    pages,
    /std\.fmt\.comptimePrint\("web-page-\{d\}", \.\{number\}\)/u,
  );
  // What a page reports is told to the Renderer and recorded nowhere.
  assert.doesNotMatch(pages, /log|std\.debug|writeFile/u);
  assert.match(
    read("src/app.zig"),
    /\.navigation = \.\{ \.allowed_origins = main_origins \},[\s\S]*?\.webviews = &web_pages\.policies,/u,
  );
  // The SDK also tells the main page itself, naming views: the Renderer
  // takes Application's event alone.
  const sdkPageEvents =
    /webview:(?:navigate|new-window)|\bon(?:<[^>]*>)?\(\s*["'`]download["'`]/u;
  for (const file of filesWithExtensions("frontend/src/", [".ts", ".tsx"]))
    assert.doesNotMatch(read(file), sdkPageEvents, file);
  assert.match('bridge.on<unknown>("download", consume)', sdkPageEvents);
  // A request names a page, never a view.
  const requests = [
    ...read("src/bridge/handlers.zig").matchAll(
      /pub const WebPage\w+ = struct \{([^}]*)\};/gu,
    ),
  ];
  assert.equal(requests.length, 6);
  for (const [, fields] of requests)
    for (const [, field] of fields.matchAll(/(\w+):/gu))
      assert.ok(
        [
          "generation",
          "operationId",
          "pageId",
          "target",
          "url",
          "bounds",
          "action",
          "x",
          "y",
          "width",
          "height",
          "scale",
        ].includes(field),
        field,
      );
  assert.match("runtime.updateView(1, label, patch)", viewCalls);
});

test("Host URL handoff preserves denied WebView navigation", () => {
  assert.match(
    read("app.zon"),
    /external_links\s*=\s*\.\{\s*\.action\s*=\s*"deny"/u,
  );
  const handoff = read("src/app/platform.zig").match(
    /pub fn openMcpAuthorizationUrl\([\s\S]*?\n    \}/u,
  )?.[0];
  assert.ok(handoff);
  assert.match(handoff, /main_thread_id/u);
  assert.match(handoff, /services_value\.openExternalUrl\(url\)/u);
  assert.doesNotMatch(handoff, /runtime\.openExternalUrl|external_links\s*=/u);
  assert.doesNotMatch(
    read("src/app.zig"),
    /external_links\s*=|allowed_urls\s*=/u,
  );
});

test("system notification text is one closed vocabulary across Host and Renderer", () => {
  const contract = read("src/bridge/notification_text.zig");
  const wire = read("frontend/src/contracts/contracts.ts");
  const binding = read("frontend/src/features/tasks/notification-text.ts");
  const window = read("src/app/window.zig");

  const slotBlock = contract.slice(
    contract.indexOf("pub const Slot = enum {"),
    contract.indexOf("pub const count"),
  );
  const slots = [...slotBlock.matchAll(/^\s{4}([a-z][a-z0-9_]*),$/gmu)].map(
    (match) => match[1],
  );
  assert.ok(slots.length >= 7, "the Host must publish its notification slots");
  const camel = (name) =>
    name.replace(/_([a-z0-9])/gu, (_, character) => character.toUpperCase());

  // The Renderer's wire record carries exactly one required key per Host
  // slot, in the same order, so neither side can grow a slot alone.
  const registration = wire.slice(
    wire.indexOf("export type NotificationTextRegistration = {"),
    wire.indexOf(
      "};",
      wire.indexOf("export type NotificationTextRegistration"),
    ),
  );
  const keys = [
    ...registration.matchAll(/^\s{2}([A-Za-z][A-Za-z0-9]*): string;$/gmu),
  ].map((match) => match[1]);
  assert.deepEqual(keys, slots.map(camel));

  // Every slot is bound to a catalog message that exists in both languages.
  const bound = [
    ...binding.matchAll(/^\s{2}([A-Za-z][A-Za-z0-9]*): "([^"]+)",$/gmu),
  ];
  assert.deepEqual(
    bound.map((match) => match[1]),
    slots.map(camel),
  );
  for (const [, key, id] of bound) {
    assert.ok(Object.hasOwn(enUS, id), `${key} has no English message (${id})`);
    assert.ok(Object.hasOwn(zhCN, id), `${key} has no Chinese message (${id})`);
  }

  // The Host owns no notification copy of its own: the only string it puts
  // in a banner is the Product Task title, which is its headline; every
  // other word comes from the registered table. The product name is not one
  // of them — the system prints it itself, in the Windows attribution strip
  // and the macOS notification header — so it takes no text slot here.
  // (That an unregistered table drops the status rather than falling back
  // to English is proven by window.zig's own tests.)
  const presentation = window.slice(
    window.indexOf("pub fn notifyScheduledTask("),
    window.indexOf("pub fn connectWindows("),
  );
  assert.ok(presentation.includes("showTaskNotification"));
  assert.match(presentation, /\.title = notification\.title\[0\.\.end\],/u);
  assert.doesNotMatch(presentation, /app_manifest/u);
  // No action button: a click on the banner is the only route into a Task.
  assert.doesNotMatch(presentation, /action_label|action_command/u);
  assert.doesNotMatch(presentation, /"[A-Z][a-z]+ [a-z]/u);
  assert.doesNotMatch(presentation, /Scheduled task|View task|MetaWork/u);
});

test("inbox, update, feedback and startup events expose only reviewed fields", () => {
  const fields = {
    "inbox.state_changed": "from to storage origin",
    "inbox.request_rejected":
      "request reason http_status http_request retry_after_s body_bytes client_request_key origin",
    "inbox.event_discarded": "kind reason origin",
    "inbox.cache_failed": "error action origin",
    "update.state":
      "state version installed channel error reason authorization",
    "update.installed": "from_version to_version",
    "update.install_failed": "from_version to_version",
    "feedback.upload_finished":
      "http_status http_request body_bytes outcome origin reason",
    "feedback.archive_finished": "outcome origin reason",
    "app.previous_exit_unclean":
      "fault report_bytes origin version build_type cause starting fault_kind fault_code fault_offset",
    "app.fault_capture_unavailable": "origin reason",
    "app.office_skill_unavailable": "error origin",
    "app.shared_sessions_resolved": "source reason origin",
    "app.notification": "kind task_id result origin",
  };
  const seen = new Set();
  for (const path of [
    "src/product/inbox.zig",
    "src/app/inbox_coordinator.zig",
    "src/app/update_log.zig",
    "src/app/feedback_coordinator.zig",
    "src/app/shared_sessions.zig",
    "src/app/window.zig",
    "src/app.zig",
  ]) {
    for (const [, event, args] of read(path).matchAll(
      /\.@"([a-z_.]+)",\s*\.\{([\s\S]*?)\}\);/gu,
    )) {
      if (!Object.hasOwn(fields, event)) continue;
      seen.add(event);
      const names = [...args.matchAll(/\.(?:@")?(\w+)"?\s*=(?![=>])/gu)].map(
        (m) => m[1],
      );
      assert.deepEqual(names.sort(), fields[event].split(" ").sort(), event);
      if (event === "inbox.request_rejected")
        assert.match(
          args,
          /\.client_request_key = if \(self\.work == \.send\) self\.work\.send\.log_id else null,/u,
        );
      // update.state's `authorization` is the SDK's required/pending word
      // for a protected macOS install, an enum, not a credential.
      const checked = args.replace(
        ".authorization = status.authorization,",
        "",
      );
      assert.doesNotMatch(
        checked,
        /\.slice\(|\b(?:literal|RendererText|Version|RequestId|InboxRequestId|OpaqueId|BuildCommit|Model|LanguageTag|PathFeatures|HttpSummary|request_key|authorization|url|report_json)\b/u,
        event,
      );
    }
  }
  assert.deepEqual([...seen].sort(), Object.keys(fields).sort());
});

test("execution logging owners only emit classified failures, identifiers and measurements", () => {
  const allowed = {
    "execution.started": ["process_number", "pid", "startup_ms"],
    "execution.start_failed": [
      "process_number",
      "kind",
      "refused_reason",
      "link_failure",
      "origin",
    ],
    "execution.lost": [
      "process_number",
      "pid",
      "lived_ms",
      "reason",
      "silent_ms",
      "self_reported",
      "commit_available_mib",
      "commit_limit_mib",
      "cause",
      "origin",
    ],
    "execution.reaped": [
      "process_number",
      "exit_kind",
      "exit_status",
      "terminated_by_us",
    ],
    "execution.start_held": ["origin", "quick_losses", "hold_ms"],
    "execution.start_deferred": ["origin", "cap_ms"],
    "execution.start_resumed": [
      "reason",
      "commit_available_mib",
      "commit_limit_mib",
    ],
    "execution.starts_paused": ["origin", "losses", "window_ms"],
    "execution.restart_requested": ["previous"],
    "execution.sessions_abandoned": [
      "first_process_number",
      "last_process_number",
      "cause",
    ],
    "execution.resource_failure_reported": [
      "origin",
      "process_number",
      "commit_available_mib",
      "commit_limit_mib",
    ],
    "execution.start_refused": ["origin", "process_number", "reason"],
    "execution.exiting": [
      "origin",
      "reason",
      "commit_available_mib",
      "commit_limit_mib",
    ],
    "execution.serving": [],
    "execution.mcp_replay_failed": ["origin", "process_number", "reason"],
    "execution.catalog_release_failed": ["origin", "process_number", "reason"],
    "execution.fault_reported": [
      "pid",
      "report_bytes",
      "fault_kind",
      "fault_code",
      "fault_offset",
    ],
    "execution.fault_capture_unavailable": ["origin", "reason"],
    "agent.runtime_create_failed": [
      "origin",
      "reason",
      "status",
      "diagnostic_bytes",
    ],
    "agent.runtime_shutdown_failed": ["origin", "reason"],
    "agent.write_rules_not_carried": ["origin", "patterns", "not_carried"],
    "agent.observation_dropped": ["origin", "kind", "recognized"],
    "app.timer_gap": ["observer", "gap_ms"],
    "host_tool.failed": [
      "task_id",
      "run_id",
      "tool",
      "reason",
      "origin",
      "stage",
      "http_status",
      "transport_error",
      "answered_with",
      "attempts",
    ],
    "host_tool.image_saved": ["task_id", "run_id", "answered_with", "attempts"],
    "run.background_commands_stopped": [
      "task_id",
      "run_id",
      "stopped",
      "not_stopped",
      "elapsed_ms",
    ],
  };
  const seen = new Set();
  for (const file of [
    "src/app.zig",
    "src/app/execution_client.zig",
    "src/app/execution_server.zig",
    "src/agent/session.zig",
    "src/agent/session/runtime.zig",
  ]) {
    for (const [, event, fields] of read(file).matchAll(
      /\.@"([a-z_.]+)",\s*\.\{([^{}]*)\}\);/gs,
    )) {
      if (!Object.hasOwn(allowed, event)) continue;
      seen.add(event);
      for (const [, key] of fields.matchAll(/\.(\w+)\s*=(?!=)/g))
        assert.ok(allowed[event].includes(key), `${event} exposes ${key}`);
      // Fields already rejects raw slices at compile time. These records
      // also have no need for the wrappers that deliberately accept text.
      assert.doesNotMatch(
        fields,
        /\b(?:Legacy|RendererText|Version|RequestId|OpaqueId|BuildCommit|Model|LanguageTag|PathFeatures|HttpSummary)\b|"/,
      );
      if (fields.includes("log.literal(")) {
        assert.equal(event, "host_tool.failed");
        assert.match(fields, /\.tool = log\.literal\(tool\)/);
      }
    }
  }
  assert.deepEqual([...seen].sort(), Object.keys(allowed).sort());
});

test("the whole-app protocol and Product Control keep their retired Workbench names out", () => {
  assert.doesNotMatch(read("src/bridge/commands.zig"), /metawork\.workbench\./);
  assert.doesNotMatch(read("app.zon"), /metawork\.workbench\./);
  assert.doesNotMatch(
    read("src/bridge/revision_delivery.zig"),
    /metawork:workbench-changed/,
  );
  assert.doesNotMatch(
    read("src/bridge/renderer_errors.zig"),
    /WorkbenchScopeSupersededError/,
  );
  assert.doesNotMatch(read("build.zig"), /workbench-snapshot\.fixture/);
  assert.equal(
    existsSync(
      new URL(
        "frontend/src/contracts/__fixtures__/workbench-snapshot.fixture",
        root,
      ),
    ),
    false,
  );
  // Product Control is named Product Control; App is the whole interface.
  // Only the retired names are rejected: the 工作台 page and the workbench/
  // storage directory keep their names.
  const retiredWorkbench = new RegExp(
    [
      String.raw`\b(?:var|const)\s+workbench\b`,
      String.raw`\|workbench\|`,
      String.raw`\bworkbench:\s*(?:\*|\?|product_control\b)`,
      String.raw`\bworkbench\.[a-z_]`,
      String.raw`[(&,]\s*workbench\s*[,)]`,
      String.raw`\.workbench\s*=`,
      String.raw`\b(?:restarted_|initial_|first_)?workbench_(?:owner|value|live|initialized|input)\b`,
      String.raw`\b(?:restarted|initial)_workbench\b`,
      String.raw`Workbench-(?:owned|held)|Workbench seam|Workbench (?:connection|generation)\b`,
      String.raw`Workbench assembly|grant no Workbench|never Workbench|Workbench remains the (?:only )?owner|Workbench, Product MCP Runtime`,
    ].join("|"),
  );
  for (const kept of [
    "//! what the workbench shows for existing sessions.",
    "/// The 工作台 page opens the Task in Workbench's list.",
    '&.{ self.dataDir(), "workbench" }',
    "const root = paths.workbenchDir();",
    "// Attachments live under <data>/workbench/attachments.",
    "log.storageOpened(sink, .workbench_config, 1, 0);",
    ".code = .invalid_workbench_state,",
  ])
    assert.doesNotMatch(kept, retiredWorkbench, kept);
  for (const path of [
    "src/bridge/dispatcher.zig",
    "src/bridge/handlers.zig",
    "src/bridge/product_delivery.zig",
    "src/bridge/snapshot_delivery.zig",
    "src/app/mcp_management_coordinator.zig",
    "src/app/mcp_oauth.zig",
    "src/product/mcp.zig",
    ...readdirSync(new URL("src/product/mcp/", root))
      .filter((name) => name.endsWith(".zig"))
      .map((name) => `src/product/mcp/${name}`),
    "src/product/skill.zig",
    "src/product/skill/ports.zig",
    "src/product/task/view.zig",
    "tests/product/control_lifecycle_test.zig",
    "tests/agent/mcp_interop_test.zig",
    "tests/support/lifecycle_fixture.zig",
  ])
    assert.doesNotMatch(read(path), retiredWorkbench, path);
});

/**
 * The artifact identity is Application's (src/app/identity.zig). Product
 * never imports it: Product Control takes the version from its
 * Configuration, and the credential service names stay in Application.
 */
function productIdentityImportViolations(buildSource, files) {
  const sources = moduleRootSources(buildSource);
  const violations = moduleImportEdges(buildSource)
    .filter(
      (edge) =>
        sources.get(edge.target) === "src/app/identity.zig" &&
        (sources.get(edge.owner) ?? "").startsWith("src/product"),
    )
    .map((edge) => `${edge.owner} -> ${edge.target}`);
  for (const [file, source] of files)
    if (
      file.startsWith("src/product") &&
      /@import\("(?:metawork_app_identity|[^"]*app\/identity\.zig)"\)/.test(
        source,
      )
    )
      violations.push(file);
  return violations;
}

test("Product receives the artifact identity from Application's composition", () => {
  const build = read("build.zig");
  const files = zigFiles("src/product/").map((file) => [file, read(file)]);
  assert.deepEqual(productIdentityImportViolations(build, files), []);
  assert.equal(existsSync(new URL("src/product_identity.zig", root)), false);
  assert.deepEqual(
    productIdentityImportViolations(
      [
        'const app_identity = b.createModule(.{ .root_source_file = b.path("src/app/identity.zig") });',
        'const product_control_runtime = b.createModule(.{ .root_source_file = b.path("src/product/control/runtime.zig") });',
        'product_control_runtime.addImport("metawork_app_identity", app_identity);',
      ].join("\n"),
      [],
    ),
    ["product_control_runtime -> app_identity"],
  );
  for (const source of [
    'const identity = @import("metawork_app_identity");',
    'const identity = @import("../../app/identity.zig");',
  ])
    assert.deepEqual(
      productIdentityImportViolations("", [
        ["src/product/account/credential_store.zig", source],
      ]),
      ["src/product/account/credential_store.zig"],
      `the rule must reject ${source} in Product`,
    );
  assert.deepEqual(
    productIdentityImportViolations("", [
      [
        "src/app/paths.zig",
        'const app_identity = @import("metawork_app_identity");',
      ],
    ]),
    [],
  );
});

/**
 * Transition T6 (src/app/legacy_preferences_import.zig): only the
 * Application composition in src/app.zig imports it, so removing it touches
 * one call site.
 */
const legacyPreferenceImport = "src/app/legacy_preferences_import.zig";

function legacyPreferenceImportViolations(file, source) {
  if (file === "src/app.zig" || file === legacyPreferenceImport) return [];
  return /@import\("[^"]*legacy_preferences_import\.zig"\)/.test(source)
    ? [file]
    : [];
}

test("transition T6 is imported only by the Application composition", () => {
  for (const file of zigFiles("src/"))
    assert.deepEqual(
      legacyPreferenceImportViolations(file, read(file)),
      [],
      `${file} may not import ${legacyPreferenceImport}`,
    );
  assert.ok(existsSync(new URL(legacyPreferenceImport, root)));
  assert.match(
    read("src/app.zig"),
    /@import\("app\/legacy_preferences_import\.zig"\)/,
  );
  for (const [file, source] of [
    [
      "src/app/settings.zig",
      'const legacy = @import("legacy_preferences_import.zig");',
    ],
    [
      "src/bridge/dispatcher.zig",
      'const legacy = @import("../app/legacy_preferences_import.zig");',
    ],
  ])
    assert.deepEqual(
      legacyPreferenceImportViolations(file, source),
      [file],
      `the T6 rule must reject ${source} in ${file}`,
    );
});

/**
 * Long-term item 「历史中的旧成果形状」 (src/product/task/legacy_outputs.zig):
 * only Product Task persistence reads through it, and the Host generation
 * markers older history carries are named only where history is decoded:
 * the read-only fields of the file reference wire and the SQL row reader's
 * one normalization.
 */
const legacyOutputsModule = "src/product/task/legacy_outputs.zig";
const legacyOutputMarkerFiles = new Set([
  legacyOutputsModule,
  "src/product/task/persistence.zig",
  "src/product/control/persistence/codec.zig",
]);

function legacyOutputViolations(file, source) {
  const violations = [];
  if (
    file !== "src/product/task/persistence.zig" &&
    file !== legacyOutputsModule &&
    /@import\("[^"]*legacy_outputs\.zig"\)/u.test(source)
  )
    violations.push(`${file} imports ${legacyOutputsModule}`);
  if (!legacyOutputMarkerFiles.has(file)) {
    const code = zigWithoutTests(source);
    for (const [name] of code.matchAll(
      /\b(?:generated_image|generated_video|isGeneratedVideo|normalizeLegacyVideo)\b/gu,
    ))
      violations.push(`${file} names ${name}`);
  }
  return violations;
}

test("older history's output shapes are read in one module and named only where history is decoded", () => {
  for (const file of zigFiles("src/"))
    assert.deepEqual(legacyOutputViolations(file, read(file)), [], file);
  assert.ok(existsSync(new URL(legacyOutputsModule, root)));
  for (const [file, source] of [
    [
      "src/product/task/view.zig",
      'const legacy = @import("legacy_outputs.zig");',
    ],
    ["src/product/task/runtime.zig", "if (reference.generated_image) return;"],
    ["src/product/control/files.zig", "ref.normalizeLegacyVideo();"],
  ])
    assert.equal(
      legacyOutputViolations(file, source).length,
      1,
      `the rule must reject ${source} in ${file}`,
    );
  // A name that only contains a marker is not one.
  assert.deepEqual(
    legacyOutputViolations(
      "src/agent/session.zig",
      "pub const max_generated_video_bytes = 1;",
    ),
    [],
  );
});

/**
 * Outputs are shown by their kind and place alone (docs/ui-design.md §12.3).
 * The Renderer code that places outputs in a reply, lays them out and lists
 * them never names how one was made, and a reply reaches its pictures,
 * videos and audio only through RunFiles and a turn's media component, so
 * each takes one path whatever made it. A generation call only holds the
 * tile its file then takes.
 */
const outputPresentationFiles = [
  "frontend/src/features/tasks/assistant-output.ts",
  "frontend/src/features/tasks/TaskContent.tsx",
  "frontend/src/features/tasks/RunFiles.tsx",
  "frontend/src/features/tasks/RunMedia.tsx",
  "frontend/src/features/tasks/media-calls.ts",
  "frontend/src/features/tasks/MediaStatusTile.tsx",
  "frontend/src/features/tasks/ReplyImage.tsx",
  "frontend/src/features/tasks/ReplyVideo.tsx",
  "frontend/src/features/tasks/ReplyAudio.tsx",
  "frontend/src/features/tasks/playback.ts",
  "frontend/src/features/tasks/DescribedFileCard.tsx",
  "frontend/src/features/tasks/media-grid.ts",
  "frontend/src/features/tasks/RunOutputs.tsx",
  "frontend/src/features/task-panel/TaskSidePanel.tsx",
];

/** TypeScript without its comments: a comment may tell how things came about. */
function typescriptCode(source) {
  return source
    .replace(/\/\*[\s\S]*?\*\//gu, "")
    .replace(/(^|[^:"'`])\/\/.*$/gmu, "$1");
}

function outputPresentationViolations(file, source) {
  const code = typescriptCode(source);
  const violations = [...code.matchAll(/\w*generated\w*/giu)].map(
    ([name]) => `${file} names ${name}`,
  );
  if (
    file === "frontend/src/features/tasks/TaskContent.tsx" &&
    /from\s+["']\.\/Reply(?:Image|Video|Audio)\.tsx["']/u.test(code)
  )
    violations.push(`${file} shows media outside RunFiles`);
  return violations;
}

test("the Renderer shows an output by its kind and place, never by how it was made", () => {
  for (const file of outputPresentationFiles)
    assert.deepEqual(outputPresentationViolations(file, read(file)), [], file);
  for (const [file, source] of [
    [
      "frontend/src/features/tasks/ReplyImage.tsx",
      "const strip = !!generated && items.length > 1;",
    ],
    [
      "frontend/src/features/tasks/RunOutputs.tsx",
      "const media = output.kind === 'image' || isGeneratedOutput(output);",
    ],
    [
      "frontend/src/features/tasks/TaskContent.tsx",
      'import { ReplyImageGroup } from "./ReplyImage.tsx";',
    ],
    [
      "frontend/src/features/tasks/TaskContent.tsx",
      "<ReplyImageGroup generated items={items} />",
    ],
  ])
    assert.equal(
      outputPresentationViolations(file, source).length,
      1,
      `the rule must reject ${source} in ${file}`,
    );
  // A comment may say how outputs came about, and a request generation is
  // not one.
  assert.deepEqual(
    outputPresentationViolations(
      "frontend/src/features/tasks/RunFiles.tsx",
      "// generated or presented alike\n/** Generated media. */\nconst next = requestGeneration + 1;\n",
    ),
    [],
  );
});

/**
 * Long-term item 「历史中的旧工具名 DeliverFile」: the presentation tool's
 * name before PresentFiles is read in one place, the map that names a
 * step's kind, where older history shows it as the same kind of step. No
 * code declares, offers, allows or matches a tool by that name.
 */
const legacyDeliveryNameFile = "src/product/task/view.zig";
const legacyDeliveryNameEntry = '.{ "DeliverFile", .deliver_file }';

function legacyDeliveryNameViolations(file, source) {
  const code = zigWithoutTests(source).replace(/\/\/.*$/gmu, "");
  const kept =
    file === legacyDeliveryNameFile
      ? code.replace(legacyDeliveryNameEntry, "")
      : code;
  return [...kept.matchAll(/\bDeliverFile\b/gu)].map(
    () => `${file} names DeliverFile`,
  );
}

test("the tool's name before PresentFiles is read only where a step's kind is named", () => {
  for (const file of zigFiles("src/"))
    assert.deepEqual(legacyDeliveryNameViolations(file, read(file)), [], file);
  assert.ok(read(legacyDeliveryNameFile).includes(legacyDeliveryNameEntry));
  for (const [file, source] of [
    [
      "src/product/permission/decision.zig",
      'pub const routine_host_tools = [_][]const u8{ "DeliverFile" };',
    ],
    ["src/agent/present_files.zig", 'pub const name = "DeliverFile";'],
    [
      legacyDeliveryNameFile,
      `${legacyDeliveryNameEntry},\n    if (std.mem.eql(u8, name, "DeliverFile")) return null;`,
    ],
  ])
    assert.equal(
      legacyDeliveryNameViolations(file, source).length,
      1,
      `the rule must reject ${source} in ${file}`,
    );
  // A comment or a test may name it.
  assert.deepEqual(
    legacyDeliveryNameViolations(
      "src/agent/session/guidance.zig",
      '// was DeliverFile\ntest "x" {\n    _ = "DeliverFile";\n}\n',
    ),
    [],
  );
});

/**
 * Transition T7 (docs/transition-compatibility.md): the names configuration
 * files had in earlier releases are spelled only in its module, which only
 * Application's configuration files and composition reach.
 */
const earlierPlaces = "src/app/earlier_places.zig";
const earlierConfigNames =
  /\bregistry\.json\b|\btransaction\.json\b|automatic-workspace-root\.store|\.registry\.lock/gu;

function earlierPlacesViolations(file, source) {
  // The identity migration's tests seed what 0.3.x left.
  if (file === earlierPlaces || file.endsWith("/tests.zig")) return [];
  const names = [...zigLiteralText(source).matchAll(earlierConfigNames)].map(
    ([name]) => `${file}: ${name}`,
  );
  const code = zigWithoutTests(source).replace(/\/\/[^\n]*/gu, "");
  const reached = code.match(
    file === "src/app/config_files.zig"
      ? /(?!)/u
      : file === "src/app.zig"
        ? /@import\("[^"]*earlier_places\.zig"\)|\bearlier_places\.(?!removeMessageCache\()/u
        : /\bearlier_places\b/u,
  );
  return reached ? [...names, `${file}: ${reached[0]}`] : names;
}

test("transition T7 knows the earlier places of configuration files in one module", () => {
  for (const file of zigFiles("src/"))
    assert.deepEqual(earlierPlacesViolations(file, read(file)), [], file);
  const module = read(earlierPlaces);
  for (const name of [
    '"registry.json"',
    '"transaction.json"',
    '"automatic-workspace-root.store"',
    '".registry.lock"',
  ])
    assert.ok(module.includes(name), name);
  assert.match(
    read("src/app/config_files.zig"),
    /earlier_places\.resolve\(directories, &self\.places\);/u,
  );
  for (const [file, source] of [
    ["src/app/stores.zig", 'const name = "registry.json";'],
    ["src/product/mcp/configuration.zig", 'const lock = ".registry.lock";'],
    ["src/app/stores.zig", 'const old = @import("earlier_places.zig");'],
    ["src/app.zig", "config_files.earlier_places.resolve(&directories);"],
  ])
    assert.notDeepEqual(earlierPlacesViolations(file, source), [], source);
});

/**
 * Transition T8 (docs/transition-compatibility.md): the directory 0.3.11 kept
 * copies of delivered files in is named only by its module, which only
 * Application's composition reaches, and by the directory register, which
 * keeps it closed to the Agent. Nothing keeps, reads or lists copies again.
 */
const earlierCopies = "src/app/earlier_output_copies.zig";

function earlierCopiesViolations(file, source) {
  if (file === earlierCopies) return [];
  const code = zigWithoutTests(source).replace(/\/\/[^\n]*/gu, "");
  return [
    ...code.matchAll(
      /\b(?:directory|get|path)\((?:[^()]*,\s*)?\.outputs\)|\bdata_directories\.Directory\.outputs\b/gu,
    ),
    ...(file === "src/app.zig"
      ? code.matchAll(/\bearlier_output_copies\.(?!directory\(|zig"\);)/gu)
      : code.matchAll(/\bearlier_output_copies\b/gu)),
  ].map(([use]) => `${file}: ${use}`);
}

test("transition T8 names the output copies of 0.3.11 in one module", () => {
  for (const file of zigFiles("src/"))
    assert.deepEqual(earlierCopiesViolations(file, read(file)), [], file);
  assert.match(read(earlierCopies), /return paths\.directory\(\.outputs\);/u);
  // The cleaner alone is handed it, and it stays registered until it is gone.
  assert.match(
    read("src/app.zig"),
    /const retired_directories = [^;]*earlier_output_copies\.directory\(&paths_state\)[^;]*;/u,
  );
  assert.match(read("src/app/data_directories.zig"), /^ {4}outputs,$/mu);
  for (const [file, source] of [
    ["src/app/stores.zig", "const root = paths.directory(.outputs);"],
    ["src/app.zig", "const root = paths_state.directory(.outputs);"],
    [
      "src/app/stores.zig",
      "const path = try data_directories.path(allocator, root, .outputs);",
    ],
    [
      "src/app/stores.zig",
      'const copies = @import("earlier_output_copies.zig");',
    ],
    ["src/app.zig", "earlier_output_copies.keep(io);"],
  ])
    assert.notDeepEqual(earlierCopiesViolations(file, source), [], source);
});

/**
 * Transition T9 (docs/transition-compatibility.md): what gives the Tasks and
 * plans of earlier versions an effort is one module. Only the two stores that
 * load them reach it, and nothing else looks for a Task without one.
 */
const earlierEfforts = "src/product/control/earlier_reasoning_efforts.zig";
const earlierEffortsUsers = ["src/app/stores.zig", "src/app/history_store.zig"];

function earlierEffortsViolations(file, source) {
  if (file === earlierEfforts) return [];
  let code = zigWithoutTests(source).replace(/\/\/[^\n]*/gu, "");
  // Product Control's surface passes it on, and does nothing else with it.
  if (file === "src/product/control.zig")
    code = code
      .replace(
        'const earlier_efforts_impl = @import("control/earlier_reasoning_efforts.zig");',
        "",
      )
      .replace(
        "pub const EarlierReasoningEfforts = earlier_efforts_impl.EarlierReasoningEfforts;",
        "",
      );
  return [
    ...code.matchAll(/\breasoning_effort\s+IS\s+(?:NOT\s+)?NULL\b/giu),
    ...(earlierEffortsUsers.includes(file)
      ? []
      : code.matchAll(
          /\bEarlierReasoningEfforts\b|\bearlier_reasoning_efforts\b/gu,
        )),
    ...(["src/product/models.zig", "src/product/models/runtime.zig"].includes(
      file,
    )
      ? []
      : code.matchAll(/\bdecodeReasoningEfforts\b/gu)),
  ].map(([use]) => `${file}: ${use}`);
}

test("transition T9 fills the efforts of old Tasks and plans in one module", () => {
  for (const file of zigFiles("src/"))
    if (!file.endsWith("_test.zig"))
      assert.deepEqual(earlierEffortsViolations(file, read(file)), [], file);
  assert.match(read(earlierEfforts), /WHERE reasoning_effort IS NULL/u);
  for (const [file, source] of [
    [
      "src/product/task/runtime.zig",
      "const old = product.EarlierReasoningEfforts{};",
    ],
    [
      "src/app.zig",
      "const efforts: product_control.EarlierReasoningEfforts = .{};",
    ],
    [
      "src/product/control/persistence/codec.zig",
      '"UPDATE tasks SET reasoning_effort=?1 WHERE reasoning_effort IS NULL",',
    ],
    [
      "src/product/control.zig",
      'const earlier = @import("control/earlier_reasoning_efforts.zig");',
    ],
    [
      "src/app/stores.zig",
      "const entries = try models.decodeReasoningEfforts(allocator, bytes);",
    ],
  ])
    assert.notDeepEqual(earlierEffortsViolations(file, source), [], source);
});

/**
 * Transition T3, the release identity migration
 * (docs/transition-compatibility.md): the identity 0.3.x releases ran as is
 * spelled only in its legacy module, and only Application's composition
 * reaches the migration. A few files still spell it until the change that
 * rewrites them lands; each such entry is removed with that change.
 */
const identityMigration = "src/app/identity_migration/";
const legacyIdentityModule = `${identityMigration}legacy.zig`;
/**
 * Transition T2, the installer's retirement of the 0.3.x installation
 * (packaging/windows/identity-retire.nsh): its module and its CI scenario
 * spell the retired identity too, and nothing else in packaging or scripts
 * does. Its PowerShell worker receives the identity from the module.
 */
const identityRetireModule = "packaging/windows/identity-retire.nsh";
const identityRetireWorker = "packaging/windows/identity-retire.ps1";
const identityRetireScenario = "scripts/ci/windows-identity-retire.ps1";
const legacyIdentityModules = new Set([
  legacyIdentityModule,
  identityRetireModule,
  identityRetireScenario,
]);
// The retired Bundle ID with what is made from it, but not the automation
// identity derived from today's development one, and the retired macOS data
// directory name.
const legacyIdentityValue = () =>
  /com\.metask\.metawork\.dev(?![\w-])(?!\.automation)|MetaWork Dev(?![\w])/gu;

function legacyIdentityScanFiles() {
  const all = (directory) => filesWithExtensions(directory, [""]);
  return [
    ...zigFiles("src/"),
    "build.zig",
    "app.zon",
    ...all("packaging/"),
    ...all("scripts/").filter((file) => !file.endsWith(".test.mjs")),
    ...all("frontend/src/").filter((file) => !/\.test\.tsx?$/.test(file)),
  ];
}

/**
 * Zig is checked in its string literals outside `test` blocks, so comments
 * may name the old directory; every other file is checked whole.
 */
/**
 * The text of a Zig source's literals outside `test` blocks: each quoted
 * string, each `\\` multiline literal line, and the strings that `++` joins
 * from literals alone. A join with a name (`release_bundle_id ++ ".dev"`,
 * which is how today's development identity is derived) cannot be resolved
 * here; neither can values built at comptime by other means. The rule
 * catches literals, not every way to build the value.
 */
function zigLiteralText(source) {
  const code = zigWithoutTests(source);
  const quoted = /"(?:[^"\\\n]|\\.)*"/gu;
  const strings = [...code.matchAll(quoted)].map(([literal]) => literal);
  const multiline = [...code.matchAll(/^[ \t]*\\\\(.*)$/gmu)].map(
    ([, line]) => line,
  );
  const joined = [
    ...code.matchAll(/"(?:[^"\\\n]|\\.)*"(?:\s*\+\+\s*"(?:[^"\\\n]|\\.)*")+/gu),
  ].map(([join]) =>
    [...join.matchAll(quoted)].map(([part]) => part.slice(1, -1)).join(""),
  );
  return [...strings, ...multiline, ...joined].join("\n");
}

function legacyIdentityViolations(file, source) {
  if (legacyIdentityModules.has(file)) return [];
  const text = file.endsWith(".zig") ? zigLiteralText(source) : source;
  return [...text.matchAll(legacyIdentityValue())].map(
    ([value]) => `${file}: ${value}`,
  );
}

function identityMigrationImportViolations(file, source) {
  if (file === "src/app.zig" || file.startsWith(identityMigration)) return [];
  return /@import\("[^"]*identity_migration\//u.test(source) ? [file] : [];
}

test("transition T3 spells the retired identity only in its legacy module", () => {
  for (const file of legacyIdentityScanFiles())
    assert.deepEqual(legacyIdentityViolations(file, read(file)), [], file);
  assert.match(read(legacyIdentityModule), /"com\.metask\.metawork\.dev"/u);
  for (const [file, source] of [
    [
      "src/product/account/credential_store.zig",
      'pub const service = "com.metask.metawork.dev.account";',
    ],
    ["src/app/identity.zig", 'const name = "MetaWork Dev";'],
    [
      "src/app/identity_migration/root.zig",
      'const id = "com.metask.metawork.dev";',
    ],
    ["scripts/dev.mjs", 'const identifier = "com.metask.metawork.dev";'],
    [
      "packaging/macos/entitlements.plist",
      "<string>com.metask.metawork.dev.mcp</string>",
    ],
    [
      "frontend/src/app/App.tsx",
      'const folder = "Application Support/MetaWork Dev";',
    ],
    ["src/app/paths.zig", "const id =\n    \\\\com.metask.metawork.dev\n;"],
    ["src/app/paths.zig", 'const id = "com.metask.metawork" ++ ".dev";'],
    ["src/app/paths.zig", 'const name = "MetaWork" ++ " " ++ "Dev";'],
    [
      "packaging/windows/migration.nsh",
      '!define MW_SDK "Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\com.metask.metawork.dev"',
    ],
    [
      "packaging/windows/migration.ps1",
      "$application = Join-Path $env:LOCALAPPDATA 'com.metask.metawork.dev'",
    ],
    [identityRetireWorker, "$legacyKey = 'Uninstall\\com.metask.metawork.dev'"],
    ["scripts/ci/windows-migration.ps1", "$id = 'com.metask.metawork.dev'"],
    ["app.zon", '.{\n    .id = "com.metask.metawork.dev",\n}\n'],
  ])
    assert.notDeepEqual(
      legacyIdentityViolations(file, source),
      [],
      `the T3 literal rule must reject ${source} in ${file}`,
    );
  for (const [file, source] of [
    [
      "src/app/identity.zig",
      'const service = "com.metask.metawork.dev.automation.account";',
    ],
    [
      "src/app/paths.zig",
      'test "x" {\n    const root = "/Users/test/MetaWork Dev";\n}\n',
    ],
    [
      "src/app/identity_migration/data_root.zig",
      "//! `Application Support/MetaWork Dev` moves",
    ],
    [legacyIdentityModule, 'pub const bundle_id = "com.metask.metawork.dev";'],
    [identityRetireModule, '!define MW_LEGACY_ID "com.metask.metawork.dev"'],
    [identityRetireScenario, "$legacyId = 'com.metask.metawork.dev'"],
    ["scripts/dev.mjs", 'const name = "MetaWork Devices";'],
    // A join through a name is out of the rule's reach (zigLiteralText).
    [
      "src/app/identity.zig",
      'pub const development_bundle_id = release_bundle_id ++ ".dev";',
    ],
  ])
    assert.deepEqual(
      legacyIdentityViolations(file, source),
      [],
      `the T3 literal rule must accept ${source} in ${file}`,
    );
});

test("transition T3 is reached only from one row of Application's startup migrations", () => {
  for (const file of zigFiles("src/"))
    assert.deepEqual(
      identityMigrationImportViolations(file, read(file)),
      [],
      `${file} may not import ${identityMigration}`,
    );
  const startup = zigWithoutTests(read("src/app.zig"));
  assert.equal(
    [...startup.matchAll(/identity_migration\/root\.zig/gu)].length,
    1,
    "src/app.zig reaches the migration from one row of startup_migrations",
  );
  assert.match(
    startup,
    /const startup_migrations = startupMigrationsFor\(app_identity\.artifact_kind\);/u,
  );
  assert.match(
    startup,
    /return if \(kind == \.release\) &\.\{\s*@import\("app\/identity_migration\/root\.zig"\)\.migration,\s*\} else &\.\{\};/u,
  );

  assert.doesNotMatch(read("build.zig"), /identity_migration\//u);
  for (const [file, source] of [
    [
      "src/app/paths.zig",
      'const migration = @import("identity_migration/root.zig");',
    ],
    [
      "src/app/stores.zig",
      'const legacy = @import("identity_migration/legacy.zig");',
    ],
  ])
    assert.deepEqual(
      identityMigrationImportViolations(file, source),
      [file],
      `the T3 import rule must reject ${source} in ${file}`,
    );
  assert.deepEqual(
    identityMigrationImportViolations(
      "src/app/identity_migration/root.zig",
      'const legacy = @import("legacy.zig");',
    ),
    [],
  );
});

/**
 * Transition T2's reach: only the installer hooks include its module, at one
 * place; its functions are called from the four places the Native SDK leaves
 * before and after its own folder check (GUIINIT, the welcome page's leave,
 * PREINSTALL, POSTINSTALL); only the module names its worker; and one CI step
 * runs its scenario.
 */
const identityRetireCalls = new Map([
  [
    "packaging/windows/migration.nsh",
    [
      "MetaWorkRetireSelectDirectory",
      "MetaWorkRetirePreinstall",
      "MetaWorkRetirePostinstall",
    ],
  ],
  ["packaging/windows/close-running.nsh", ["MetaWorkRetireWelcomeLeave"]],
]);

function identityRetireViolations(file, source) {
  if (file === identityRetireModule || file === identityRetireScenario)
    return [];
  const violations = [];
  const includes = [
    ...source.matchAll(/^\s*!include\b[^\n]*identity-retire\.nsh/gmu),
  ].length;
  if (includes !== (file === "packaging/windows/migration.nsh" ? 1 : 0))
    violations.push(`${file}: includes identity-retire.nsh ${includes} times`);
  // The scenario's own name, windows-identity-retire.ps1, is not the worker.
  if (
    file !== identityRetireWorker &&
    /(?<![\w-])identity-retire\.ps1/u.test(source)
  )
    violations.push(`${file}: names the worker`);
  const expected = identityRetireCalls.get(file) ?? [];
  const calls = [...source.matchAll(/\bCall\s+(MetaWorkRetire\w*)/gu)].map(
    ([, name]) => name,
  );
  if (calls.join() !== expected.join())
    violations.push(`${file}: calls ${calls.join(", ") || "nothing"}`);
  return violations;
}

test("transition T2 is reached only from the installer hooks' four places", () => {
  const files = [
    ...filesWithExtensions("packaging/", [""]),
    ...filesWithExtensions("scripts/", [""]).filter(
      (file) => !file.endsWith(".test.mjs"),
    ),
  ];
  for (const file of files)
    assert.deepEqual(identityRetireViolations(file, read(file)), [], file);
  for (const file of [identityRetireModule, identityRetireWorker])
    assert.ok(existsSync(new URL(file, root)), file);
  const workflows = [
    ".github/workflows/ci.yml",
    ".github/workflows/release.yml",
  ];
  assert.deepEqual(
    workflows.map(
      (file) =>
        [
          ...read(file).matchAll(
            /run: \.\/scripts\/ci\/windows-identity-retire\.ps1/gu,
          ),
        ].length,
    ),
    [1, 1],
    "one step in each workflow runs the T2 scenario",
  );
  for (const [file, source] of [
    [
      "packaging/windows/close-running.nsh",
      '!include /CHARSET=UTF8 "${__FILEDIR__}\\identity-retire.nsh"\nCall MetaWorkRetireWelcomeLeave',
    ],
    [
      "packaging/windows/close-running.nsh",
      "Function MetaWorkCloseSdkApp\n  Call MetaWorkRetireWelcomeLeave\n  Call MetaWorkRetirePreinstall\nFunctionEnd",
    ],
    ["packaging/windows/migration.nsh", "Call MetaWorkRetirePreinstall"],
    [
      "packaging/windows/migration.ps1",
      '& "$PSScriptRoot\\identity-retire.ps1" -AppId $AppId',
    ],
    [
      "scripts/package-windows.mjs",
      'const hooks = "identity-retire.nsh";\n!include identity-retire.nsh',
    ],
  ])
    assert.notDeepEqual(
      identityRetireViolations(file, source),
      [],
      `the T2 rule must reject ${JSON.stringify(source)} in ${file}`,
    );
  assert.deepEqual(
    identityRetireViolations(
      "packaging/windows/close-running.nsh",
      '!if "${P}" == ""\n  Call MetaWorkRetireWelcomeLeave\n!endif',
    ),
    [],
  );
});

/**
 * Transition T4, importing what the identity migration left for the user
 * (src/app/identity_migration/legacy_import.zig): Application's composition
 * imports it once and installs its Bridge host only in a release build of
 * the release identity on macOS; its command is one entry of the command
 * table, one handler, and one entry among the failures the Bridge does not
 * record.
 */
const legacyCredentialsImport = `${identityMigration}legacy_import.zig`;
const legacyCredentialsCommand = "metawork.identity.legacyCredentials";

function legacyCredentialsViolations(file, source) {
  const code = file.endsWith(".zig") ? zigWithoutTests(source) : source;
  const violations = [];
  // Zig is checked in its string literals, so comments may name it.
  const literals = file.endsWith(".zig") ? zigLiteralText(source) : source;
  if (
    file !== "src/bridge/commands.zig" &&
    file !== "app.zon" &&
    literals.includes(legacyCredentialsCommand)
  )
    violations.push(`${file} spells ${legacyCredentialsCommand}`);
  if (
    file !== "src/bridge/dispatcher.zig" &&
    file !== "src/bridge/commands.zig" &&
    /\bidentity_legacy_credentials\b/u.test(code)
  )
    violations.push(`${file} reaches the T4 command`);
  if (
    file !== "src/app.zig" &&
    !file.startsWith(identityMigration) &&
    /@import\("[^"]*legacy_import\.zig"\)/u.test(code)
  )
    violations.push(`${file} imports ${legacyCredentialsImport}`);
  return violations;
}

test("transition T4's import of what was left for the user has one command and one host", () => {
  for (const file of [...zigFiles("src/"), "app.zon"])
    assert.deepEqual(legacyCredentialsViolations(file, read(file)), [], file);
  const app = zigWithoutTests(read("src/app.zig"));
  assert.equal(
    [...app.matchAll(/@import\("[^"]*legacy_import\.zig"\)/gu)].length,
    1,
  );
  assert.match(
    app,
    /const legacy_credentials_enabled = builtin\.os\.tag == \.macos and app_identity\.artifact_kind == \.release;/u,
  );
  assert.match(
    app,
    /if \(comptime legacy_credentials_enabled\)\s*self\.dispatcher\.\?\.setLegacyCredentialsHost\(/u,
  );
  assert.equal([...app.matchAll(/setLegacyCredentialsHost\(/gu)].length, 1);
  const commands = read("src/bridge/commands.zig");
  assert.equal(
    [...commands.matchAll(/"metawork\.identity\.legacyCredentials"/gu)].length,
    1,
  );
  const dispatcher = zigWithoutTests(read("src/bridge/dispatcher.zig"));
  assert.equal(
    [...dispatcher.matchAll(/commands\.identity_legacy_credentials\b/gu)]
      .length,
    2,
  );
  assert.equal(
    [...read("app.zon").matchAll(/"metawork\.identity\.legacyCredentials"/gu)]
      .length,
    1,
  );
  for (const [file, source] of [
    [
      "src/app/settings.zig",
      'const legacy = @import("identity_migration/legacy_import.zig");',
    ],
    [
      "src/bridge/dispatcher.zig",
      'const name = "metawork.identity.legacyCredentials";',
    ],
    [
      "src/app/drafts_coordinator.zig",
      "_ = bridge_commands.identity_legacy_credentials;",
    ],
  ])
    assert.notDeepEqual(
      legacyCredentialsViolations(file, source),
      [],
      `the T4 import rule must reject ${source} in ${file}`,
    );
  for (const [file, source] of [
    [
      "src/app.zig",
      'const legacy_credentials = @import("app/identity_migration/legacy_import.zig");',
    ],
    [
      "src/bridge/dispatcher.zig",
      ".{ .name = commands.identity_legacy_credentials, .function = legacyCredentials },",
    ],
    [
      "src/bridge/dispatcher.zig",
      'test "x" {\n    _ = "metawork.identity.legacyCredentials";\n}\n',
    ],
  ])
    assert.deepEqual(
      legacyCredentialsViolations(file, source),
      [],
      `the T4 import rule must accept ${source} in ${file}`,
    );
});

/**
 * Zig source with its `test` blocks removed: test fixtures may spell any
 * value. Strings, character literals and comments are skipped while
 * matching braces, so a brace inside them does not end a block early.
 */
function zigWithoutTests(source) {
  let output = "";
  let index = 0;
  const testStart = /(^|\n)[ \t]*test\b[^{\n]*\{/g;
  while (index < source.length) {
    testStart.lastIndex = index;
    const match = testStart.exec(source);
    if (!match) {
      output += source.slice(index);
      break;
    }
    output += source.slice(index, match.index + match[1].length);
    let depth = 1;
    let cursor = match.index + match[0].length;
    while (cursor < source.length && depth > 0) {
      const char = source[cursor];
      if (char === "/" && source[cursor + 1] === "/") {
        cursor = source.indexOf("\n", cursor);
        if (cursor === -1) cursor = source.length;
        continue;
      }
      if (char === "\\" && source[cursor + 1] === "\\") {
        cursor = source.indexOf("\n", cursor);
        if (cursor === -1) cursor = source.length;
        continue;
      }
      if (char === '"' || char === "'") {
        cursor++;
        while (cursor < source.length && source[cursor] !== char) {
          if (source[cursor] === "\\") cursor++;
          cursor++;
        }
        cursor++;
        continue;
      }
      if (char === "{") depth++;
      else if (char === "}") depth--;
      cursor++;
    }
    index = cursor;
  }
  return output;
}

/**
 * The development and automation identities derive from the release one
 * (src/app/identity.zig); production code never spells their values.
 */
function spelledIdentityViolations(file, source) {
  const code = zigWithoutTests(source);
  const violations = [];
  for (const [literal] of code.matchAll(
    /"(?:[^"\\\n]|\\.)*(?:com\.metask\.metawork\.dev|MetaWork (?:Dev|Automation))(?:[^"\\\n]|\\.)*"/g,
  ))
    violations.push(`${file}: ${literal}`);
  return violations;
}

test("development and automation identities are derived, never spelled", () => {
  for (const file of zigFiles("src/"))
    if (file !== legacyIdentityModule)
      assert.deepEqual(spelledIdentityViolations(file, read(file)), [], file);
  for (const [file, source] of [
    [
      "src/app/identity.zig",
      'pub const development_bundle_id = "com.metask.metawork.dev";',
    ],
    ["src/app/identity.zig", 'const name = "MetaWork Dev";'],
    ["src/app/paths.zig", 'const name = "MetaWork Automation";'],
    [
      "src/app/instance_lease.zig",
      'const key = literal("Software\\\\Uninstall\\\\com.metask.metawork.dev");',
    ],
    [
      "src/app/mcp_platform.zig",
      'pub const service = "com.metask.metawork.dev.automation.mcp";',
    ],
  ])
    assert.notDeepEqual(
      spelledIdentityViolations(file, source),
      [],
      `the identity rule must reject ${source} in ${file}`,
    );
  for (const source of [
    'test "pins" {\n    try expect("com.metask.metawork.dev", id);\n    const json = "{\\"x\\":1}";\n}\n',
    'pub const release_bundle_id = "com.metask.metawork";',
    "// com.metask.metawork.dev in a comment",
  ])
    assert.deepEqual(
      spelledIdentityViolations("src/app/identity.zig", source),
      [],
      `the identity rule must accept ${source}`,
    );
});

test("an installed distribution runs as the Bundle ID its installer and signature carry", () => {
  const identity = read("src/app/identity.zig");
  const build = read("build.zig");
  // Runtime: the installed distribution is the release build, whose
  // runner id is the release id, which app.zon must name.
  assert.match(identity, /\.release => \.distribution,/);
  assert.match(identity, /\.release => release_bundle_id,/);
  assert.match(
    identity,
    /if \(!std\.mem\.eql\(u8, bundle_id, release_bundle_id\)\)\s*@compileError\("app\.zon \.id must be the release Bundle ID"\);/,
  );
  // That refusal is proven: a manifest naming another identity.
  assert.match(
    build,
    /other_manifest_identity\.addImport\("app_manifest_zon", b\.createModule\(\.\{ \.root_source_file = other_manifest \}\)\);[\s\S]*other_manifest_check\.expect_errors = \.\{ \.contains = "app\.zon \.id must be the release Bundle ID" \};/,
  );
  // Signature and installer: both carry app.zon's id, checked at packaging.
  assert.match(
    read("scripts/package-macos.mjs"),
    /\["CFBundleIdentifier", localProductIdentity\.bundleId\]/,
  );
  assert.match(
    read("scripts/package-windows.mjs"),
    /`\.app_id = "\$\{manifest\.identity\.bundleId\}"`/,
  );
  // Local development signs as the development identity.
  assert.match(
    read("scripts/dev.mjs"),
    /options\.identifier \?\? localDevelopmentBundleId/,
  );
});

const legacyHandoffImport = "src/product/drafts/legacy_handoff_import.zig";

/**
 * The handoff drafts import: its file is imported only by the drafts module
 * root, and only the drafts coordinator and the Bridge command reach it.
 */
function legacyHandoffImportViolations(file, source) {
  const violations = [];
  if (
    file !== "src/product/drafts.zig" &&
    file !== legacyHandoffImport &&
    /@import\("[^"]*legacy_handoff_import\.zig"\)/.test(source)
  )
    violations.push(`${file} imports ${legacyHandoffImport}`);
  if (
    ![
      "src/product/drafts.zig",
      legacyHandoffImport,
      "src/app/drafts_coordinator.zig",
      "src/app.zig",
      "src/bridge/dispatcher.zig",
    ].includes(file) &&
    /\blegacy_handoff_import\b/.test(source)
  )
    violations.push(`${file} reaches legacy_handoff_import`);
  if (
    // The module's own comment lists the command among what to remove.
    ![
      "src/bridge/commands.zig",
      "src/bridge/dispatcher.zig",
      legacyHandoffImport,
    ].includes(file) &&
    /metawork\.drafts\.importLegacy|drafts_import_legacy/.test(source)
  )
    violations.push(`${file} names the importLegacy command`);
  return violations;
}

test("the handoff drafts import is reached only through its command", () => {
  for (const file of zigFiles("src/"))
    assert.deepEqual(
      legacyHandoffImportViolations(file, read(file)),
      [],
      `${file} may not reach ${legacyHandoffImport}`,
    );
  assert.ok(existsSync(new URL(legacyHandoffImport, root)));
  assert.match(
    read("src/product/drafts.zig"),
    /@import\("drafts\/legacy_handoff_import\.zig"\)/,
  );
  for (const [file, source] of [
    [
      "src/product/drafts/store.zig",
      'const legacy = @import("legacy_handoff_import.zig");',
    ],
    [
      "src/product/control/runtime.zig",
      "_ = drafts.legacy_handoff_import.import(store, item);",
    ],
    [
      "src/app/inbox_coordinator.zig",
      'const name = "metawork.drafts.importLegacy";',
    ],
  ])
    assert.notDeepEqual(
      legacyHandoffImportViolations(file, source),
      [],
      `the handoff import rule must reject ${source} in ${file}`,
    );
});
