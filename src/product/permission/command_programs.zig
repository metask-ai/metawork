//! Commands whose effect is code the command does not itself show.
//!
//! A remembered "allow the same command" is a promise the card must be able
//! to state in full. `python build.py` keeps the same text while build.py
//! changes, and in the manual approval mode the Agent edits Workspace files
//! without asking, so remembering it would let through whatever code is put
//! there later. The card offers to remember an allow only for a command none
//! of whose programs runs code from a file or from its own text; it still
//! offers to remember a denial, which only narrows.
//!
//! The list is MetaWork's own constant, after Codex's banned prefix
//! suggestions (`codex-rs/core/src/exec_policy.rs`), and a remembered command
//! prefix will reuse it. It reads the command's literal words only: a program
//! reached another way (an alias, a function, a path the shell finds) is not
//! seen. It decides what the card offers, never what runs; it is no boundary.
//! `git` is not listed although its hooks are Workspace files: nearly every
//! git command would lose its remembered allow, and hooks are a narrower
//! path than a script the command names.

const std = @import("std");

/// Interpreters and runtimes.
const interpreters = [_][]const u8{
    "python",  "python2", "python3", "py",      "pythonw", "pypy",  "pypy3",  "node",   "nodejs",
    "deno",    "bun",     "tsx",     "ts-node", "ruby",    "irb",   "perl",   "php",    "lua",
    "luajit",  "rscript", "r",       "julia",   "java",    "javaw", "jshell", "kotlin", "scala",
    "groovy",  "dotnet",  "go",      "cargo",   "rustc",   "swift", "elixir", "erl",    "osascript",
    "wscript", "cscript", "mshta",   "zig",
};

/// Shells and command interpreters.
const shells = [_][]const u8{
    "sh", "bash", "zsh", "fish", "dash", "ksh", "csh", "tcsh", "cmd", "powershell", "pwsh", "busybox",
};

/// Package managers and build tools: they run project-defined scripts.
const builders = [_][]const u8{
    "npm",     "npx",    "pnpm",     "pnpx",     "yarn",   "bunx",    "corepack",   "pip",     "pip3",    "pipx",
    "uv",      "uvx",    "poetry",   "pipenv",   "conda",  "mamba",   "make",       "gmake",   "nmake",   "mingw32-make",
    "just",    "task",   "cmake",    "ninja",    "gradle", "gradlew", "mvn",        "mvnw",    "ant",     "sbt",
    "rake",    "bundle", "gem",      "composer", "tox",    "nox",     "pytest",     "invoke",  "msbuild", "vite",
    "webpack", "jest",   "vitest",   "mocha",    "ava",    "karma",   "playwright", "cypress", "turbo",   "nx",
    "lerna",   "bazel",  "bazelisk", "meson",
};

/// Containers and virtual machines: they run an image or a distribution's
/// programs, given by the command or by a Workspace file (a Dockerfile).
const containers = [_][]const u8{ "docker", "podman", "nerdctl", "wsl" };

/// Launchers: they run whatever program follows.
const launchers = [_][]const u8{
    "env",           "sudo",      "doas", "nohup",   "time",    "timeout", "watch", "xargs",             "exec",
    "eval",          "source",    ".",    "start",   "call",    "runas",   "iex",   "invoke-expression", "invoke-command",
    "start-process", "start-job", "nice", "command", "builtin",
};

/// Programs that run code they are given. Compared in lower case, without a
/// directory or an executable extension.
pub const programs = interpreters ++ shells ++ builders ++ containers ++ launchers;

/// Shell words that open a command rather than name a program: the word
/// after them is in a program's position. `for … in …` lists no program; its
/// `do` opens one.
const keywords = [_][]const u8{ "if", "then", "do", "else", "elif", "while", "until", "!", "{", "(" };

/// Programs that run code only when given one of these arguments: a command
/// to execute for each match, or a program file.
const argument_rules = [_]struct { programs: []const []const u8, arguments: []const []const u8, prefixes: []const []const u8 }{
    .{ .programs = &.{"find"}, .arguments = &.{ "-exec", "-execdir", "-ok", "-okdir" }, .prefixes = &.{} },
    .{ .programs = &.{ "awk", "gawk", "mawk", "nawk" }, .arguments = &.{ "-f", "--file" }, .prefixes = &.{"--file="} },
    .{ .programs = &.{"sed"}, .arguments = &.{ "-f", "--file" }, .prefixes = &.{"--file="} },
};

