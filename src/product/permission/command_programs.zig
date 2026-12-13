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
    "wscript", "cscript", "mshta",
};

/// Shells and command interpreters.
const shells = [_][]const u8{
    "sh", "bash", "zsh", "fish", "dash", "ksh", "csh", "tcsh", "cmd", "powershell", "pwsh", "busybox",
};

/// Package managers and build tools: they run project-defined scripts.
const builders = [_][]const u8{
    "npm",     "npx",    "pnpm",   "pnpx",     "yarn",   "bunx",    "corepack", "pip",    "pip3",    "pipx",
    "uv",      "uvx",    "poetry", "pipenv",   "conda",  "mamba",   "make",     "gmake",  "nmake",   "mingw32-make",
    "just",    "task",   "cmake",  "ninja",    "gradle", "gradlew", "mvn",      "mvnw",   "ant",     "sbt",
    "rake",    "bundle", "gem",    "composer", "tox",    "nox",     "pytest",   "invoke", "msbuild", "vite",
    "webpack",
};

/// Launchers: they run whatever program follows.
const launchers = [_][]const u8{
    "env",           "sudo",      "doas", "nohup", "time", "timeout", "watch", "xargs",             "exec",
    "eval",          "source",    ".",    "start", "call", "runas",   "iex",   "invoke-expression", "invoke-command",
    "start-process", "start-job",
};

/// Programs that run code they are given. Compared in lower case, without a
/// directory or an executable extension.
pub const programs = interpreters ++ shells ++ builders ++ launchers;

/// Extensions of a file that is run as a program or a script.
const script_extensions = [_][]const u8{
    ".sh", ".bash", ".zsh", ".ps1", ".psm1", ".bat", ".cmd", ".vbs", ".js",  ".mjs", ".cjs",
    ".ts", ".py",   ".pyw", ".rb",  ".pl",   ".php", ".lua", ".r",   ".jar",
};

/// Executable extensions dropped before comparing a program's name.
const executable_extensions = [_][]const u8{ ".exe", ".com" };

/// Whether `command` may run code it does not itself show: any of its
/// programs is on the list or is a script, it substitutes another command's
/// output, or it cannot be read word by word.
pub fn runsCode(command: []const u8) bool {
    // Command substitution and process substitution run commands of their
    // own, in any position.
    if (std.mem.indexOf(u8, command, "$(") != null or
        std.mem.indexOfScalar(u8, command, '`') != null or
        std.mem.indexOf(u8, command, "<(") != null or
        std.mem.indexOf(u8, command, ">(") != null)
        return true;
    var words = Words{ .text = command };
    var at_program = true;
    while (true) {
        const word = words.next() catch return true;
        switch (word) {
            .end => return false,
            .separator => at_program = true,
            .word => |value| {
                if (!at_program) continue;
                // `NAME=value` before a program sets its environment.
                if (assignment(value)) continue;
                if (codeProgram(value)) return true;
                at_program = false;
            },
        }
    }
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
    var program = std.ascii.lowerString(&lowered, name);
    for (executable_extensions) |extension| {
        if (std.mem.endsWith(u8, program, extension)) program = program[0 .. program.len - extension.len];
    }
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

test "the program table is lower case, without duplicates, and every entry is recognised" {
    for (programs, 0..) |program, index| {
        for (program) |byte| try std.testing.expect(!std.ascii.isUpper(byte));
        for (programs[index + 1 ..]) |other| try std.testing.expect(!std.mem.eql(u8, program, other));
        try std.testing.expect(codeProgram(program));
    }
}
