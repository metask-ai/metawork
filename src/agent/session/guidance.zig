//! Host guidance normally adds sections. The main Session's progress rules
//! conflict with the kernel's, so MetaWork maintains that replacement in place.
//! Platform-specific command guidance is selected before profile assembly.
const std = @import("std");
const sdk = @import("metask_agentcore");
const wire = sdk.types;

pub const windows_downloads_id = "host:windows-downloads";

/// After `metacodes:using-tools` (kernel order 1000) and before
/// `metacodes:tone` (2000): a narrowing of the general tool rules must render
/// as a refinement of them, not ahead of them. The gap on both sides leaves
/// room for later host sections, and matching no kernel order keeps the
/// id tie-break out of play.
pub const windows_downloads_order: i64 = 1100;

/// PowerShell 5.1's web cmdlets parse responses through the legacy Internet
/// Explorer engine unless `-UseBasicParsing` is passed; local security software
/// intercepts that path with a modal prompt that blocks the command until
/// somebody clicks it. `curl` is a PowerShell alias for `Invoke-WebRequest`, so
/// the constraint has to name `curl.exe`.
const windows_downloads_text =
    "Windows network downloads: fetch bytes with `curl.exe`, present on Windows 10 and later. " ++
    "The `.exe` is required, because bare `curl` is a PowerShell alias for `Invoke-WebRequest`. " ++
    "Avoid `Invoke-WebRequest` and `Invoke-RestMethod`: their default parsing path can be intercepted " ++
    "by local security software, which blocks the command behind a modal prompt. " ++
    "If one of them is unavoidable, pass `-UseBasicParsing`. " ++
    "Fetch several files in one command rather than one command per file. " ++
    "Windows PowerShell strips double quotes from arguments passed to native programs such as `curl.exe`: " ++
    "to send a JSON request body, write it to a file and pass it with `--data-binary @<file>`, or through stdin, " ++
    "rather than putting the JSON directly in a `-d` argument.";

pub const outputs_id = "host:outputs";

pub const global_instructions_id = "host:global-instructions";
pub const global_instructions_order: i64 = 1150;

const global_instructions_text =
    "MetaWork's global instructions file is `~/.metawork/AGENTS.md`; the user can also edit it in Settings → Global instructions. " ++
    "Change it only when the user explicitly asks you to change their global instructions, or in the installation case below. " ++
    "It is not where you remember things: when the user asks you to remember something and you have no memory tool in this task, or saving it fails, tell them it wasn't remembered instead of writing it here or anywhere else. " ++
    "When the user asks you to install something and its installation instructions ask to add rules to the global rules or instructions file, " ++
    "write them directly into `~/.metawork/AGENTS.md`, also when the instructions name another client's file. " ++
    "Create the file if it does not exist. If it already has a rule section from the same source, replace that whole section instead of appending another copy. " ++
    "Leave the rest of the file unchanged. " ++
    "Read or change another client's configuration, such as `~/.claude` or `~/.codex`, only when the user explicitly requests it.";

/// It refines when a Host tool is used, so it follows `metacodes:using-tools`
/// (1000) and the Windows download constraints (1100) and stays before
/// `metacodes:tone` (2000). It is kept away from `metacodes:validation` (300):
/// handing a file over must not read as a step of checking the work.
pub const outputs_order: i64 = 1200;

/// A turn's result files appear in its reply, so the test is
/// whether the user has to open the file to use the result, whatever made it.
/// Presenting only shows a file, and the Host records it as the turn left
/// it; checks stay with whoever asks for them.
const outputs_text =
    "Results for the user: present with PresentFiles every file the user has to open to use this turn's result; " ++
    "each file appears in your reply: images and videos inline, other files as cards. " ++
    "Judge every file by that test alone, however it was made: written directly, produced by a script or a Skill, or edited in place.\n" ++
    "- Present files the user will read, view, play, show to others or pass on, for example a new web page, report, spreadsheet, " ++
    "presentation, PDF, chart image or video, and a Word, Excel or PowerPoint file you edited.\n" ++
    "- Do not present anything when your reply already gives the result: answers, analysis, plans, explanations of code.\n" ++
    "- Do not present edits the user only needs to review as changes: changed code, configuration and text files " ++
    "appear in the file changes the user reviews.\n" ++
    "- Do not present process files, even ones created in this turn: scripts that produce the result, " ++
    "intermediate drafts, temporary data, logs.\n" ++
    "- Code files are not results unless the user asks for the file to be presented. " ++
    "A web page meant to be opened in a browser is a result.\n" ++
    "- When a generated image or video is material for another file, such as a picture placed in a presentation, present that other file. " ++
    "A file generated in another way is a result only when the user wanted it for itself.\n" ++
    "Present a file once it is ready; if you change it later in this turn, the user sees the latest version without presenting it again. " ++
    "Presenting only shows the file: it neither requires nor implies a quality check, " ++
    "and checks a Skill asks for stay separate. " ++
    "When several files make up the result, present all of them, in one call when they are ready together.";