/// Extensions of a file that is run as a program or a script.
const script_extensions = [_][]const u8{
    ".sh", ".bash", ".zsh", ".ps1", ".psm1", ".bat", ".cmd", ".vbs", ".js",  ".mjs", ".cjs",
    ".ts", ".py",   ".pyw", ".rb",  ".pl",   ".php", ".lua", ".r",   ".jar",
};

/// Executable extensions dropped before comparing a program's name.
const executable_extensions = [_][]const u8{ ".exe", ".com" };

/// Whether `command` may run code it does not itself show: any of its
/// programs is on the list, is a script, is a variable, or is given an
/// argument that runs code; it substitutes another command's output; or it
/// cannot be read word by word.
pub fn runsCode(command: []const u8) bool {
    // Command substitution and process substitution run commands of their
    // own, in any position.
    if (std.mem.indexOf(u8, command, "$(") != null or
        std.mem.indexOfScalar(u8, command, '`') != null or
        std.mem.indexOf(u8, command, "<(") != null or
        std.mem.indexOf(u8, command, ">(") != null)
        return true;
    // An escaped quote changes where words end in ways a plain reading
    // cannot follow.
    if (std.mem.indexOf(u8, command, "\\\"") != null or std.mem.indexOf(u8, command, "\\'") != null)
        return true;
    var words = Words{ .text = command };
    var at_program = true;
    // A PowerShell `$name` in a program's position, waiting for its `=`.
    var after_variable = false;
    // The program just named runs code when given one of these arguments.
    var rule: ?usize = null;
    while (true) {
        const word = words.next() catch return true;
        switch (word) {
            // A variable named as the program runs whatever it holds.
            .end => return after_variable,
            .separator => {
                if (after_variable) return true;
                at_program = true;
                rule = null;
            },
            .word => |value| {
                if (after_variable) {
                    after_variable = false;
                    // `$result = node x.js`: the right side is a command.
                    if (value.len != 0 and value[value.len - 1] == '=') {
                        at_program = true;
                        continue;
                    }
                    // Anything else runs whatever the variable holds.
                    return true;
                }
                if (rule) |index| {
                    if (codeArgument(index, value)) return true;
                    continue;
                }
                if (!at_program) continue;
                // `NAME=value` before a program sets its environment.
                if (assignment(value)) continue;
                // An empty program name says nothing of what runs.
                if (value.len == 0) return true;
                // `do`, `then` and the like open a command: the next word is
                // in a program's position.
                if (keyword(value)) continue;
                if (value[0] == '$') {
                    // `$name=node x.js` assigns what the right side runs.
                    if (std.mem.indexOfScalar(u8, value, '=')) |equals| {
                        const right = value[equals + 1 ..];
                        if (right.len == 0) continue;
                        if (codeProgram(right)) return true;
                        at_program = false;
                        continue;
                    }
                    after_variable = true;
                    at_program = false;
                    continue;
                }
                if (codeProgram(value)) return true;
                rule = argumentRule(value);
                at_program = false;
            },
        }
    }
}

fn keyword(word: []const u8) bool {
    for (keywords) |listed| if (std.mem.eql(u8, word, listed)) return true;
    return false;
}

fn argumentRule(word: []const u8) ?usize {
    var lowered: [128]u8 = undefined;
    const name = baseName(word);
    if (name.len > lowered.len) return null;
    const program = withoutExecutableExtension(std.ascii.lowerString(&lowered, name));
    for (argument_rules, 0..) |entry, index| {
        for (entry.programs) |listed| if (std.mem.eql(u8, program, listed)) return index;
    }
    return null;
}

fn codeArgument(rule: usize, word: []const u8) bool {
    const entry = argument_rules[rule];
    for (entry.arguments) |argument| if (std.mem.eql(u8, word, argument)) return true;
    for (entry.prefixes) |prefix| if (std.mem.startsWith(u8, word, prefix)) return true;
    return false;
}

fn withoutExecutableExtension(program: []const u8) []const u8 {
    for (executable_extensions) |extension| {
        if (std.mem.endsWith(u8, program, extension)) return program[0 .. program.len - extension.len];
    }
    return program;
}

fn assignment(word: []const u8) bool {
    const equals = std.mem.indexOfScalar(u8, word, '=') orelse return false;
    if (equals == 0) return false;
    for (word[0..equals], 0..) |byte, index| {
        if (!(std.ascii.isAlphabetic(byte) or byte == '_' or (index != 0 and std.ascii.isDigit(byte)))) return false;
    }
    return true;
}

fn codeProgram(word: []const u8) bool {
    var lowered: [128]u8 = undefined;
    // A program name longer than any listed one is checked as a path only.
    const name = baseName(word);
    for (script_extensions) |extension| {
        if (name.len > extension.len and std.ascii.endsWithIgnoreCase(name, extension)) return true;
    }
    // A program named by a path runs a file the Workspace may hold.
    if (std.mem.indexOfAny(u8, word, "/\\") != null) return true;
    if (name.len > lowered.len) return false;
    const program = withoutExecutableExtension(std.ascii.lowerString(&lowered, name));
    for (programs) |listed| if (std.mem.eql(u8, program, listed)) return true;
    return false;
}

fn baseName(word: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfAny(u8, word, "/\\") orelse return word;
    return word[slash + 1 ..];
}

/// Splits a command into words and separators, honouring quotes. No escape
/// processing: Windows paths keep their backslashes. Unbalanced quotes are
/// an error, so the caller treats the command as unreadable.
const Words = struct {
    text: []const u8,
    index: usize = 0,
    buffer: [4096]u8 = undefined,

    const Token = union(enum) { word: []const u8, separator, end };

    fn next(self: *Words) error{Unreadable}!Token {
        while (self.index < self.text.len and (self.text[self.index] == ' ' or self.text[self.index] == '\t'))
            self.index += 1;
        if (self.index == self.text.len) return .end;
        const byte = self.text[self.index];
        if (byte == '\n' or byte == '\r' or byte == ';' or byte == '|' or byte == '&' or byte == '(' or byte == ')' or byte == '{' or byte == '}') {
            while (self.index < self.text.len and std.mem.indexOfScalar(u8, "\r\n;|&(){}", self.text[self.index]) != null)
                self.index += 1;
            return .separator;
        }
        var len: usize = 0;
        while (self.index < self.text.len) {
            const current = self.text[self.index];
            if (current == ' ' or current == '\t' or std.mem.indexOfScalar(u8, "\r\n;|&(){}", current) != null) break;
            if (current == '"' or current == '\'') {
                const close = std.mem.indexOfScalarPos(u8, self.text, self.index + 1, current) orelse return error.Unreadable;
                const quoted = self.text[self.index + 1 .. close];
                if (len + quoted.len > self.buffer.len) return error.Unreadable;
                @memcpy(self.buffer[len..][0..quoted.len], quoted);
                len += quoted.len;
                self.index = close + 1;
                continue;
            }
            if (len == self.buffer.len) return error.Unreadable;
            self.buffer[len] = current;
            len += 1;
            self.index += 1;
        }
        return .{ .word = self.buffer[0..len] };
    }
};

test "interpreters, shells, build tools and launchers run code; plain commands do not" {
    for ([_][]const u8{
        "python build.py",
        "python3 -c \"print(1)\"",
        "PYTHON.EXE script.py",
        "C:\\Python312\\python.exe x.py",
        "node scripts/gen.mjs",
        "npm run build",
        "npm install",
        "pnpm test",
        "npx vitest",
        "make all",
        "cargo test",
        "go run .",
        "bash -c 'rm -rf build'",
        "pwsh -File deploy.ps1",
        "powershell -Command Get-Item .",
        "cmd /c build.bat",
        "sudo apt-get update",
        "env FOO=1 ls",
        "xargs rm < list.txt",
    }) |command| try std.testing.expect(runsCode(command));
    for ([_][]const u8{
        "git status",
        "git diff --stat",
        "ls -la",
        "dir",
        "rg TODO src",
        "Get-ChildItem -Recurse",
        "echo done",
        "cat README.md",
        "mkdir build",
    }) |command| try std.testing.expect(!runsCode(command));
}