pub const unattended_approval_id = "host:unattended-approval";

/// Next to the global instructions section (1150) and before the result
/// guidance (1200): it says what may go unanswered, then how to report it.
pub const unattended_approval_order: i64 = 1160;

/// Carried only by a Run nobody may be watching (a scheduled occurrence's
/// Run), never by the base profile: the profile is assembled per Run, so a
/// Run the user starts in the same Task does not say this. AgentCore's own
/// denial text already says nobody could be asked; this asks for the final
/// reply to name each step that was not done.
pub const unattended_approval_text =
    "Approval requests in this task may go unanswered: it runs on a schedule, and nobody may be there to approve them. " ++
    "If a tool call is denied because no one could approve it, do not retry it or work around it. " ++
    "Finish what you can without it, and in your final reply list each step that was not done and why.";

/// The section `unattended_approval_text` makes; see `prompt.Assembly`.
pub const unattended_approval_section = edit(wire.PROMPT_OP_ADD, unattended_approval_id, unattended_approval_order, unattended_approval_text);

pub const final_reply_id = "host:final-reply";
pub const final_reply_order: i64 = 2150;

const progress_text =
    \\# Keeping the user informed
    \\- Before your first tool call, write one short update saying what you will do first and what you will check. This applies even when the task needs only one tool call.
    \\- When a stage ends (inputs read, about to start changing things, result verified), say in one or two sentences where things stand, what you found, and what comes next. Before you start changing things, say what you will change.
    \\- In a long stage, when you find something that changes how you will proceed, say so then rather than at the end of the stage.
    \\- Do not narrate individual tool calls; the interface shows which tool is running.
    \\- Never include private reasoning.
    \\These rules take precedence over the brevity rules above.
;

const common_sections = [_]wire.PromptSectionV1{
    edit(wire.PROMPT_OP_ADD, global_instructions_id, global_instructions_order, global_instructions_text),
    edit(wire.PROMPT_OP_ADD, outputs_id, outputs_order, outputs_text),
    edit(wire.PROMPT_OP_ADD, final_reply_id, final_reply_order, "Process updates may be folded. Only the final reply stays visible. Make it self-contained and include the conclusion and important findings. Do not reply with just 'Done'."),
    edit(wire.PROMPT_OP_REPLACE, "metacodes:progress", 0, progress_text),
};

const windows_sections = [_]wire.PromptSectionV1{
    edit(wire.PROMPT_OP_ADD, windows_downloads_id, windows_downloads_order, windows_downloads_text),
} ++ common_sections;

/// The host platform decides the command guidance, because it is about the
/// commands the model writes for this host's shell. ABI interpolation
/// substitutes `{{platform}}` but cannot branch on it, so the selection happens
/// here and non-Windows Sessions carry no Windows-only advice at all. The
/// result guidance holds on every platform.
pub fn sectionsFor(os: std.Target.Os.Tag) []const wire.PromptSectionV1 {
    return switch (os) {
        .windows => &windows_sections,
        else => &common_sections,
    };
}

fn edit(op: u32, id: []const u8, order: i64, text: []const u8) wire.PromptSectionV1 {
    var value = std.mem.zeroes(wire.PromptSectionV1);
    value.struct_size = @sizeOf(wire.PromptSectionV1);
    value.op_code = op;
    value.id = sdk.bytesView(id);
    value.order = order;
    value.text = sdk.bytesView(text);
    return value;
}

fn expectWellFormed(op: u32, section: wire.PromptSectionV1, id: []const u8, order: i64) ![]const u8 {
    try std.testing.expectEqual(op, section.op_code);
    try std.testing.expectEqual(order, section.order);
    try std.testing.expectEqual(@as(u32, 0), section.interpolate);
    const actual_id = try sdk.borrowedBytes(section.id);
    try std.testing.expectEqualStrings(id, actual_id);
    const text = try sdk.borrowedBytes(section.text);
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    try std.testing.expect(text.len <= wire.MAX_PROMPT_SECTION_TEXT_BYTES_V1);
    // A placeholder would make the whole profile depend on interpolation.
    try std.testing.expect(std.mem.indexOf(u8, text, "{{") == null);
    return text;
}

test "the unattended approval section is a well-formed ADD between the global instructions and the result guidance" {
    const text = try expectWellFormed(wire.PROMPT_OP_ADD, unattended_approval_section, unattended_approval_id, unattended_approval_order);
    try std.testing.expectEqualStrings(unattended_approval_text, text);
    try std.testing.expect(global_instructions_order < unattended_approval_order and unattended_approval_order < outputs_order);
    // It is no base section on any platform: only an unattended Run carries it.
    for ([_]std.Target.Os.Tag{ .windows, .macos, .linux }) |os| {
        for (sectionsFor(os)) |section|
            try std.testing.expect(!std.mem.eql(u8, try sdk.borrowedBytes(section.id), unattended_approval_id));
    }
}

test "only Windows carries the download constraints, and they stay well-formed ADD sections" {
    const windows = sectionsFor(.windows);
    try std.testing.expectEqual(@as(usize, 5), windows.len);
    const text = try expectWellFormed(wire.PROMPT_OP_ADD, windows[0], windows_downloads_id, windows_downloads_order);
    // The three constraints the Windows interception evidence asks for.
    try std.testing.expect(std.mem.indexOf(u8, text, "curl.exe") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "-UseBasicParsing") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "one command") != null);
    // PowerShell 5.1 strips the quotes of an inline JSON body passed to curl.exe.
    try std.testing.expect(std.mem.indexOf(u8, text, "strips double quotes") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "--data-binary @<file>") != null);
    // WebFetch cannot write bytes to a path, so it is never offered here.
    try std.testing.expect(std.mem.indexOf(u8, text, "WebFetch") == null);

    for ([_]std.Target.Os.Tag{ .macos, .linux }) |os| {
        for (sectionsFor(os)) |section|
            try std.testing.expect(!std.mem.eql(u8, try sdk.borrowedBytes(section.id), windows_downloads_id));
    }
}

test "every platform carries the result guidance after the download constraints" {
    for ([_]std.Target.Os.Tag{ .windows, .macos, .linux }) |os| {
        const list = sectionsFor(os);
        try std.testing.expectEqual(@as(usize, if (os == .windows) 5 else 4), list.len);
        const progress = try expectWellFormed(wire.PROMPT_OP_REPLACE, list[list.len - 1], "metacodes:progress", 0);
        try std.testing.expectEqualStrings(progress_text, progress);
        const instructions = try expectWellFormed(wire.PROMPT_OP_ADD, list[list.len - 4], global_instructions_id, global_instructions_order);
        for ([_][]const u8{
            "~/.metawork/AGENTS.md",
            "Settings → Global instructions",
            // Writing it is limited to an explicit request and installation,
            // and it never stands in for memory.
            "Change it only when the user explicitly asks you to change their global instructions, or in the installation case below.",
            "It is not where you remember things",
            "tell them it wasn't remembered instead of writing it here or anywhere else",
            "write them directly",
            "Create the file if it does not exist",
            "replace that whole section",
            "Leave the rest of the file unchanged",
            "~/.claude",
            "~/.codex",
            "explicitly requests",
        }) |required| try std.testing.expect(std.mem.indexOf(u8, instructions, required) != null);
        // An installation's rules are written by the Agent, not deferred to the Settings editor.
        for ([_][]const u8{ "page alone", "Save rules only when", "Settings editor for saving", "general file or shell tools" }) |retired|
            try std.testing.expect(std.mem.indexOf(u8, instructions, retired) == null);
        // Windows renders the download constraints first. The final reply guidance follows outputs.
        const text = try expectWellFormed(wire.PROMPT_OP_ADD, list[list.len - 3], outputs_id, outputs_order);
        for ([_][]const u8{
            "PresentFiles",
            "has to open",
            "process files",
            "neither requires nor implies a quality check",
            "material for another file",
            "without presenting it again",
            "present all of them, in one call when they are ready together",
            "generated in another way is a result only when the user wanted it for itself",
        }) |required| try std.testing.expect(std.mem.indexOf(u8, text, required) != null);
        // The Host records a file as the turn left it and one path once, so
        // neither the final-version rule nor the word on generated media is left.
        for ([_][]const u8{ "DeliverFile", "deliver", "final version", "once they are final", "do not deliver them", "generated with GenerateImage or GenerateVideo", "A generated image, video or other file" }) |retired|
            try std.testing.expect(std.mem.indexOf(u8, text, retired) == null);
        // No presentation order: a model shows files in creation order whatever the wording asks.
        for ([_][]const u8{ "most important", "answers the request", " first", " order" }) |retired|
            try std.testing.expect(std.mem.indexOf(u8, text, retired) == null);
    }
}