test "a script run by path, or any program named by a path, runs code" {
    for ([_][]const u8{
        "./build.sh",
        ".\\deploy.ps1",
        "tools/gen",
        "C:\\work\\run.bat --fast",
        "deploy.cmd",
        "scripts\\setup.py",
    }) |command| try std.testing.expect(runsCode(command));
}

test "every program of a compound command counts, after its environment" {
    try std.testing.expect(runsCode("git pull && npm ci"));
    try std.testing.expect(runsCode("ls; python x.py"));
    try std.testing.expect(runsCode("cat list | xargs rm"));
    try std.testing.expect(runsCode("cd build\nmake"));
    try std.testing.expect(runsCode("FOO=1 BAR=2 node x.js"));
    try std.testing.expect(runsCode("(cd sub && ./run.sh)"));
    // Arguments are not programs.
    try std.testing.expect(!runsCode("git commit -m \"run python later\""));
    try std.testing.expect(!runsCode("echo npm run build"));
    try std.testing.expect(!runsCode("ls && git status || echo none"));
}

test "a command that substitutes, or cannot be read word by word, runs code" {
    for ([_][]const u8{
        "echo $(whoami)",
        "echo `date`",
        "diff <(ls a) <(ls b)",
        "echo \"unbalanced",
        "echo 'unbalanced",
    }) |command| try std.testing.expect(runsCode(command));
    try std.testing.expect(!runsCode(""));
    try std.testing.expect(!runsCode("   "));
}

test "shell keywords open a command: the program after them counts" {
    for ([_][]const u8{
        "for f in t/*.py; do python \"$f\"; done",
        "if test -f x; then ./run.sh; fi",
        "while true; do make; done",
        "until false; do node x.js; done",
        "if git diff --quiet; then echo same; else npm test; fi",
        "! python check.py",
    }) |command| try std.testing.expect(runsCode(command));
    try std.testing.expect(!runsCode("if git diff --quiet; then echo same; fi"));
    try std.testing.expect(!runsCode("for f in a b; do echo $f; done"));
}

test "an escaped quote, or a variable named as the program, is not read further" {
    for ([_][]const u8{
        "echo \\\" ; python x.py ; echo \\\"",
        "echo \\' ; python x.py ; echo \\'",
        "$CMD --version",
        "$CMD",
        "$CMD; ls",
        "\"\" build",
    }) |command| try std.testing.expect(runsCode(command));
}

test "a PowerShell assignment's right side is a command" {
    for ([_][]const u8{
        "$r = node x.js",
        "$out=python x.py",
        "$r += npm test",
        "$items = Get-ChildItem; $r = pwsh -File build.ps1",
    }) |command| try std.testing.expect(runsCode(command));
    try std.testing.expect(!runsCode("$env:FOO = \"x\"; git status"));
    try std.testing.expect(!runsCode("$files = Get-ChildItem src"));
}

test "build tools, test runners, containers and launchers run code" {
    for ([_][]const u8{
        "zig build test",
        "docker run --rm image",
        "podman build .",
        "jest",
        "vitest run",
        "mocha test",
        "bazel test //...",
        "meson compile -C build",
        "wsl ls",
        "nice -n 10 python x.py",
        "command -v python",
    }) |command| try std.testing.expect(runsCode(command));
}

test "find, awk and sed run code only when given a command or a program file" {
    for ([_][]const u8{
        "find . -name \"*.tmp\" -exec rm {} +",
        "find . -execdir ls ;",
        "awk -f prog.awk data.txt",
        "gawk --file=prog.awk data.txt",
        "sed -f edits.sed in.txt",
        "ls | awk -f prog.awk",
    }) |command| try std.testing.expect(runsCode(command));
    for ([_][]const u8{
        "find . -name \"*.py\"",
        "awk '{print $1}' data.txt",
        "sed -n 1p file.txt",
    }) |command| try std.testing.expect(!runsCode(command));
}

test "the program table is lower case, without duplicates, and every entry is recognised" {
    for (programs, 0..) |program, index| {
        for (program) |byte| try std.testing.expect(!std.ascii.isUpper(byte));
        for (programs[index + 1 ..]) |other| try std.testing.expect(!std.mem.eql(u8, program, other));
        try std.testing.expect(codeProgram(program));
    }
}
