//! Product Models value contract.
//!
//! This leaf owns the protocol axis, frozen execution configuration, and
//! user-managed custom-provider values. It has no runtime, Account, Agent,
//! Application, Bridge, or persistence dependency.

const std = @import("std");

pub const Limits = struct {
    pub const instance_id_bytes: usize = 128;
    pub const provider_id_bytes: usize = @tagName(Source.custom_provider).len + 1 + instance_id_bytes;
    pub const display_name_bytes: usize = 256;
    pub const model_id_bytes: usize = 256;
    pub const model_display_name_bytes: usize = 256;
    pub const base_url_bytes: usize = 2048;
    pub const credential_bytes: usize = 4096;
    pub const principal_ref_bytes: usize = 256;
    pub const safe_diagnostic_bytes: usize = 512;
    pub const model_entries: usize = 512;
    pub const custom_provider_entries: usize = 8;
    pub const custom_provider_model_entries: usize = 16;
};

pub const metask_source_id = "metask";
pub const metask_anthropic_messages_url =
    "https://www.metask-ai.com/v1/messages";
pub const metask_default_vision_model = "DeepSeek-V4.1-Flash-1017";
pub const metask_default_image_model = "qwen-image-3.0-pro";
pub const metask_images_generations_url =
    "https://www.metask-ai.com/v1/images/generations";
pub const metask_default_video_model = "seedance-2.0-fast";
pub const metask_videos_url = "https://www.metask-ai.com/v1/videos";
pub const metask_default_audio_model = "seed-audio-1.5";
pub const metask_audio_generations_url =
    "https://www.metask-ai.com/v1/audio/generations";
pub const MediaKind = enum { image, video, audio };

pub fn metaskEndpoint(protocol: Protocol) ?[]const u8 {
    return switch (protocol) {
        .anthropic_messages => metask_anthropic_messages_url,
        .openai_responses => "https://www.metask-ai.com/v1/responses",
        .openai_chat_completions => "https://www.metask-ai.com/v1/chat/completions",
        .gemini_native => null,
    };
}

pub const ModelRef = struct {
    source_id: []const u8,
    model_id: []const u8,

    pub fn valid(self: ModelRef) bool {
        return self.source_id.len != 0 and self.source_id.len <= Limits.provider_id_bytes and
            self.model_id.len != 0 and self.model_id.len <= Limits.model_id_bytes and
            std.unicode.utf8ValidateSlice(self.source_id) and std.unicode.utf8ValidateSlice(self.model_id);
    }

    pub fn eql(self: ModelRef, other: ModelRef) bool {
        return std.mem.eql(u8, self.source_id, other.source_id) and std.mem.eql(u8, self.model_id, other.model_id);
    }
};

pub const Source = enum {
    metask,
    custom_provider,
};

/// Exact request/response wire dialect. This is not a vendor category.
pub const Protocol = enum {
    openai_responses,
    anthropic_messages,
    openai_chat_completions,
    gemini_native,
};

/// The route a binding was made on: the source identity and the wire
/// dialect. Models answers whether a model still serves it.
pub const Route = struct {
    source_generation: u64,
    protocol: Protocol,
};

/// A model as a binding names it, for Models to answer about.
pub const BoundModel = struct {
    target: ModelRef,
    route: Route,
};

/// Stable identity for a MetaWork-maintained official Provider recipe. This
/// selects configuration policy only; Agent execution still consumes the
/// explicit Protocol and endpoint stored on the resulting Provider.
pub const BuiltinProviderId = enum {
    deepseek,
    kimi,
    minimax,
    glm,
    hunyuan,
};

pub const BuiltinProviderPresetView = struct {
    id: BuiltinProviderId,
    display_name: []const u8,
    protocol: Protocol,
    default_base_url: []const u8,
    api_key_url: []const u8,
    documentation_url: []const u8,
    model_ids: []const []const u8,
};

pub const CatalogState = enum {
    needs_authentication,
    loading,
    ready,
    failed,
    unavailable,
};

/// Whether models.json can be trusted. Damage never shows here: a damaged
/// file is set aside and the store is ready, empty.
pub const PersistenceHealth = enum {
    ready,
    /// It could not be read at start and was left as it was.
    read_failed,
    /// Whether the last write landed is not known.
    outcome_unknown,
    unavailable,
};

pub const ModelsOperation = enum {
    idle,
    refreshing_catalog,
};

pub const ModelsError = enum {
    none,
    authorization_unavailable,
    persistence_unavailable,
    catalog_unavailable,
    /// Metask refused the account itself: not the credential, and not soon
    /// over. The Metask website says why.
    account_suspended,
    catalog_invalid,
    catalog_too_large,
    no_models,
    operation_in_progress,
    local_resource_exhausted,
};

/// Provider declarations, not MetaWork feature gates. null means unknown.
pub const ModelCapabilities = struct {
    text_input: ?bool = null,
    audio_input: ?bool = null,
    video_input: ?bool = null,
    output: struct {
        text: ?bool = null,
        image: ?bool = null,
        audio: ?bool = null,
        video: ?bool = null,
        embedding: ?bool = null,
    } = .{},
    image_input: ?bool = null,
    pdf_input: ?bool = null,
    batch: ?bool = null,
    citations: ?bool = null,
    code_execution: ?bool = null,
    structured_outputs: ?bool = null,
    can_disable_reasoning: ?bool = null,
    thinking: struct {
        supported: ?bool = null,
        adaptive: ?bool = null,
        enabled: ?bool = null,
    } = .{},
    effort: struct {
        supported: ?bool = null,
        low: ?bool = null,
        medium: ?bool = null,
        high: ?bool = null,
        max: ?bool = null,
    } = .{},
    context_management: struct {
        supported: ?bool = null,
        clear_thinking_20251015: ?bool = null,
        clear_tool_uses_20250919: ?bool = null,
        compact_20260112: ?bool = null,
    } = .{},
};

pub const ModelMetadata = struct {
    max_input_tokens: ?u64 = null,
    max_output_tokens: ?u64 = null,
    capabilities: ModelCapabilities = .{},
};

/// A reasoning effort the person may choose for a model, weakest first.
/// AgentCore also takes `none`; MetaWork never offers turning reasoning off.
pub const ReasoningEffort = enum { minimal, low, medium, high, xhigh, max };

/// The efforts a Metask dialogue model offers, in the catalog's order, as
/// `capabilities.reasoning` declares them. A model offers a choice only with
/// two distinct efforts or more; otherwise `len` is 0 and nothing is offered.
pub const ReasoningEffortChoices = struct {
    pub const capacity = std.enums.values(ReasoningEffort).len;

    /// Nearest `medium` first; of two as near, the stronger first.
    const nearest_medium = [capacity]ReasoningEffort{ .medium, .high, .low, .xhigh, .minimal, .max };

    /// Unused places stay filled, so two equal declarations compare equal.
    efforts: [capacity]ReasoningEffort = @splat(.minimal),
    len: u8 = 0,
    /// The model's own default, kept only when it is one of `efforts`.
    default_effort: ?ReasoningEffort = null,

    /// `none`, efforts this version does not know and repeats are left out.
    pub fn fromDeclaration(supported: ?bool, efforts: []const []const u8, default_effort: ?[]const u8) ReasoningEffortChoices {
        if (supported != true) return .{};
        var result: ReasoningEffortChoices = .{};
        for (efforts) |name| {
            const effort = std.meta.stringToEnum(ReasoningEffort, name) orelse continue;
            if (result.offers(effort)) continue;
            result.efforts[result.len] = effort;
            result.len += 1;
        }
        if (result.len < 2) return .{};
        if (default_effort) |name| if (std.meta.stringToEnum(ReasoningEffort, name)) |effort| {
            if (result.offers(effort)) result.default_effort = effort;
        };
        return result;
    }

    pub fn slice(self: *const ReasoningEffortChoices) []const ReasoningEffort {
        return self.efforts[0..self.len];
    }

    /// The least of `efforts`, whatever order they are declared in; null when
    /// nothing is offered.
    pub fn lowest(self: *const ReasoningEffortChoices) ?ReasoningEffort {
        var least: ?ReasoningEffort = null;
        for (self.slice()) |effort| if (least == null or @intFromEnum(effort) < @intFromEnum(least.?)) {
            least = effort;
        };
        return least;
    }

    pub fn offers(self: *const ReasoningEffortChoices, effort: ReasoningEffort) bool {
        return std.mem.indexOfScalar(ReasoningEffort, self.slice(), effort) != null;
    }

    /// The effort the menu shows selected and a Run asks AgentCore for, one
    /// answer for both: the effort a person chose while it is offered, else
    /// the model's default, else the offered effort nearest `medium`, the
    /// stronger of two as near. Null only when nothing is offered.
    pub fn selected(self: *const ReasoningEffortChoices, chosen: ?ReasoningEffort) ?ReasoningEffort {
        if (chosen) |effort| if (self.offers(effort)) return effort;
        if (self.default_effort) |effort| return effort;
        for (nearest_medium) |effort| if (self.offers(effort)) return effort;
        return null;
    }
};

/// What a Task or a plan keeps of the effort for its own model: the one a
/// person chose, or that nobody chose any. What the rules select by
/// themselves is never kept, so it follows the catalog. The names are the
/// stored ones.
pub const KeptReasoningEffort = enum {
    unset,
    minimal,
    low,
    medium,
    high,
    xhigh,
    max,

    pub fn of(chosen_effort: ?ReasoningEffort) KeptReasoningEffort {
        return switch (chosen_effort orelse return .unset) {
            inline else => |effort| @field(KeptReasoningEffort, @tagName(effort)),
        };
    }

    pub fn chosen(self: KeptReasoningEffort) ?ReasoningEffort {
        return switch (self) {
            .unset => null,
            inline else => |kept| @field(ReasoningEffort, @tagName(kept)),
        };
    }
};

/// The effort last chosen for one Metask model: what a new Task on it, a Task
/// switched to it and a new plan on it start with.
pub const RememberedReasoningEffort = struct {
    model_id: []const u8,
    effort: ReasoningEffort,
};

pub fn rememberedReasoningEffort(entries: []const RememberedReasoningEffort, model_id: []const u8) ?ReasoningEffort {
    for (entries) |entry| if (std.mem.eql(u8, entry.model_id, model_id)) return entry.effort;
    return null;
}

/// A model's effort choice as the menu shows it. `efforts` is borrowed like
/// the rest of the view.
pub const ReasoningEffortView = struct {
    efforts: []const ReasoningEffort,
    selected: ReasoningEffort,
};

/// How setting a model's effort ended: it is not offered now, or it was
/// offered and could not be saved.
/// `read_failed`: the efforts saved before could not be read at start, so
/// nothing is written over them.
pub const ReasoningEffortResult = enum { accepted, unavailable, read_failed, persistence_failed };

test "the lowest effort is the least offered, in whatever order, and none is without a choice" {
    for ([_]struct { efforts: []const []const u8, lowest: ?ReasoningEffort }{
        .{ .efforts = &.{ "max", "low", "high" }, .lowest = .low },
        .{ .efforts = &.{ "medium", "minimal" }, .lowest = .minimal },
        .{ .efforts = &.{ "none", "high", "max" }, .lowest = .high },
        .{ .efforts = &.{"low"}, .lowest = null },
        .{ .efforts = &.{}, .lowest = null },
    }) |case| {
        const choices = ReasoningEffortChoices.fromDeclaration(true, case.efforts, "max");
        try std.testing.expectEqual(case.lowest, choices.lowest());
    }
}

test "a model offers only its declared efforts, in order, with two distinct ones at least" {
    const Case = struct { supported: ?bool, efforts: []const []const u8, default_effort: ?[]const u8, offered: []const ReasoningEffort, default: ?ReasoningEffort };
    const cases = [_]Case{
        // 12-10 catalog: Hy4 flash and hy4.
        .{ .supported = true, .efforts = &.{ "low", "high" }, .default_effort = "high", .offered = &.{ .low, .high }, .default = .high },
        // DeepSeek-V4.1-Flash-1017.
        .{ .supported = true, .efforts = &.{ "low", "high", "max" }, .default_effort = "high", .offered = &.{ .low, .high, .max }, .default = .high },
        // kimi-k3.1-pro, glm-5.3 and glm-5.3-flash.
        .{ .supported = true, .efforts = &.{ "low", "high", "max" }, .default_effort = "max", .offered = &.{ .low, .high, .max }, .default = .max },
        // Turning reasoning off, unknown efforts and repeats are no choices.
        .{ .supported = true, .efforts = &.{ "none", "low", "turbo", "low", "high" }, .default_effort = "none", .offered = &.{ .low, .high }, .default = null },
        // A default the model does not offer is no default.
        .{ .supported = true, .efforts = &.{ "low", "high" }, .default_effort = "medium", .offered = &.{ .low, .high }, .default = null },
        .{ .supported = true, .efforts = &.{ "low", "high" }, .default_effort = null, .offered = &.{ .low, .high }, .default = null },
        // Fewer than two distinct efforts, or no reasoning: nothing to choose.
        .{ .supported = true, .efforts = &.{ "high", "high", "none" }, .default_effort = "high", .offered = &.{}, .default = null },
        .{ .supported = true, .efforts = &.{}, .default_effort = null, .offered = &.{}, .default = null },
        .{ .supported = false, .efforts = &.{ "low", "high" }, .default_effort = "high", .offered = &.{}, .default = null },
        .{ .supported = null, .efforts = &.{ "low", "high" }, .default_effort = "high", .offered = &.{}, .default = null },
    };
    for (cases) |case| {
        const choices = ReasoningEffortChoices.fromDeclaration(case.supported, case.efforts, case.default_effort);
        try std.testing.expectEqualSlices(ReasoningEffort, case.offered, choices.slice());
        try std.testing.expectEqual(case.default, choices.default_effort);
    }
    // Equal declarations are equal choices, whatever came before them.
    try std.testing.expect(std.meta.eql(
        ReasoningEffortChoices.fromDeclaration(true, &.{ "low", "high" }, "high"),
        ReasoningEffortChoices.fromDeclaration(true, &.{ "low", "turbo", "high" }, "high"),
    ));
}

test "what is kept of an effort is what a person chose, or that nobody did" {
    try std.testing.expectEqual(KeptReasoningEffort.unset, KeptReasoningEffort.of(null));
    try std.testing.expectEqual(@as(?ReasoningEffort, null), KeptReasoningEffort.unset.chosen());
    for (std.enums.values(ReasoningEffort)) |effort| {
        const kept: KeptReasoningEffort = .of(effort);
        try std.testing.expectEqualStrings(@tagName(effort), @tagName(kept));
        try std.testing.expectEqual(effort, kept.chosen().?);
    }
}

test "one effort is selected: the chosen one while offered, else the default, else the nearest medium" {
    const with_default = ReasoningEffortChoices.fromDeclaration(true, &.{ "low", "high", "max" }, "max");
    const without_default = ReasoningEffortChoices.fromDeclaration(true, &.{ "low", "high" }, null);
    const none: ReasoningEffortChoices = .{};
    // Turning reasoning off by default is no effort to select.
    const off_by_default = ReasoningEffortChoices.fromDeclaration(true, &.{ "low", "medium", "high" }, "none");
    const Case = struct { choices: ReasoningEffortChoices, chosen: ?ReasoningEffort, selected: ?ReasoningEffort };
    const cases = [_]Case{
        .{ .choices = with_default, .chosen = .low, .selected = .low },
        .{ .choices = with_default, .chosen = null, .selected = .max },
        // Chosen, but no longer offered: as if never chosen.
        .{ .choices = with_default, .chosen = .medium, .selected = .max },
        .{ .choices = without_default, .chosen = null, .selected = .high },
        .{ .choices = without_default, .chosen = .max, .selected = .high },
        .{ .choices = without_default, .chosen = .low, .selected = .low },
        .{ .choices = off_by_default, .chosen = null, .selected = .medium },
        .{ .choices = none, .chosen = .high, .selected = null },
    };
    for (cases) |case| try std.testing.expectEqual(case.selected, case.choices.selected(case.chosen));
    const remembered = [_]RememberedReasoningEffort{ .{ .model_id = "kimi", .effort = .max }, .{ .model_id = "hy4", .effort = .low } };
    try std.testing.expectEqual(@as(?ReasoningEffort, .low), rememberedReasoningEffort(&remembered, "hy4"));
    try std.testing.expectEqual(@as(?ReasoningEffort, null), rememberedReasoningEffort(&remembered, "glm"));
}

test "without a choice or a default, any two efforts or more select the nearest medium, the stronger of two as near" {
    const Distance = struct {
        fn of(effort: ReasoningEffort) u8 {
            const place: i8 = @intFromEnum(effort);
            return @abs(place - @as(i8, @intFromEnum(ReasoningEffort.medium)));
        }
    };
    const all = std.enums.values(ReasoningEffort);
    var combinations: usize = 0;
    for (0..@as(usize, 1) << all.len) |mask| {
        if (@popCount(mask) < 2) continue;
        combinations += 1;
        // The declared order does not matter: weakest first, then strongest first.
        for ([_]bool{ false, true }) |reversed| {
            var names: [all.len][]const u8 = undefined;
            var count: usize = 0;
            for (0..all.len) |place| {
                const index = if (reversed) all.len - 1 - place else place;
                if (mask >> @intCast(index) & 1 == 0) continue;
                names[count] = @tagName(all[index]);
                count += 1;
            }
            const choices = ReasoningEffortChoices.fromDeclaration(true, names[0..count], null);
            try std.testing.expectEqual(count, choices.len);
            const chosen = choices.selected(null).?;
            try std.testing.expect(choices.offers(chosen));
            for (choices.slice()) |other| if (other != chosen) {
                try std.testing.expect(Distance.of(chosen) <= Distance.of(other));
                if (Distance.of(chosen) == Distance.of(other)) try std.testing.expect(@intFromEnum(chosen) > @intFromEnum(other));
            };
        }
    }
    try std.testing.expectEqual(@as(usize, 57), combinations);
}

/// A Metask model the account's VIP level is too low for, as the catalog
/// says. The interface offers no choice of it and nothing picks it by itself;
/// a Task already on it still sends, and the gateway decides.
pub const VipLock = struct {
    /// The highest level taken for one: two digits, far above any Metask has.
    pub const max_level: u8 = 99;

    /// The level that opens the model; null when the catalog names none.
    min_level: ?u8 = null,
};

pub const ModelMetadataProvenance = enum {
    unknown,
    user_declared,
    provider_declared,
    runtime_verified,
};

pub const ModelView = struct {
    id: []const u8,
    display_name: []const u8,
    metadata: ModelMetadata = .{},
    metadata_provenance: ModelMetadataProvenance = .provider_declared,
    /// Null when the model offers no effort to choose.
    reasoning_effort: ?ReasoningEffortView = null,
    /// Null when the account may use the model.
    vip_lock: ?VipLock = null,
};

pub const ProviderView = struct {
    id: []const u8,
    display_name: []const u8,
    recommended: bool,
    catalog_state: CatalogState,
    principal_ref: []const u8 = "",
    models: []const ModelView = &.{},
    catalog_generation: u64 = 0,
    source_generation: u64 = 0,
    error_code: ModelsError = .none,
    safe_diagnostic: []const u8 = "",
};

pub const ModelsView = struct {
    availability: CatalogState,
    persistence_health: PersistenceHealth,
    providers: []const ProviderView = &.{},
    default_selection: ?ModelRef = null,
    default_selection_display_name: ?[]const u8 = null,
    selection_revision: u64 = 0,
    operation: ModelsOperation = .idle,
    error_code: ModelsError = .none,
    builtin_provider_presets: []const BuiltinProviderPresetView = &.{},
    custom_providers: []const CustomProviderView = &.{},
};

/// What following the account changed: whether anything published did, and
/// whether the catalog request underway belonged to another account and is
/// no longer wanted.
pub const MetaskFollow = struct {
    changed: bool,
    dropped: bool,
};

/// Who asks for a Metask catalog request: its time came, or the person.
pub const CatalogRequestKind = enum { due, user };

/// The credential a catalog request would use, as the Application found it.
pub const CatalogCredential = union(enum) {
    ready: struct { principal_ref: []const u8, generation: u64 },
    /// None may be used now.
    unavailable,
    /// There was no memory to take it.
    exhausted,
};

pub const CatalogRequestStart = struct {
    outcome: union(enum) {
        started: u64,
        /// Not due yet; nothing was asked.
        skipped,
        rejected: ModelsError,
    },
    changed: bool,
};

/// How one catalog request failed, by Models' own classification.
pub const CatalogError = error{
    /// 401: the token was refused. Account decides what that means; the
    /// catalog is only tried again.
    Unauthorized,
    /// 403: the account may not use this, whatever its token.
    Forbidden,
    RateLimited,
    ServiceUnavailable,
    Cancelled,
    DeadlineExceeded,
    ProtocolInvalid,
    CatalogTooLarge,
    CatalogFieldTooLarge,
    ModelNotFound,
    SourceCandidateInvalid,
    OutOfMemory,
};

pub const CatalogHttp = @import("metask_transport").Observation;

pub const CatalogFailure = struct {
    cause: ?CatalogError = null,
    http: CatalogHttp = .{},
    code: ModelsError,
    /// Worth a second try a moment later.
    retryable: bool,
};

/// What the model menu asks the gateway of the Metask models each time it
/// opens, each by itself. The menu shows it as advice: nothing is chosen,
/// refused, charged or sent by it, and it is kept in no file and no snapshot.
pub const MenuFact = enum {
    load,
    ratio,

    /// What an answer says of one model.
    pub fn Model(comptime self: MenuFact) type {
        return switch (self) {
            .load => ModelLoad,
            .ratio => ModelRatio,
        };
    }
};

/// How busy the gateway says one Metask model is now.
pub const ModelLoadLevel = enum { normal, busy, congested, recovering, unavailable };

pub const ModelLoad = struct {
    model_id: []const u8,
    level: ModelLoadLevel,
};

/// How fast one Metask model uses up quota at this hour, a finite positive
/// number. It is shown, never calculated with.
pub const ModelRatio = struct {
    model_id: []const u8,
    ratio: f64,
};

/// Where one read of a menu fact is answered, on the main thread. The models
/// are lent for the call; null when the fact could not be learned.
pub fn MenuSink(comptime fact: MenuFact) type {
    return struct {
        context: *anyopaque,
        answer_fn: *const fn (*anyopaque, ?[]const fact.Model()) void,

        pub fn answer(self: @This(), models: ?[]const fact.Model()) void {
            self.answer_fn(self.context, models);
        }
    };
}

/// Whether the Metask source can resolve now, for the account it follows.
pub const MetaskCatalogAvailability = enum { ready, loading, failed, absent };

/// What a route states about one model's execution. Null is no statement.
/// An explicit false image input remains an authoritative declaration.
pub const ModelFacts = struct {
    can_disable_reasoning: bool = false,
    /// The least of the efforts the model offers to choose; null when it
    /// offers none. The metadata does not hold it.
    lowest_effort: ?ReasoningEffort = null,
    image_input: ?bool = null,
    /// The model's full context window, as Anthropic's `/v1/models` reports it.
    max_input_tokens: ?u64 = null,
    max_output_tokens: ?u64 = null,

    pub fn fromMetadata(metadata: ModelMetadata) ModelFacts {
        return .{
            .image_input = metadata.capabilities.image_input,
            .can_disable_reasoning = metadata.capabilities.can_disable_reasoning == true,
            .max_input_tokens = metadata.max_input_tokens,
            .max_output_tokens = metadata.max_output_tokens,
        };
    }

    /// A dialogue binding carries image input and token limits to AgentCore.
    pub fn known(self: ModelFacts) bool {
        return self.image_input != null or self.max_input_tokens != null or self.max_output_tokens != null;
    }
};

/// Route-scoped declarations frozen with an execution binding. A model is
/// listed when any of its facts is known; unknown models are omitted.
pub const ModelDeclaration = struct {
    model: []const u8,
    facts: ModelFacts,
};

pub const max_model_declarations: usize = 256;

/// What a route states about one model; no facts when it says nothing.
pub fn declaredFacts(entries: []const ModelDeclaration, model: []const u8) ModelFacts {
    for (entries) |entry| if (std.mem.eql(u8, entry.model, model)) return entry.facts;
    return .{};
}

pub const OwnedModelDeclarations = struct {
    allocator: ?std.mem.Allocator = null,
    entries: []const ModelDeclaration = &.{},

    pub fn copy(allocator: std.mem.Allocator, entries: []const ModelDeclaration) std.mem.Allocator.Error!OwnedModelDeclarations {
        if (entries.len == 0) return .{};
        const owned = try allocator.alloc(ModelDeclaration, entries.len);
        var copied: usize = 0;
        errdefer {
            for (owned[0..copied]) |entry| allocator.free(entry.model);
            allocator.free(owned);
        }
        for (entries, 0..) |entry, index| {
            owned[index] = .{ .model = try allocator.dupe(u8, entry.model), .facts = entry.facts };
            copied += 1;
        }
        return .{ .allocator = allocator, .entries = owned };
    }

    pub fn take(self: *OwnedModelDeclarations) OwnedModelDeclarations {
        const result = self.*;
        self.* = .{};
        return result;
    }

    pub fn deinit(self: *OwnedModelDeclarations) void {
        if (self.allocator) |allocator| {
            for (self.entries) |entry| allocator.free(entry.model);
            allocator.free(self.entries);
        }
        self.* = .{};
    }
};

pub const Target = struct {
    model_declarations: []const ModelDeclaration = &.{},
    /// Source-qualified service instance reference; never a wire adapter name.
    provider_id: []const u8,
    protocol: Protocol,
    model: []const u8,
    base_url: []const u8,

    /// What the route states about its own model's execution.
    pub fn declared(self: Target) ModelFacts {
        return declaredFacts(self.model_declarations, self.model);
    }
};

pub const ConfigInput = struct {
    target: Target,
    api_key: []const u8,
    execution_generation: u64,

    /// The key as the projection knows it; see `projectedCredential`.
    pub fn projectedKey(self: ConfigInput) []const u8 {
        return projectedCredential(self.target.provider_id, self.api_key);
    }
};

/// Credential-bearing input produced by a source owner before Product Control
/// assigns an execution generation. `source_generation` identifies the source
/// authority only; it must never be copied into `execution_generation` by
/// convention or assumed to share its numeric value.
pub const SourceCandidateInput = struct {
    target: Target,
    api_key: []const u8,
    source_generation: u64,
    /// The Account generation a Metask credential was leased at. Zero for a
    /// Custom Provider, whose credential is part of its source generation.
    credential_generation: u64 = 0,

    /// The key as the projection knows it; see `projectedCredential`.
    pub fn projectedKey(self: SourceCandidateInput) []const u8 {
        return projectedCredential(self.target.provider_id, self.api_key);
    }

    pub fn facts(self: SourceCandidateInput) TargetFacts {
        return .{
            .source_id = providerSourceId(self.target.provider_id) orelse "",
            .model_id = self.target.model,
            .protocol = self.target.protocol,
            .base_url = self.target.base_url,
            .declared = declaredFacts(self.target.model_declarations, self.target.model),
            .source_generation = self.source_generation,
        };
    }
};

/// Everything an exact model resolves to except its credential. Text is
/// borrowed until the next Models mutation.
pub const TargetFacts = struct {
    source_id: []const u8,
    model_id: []const u8,
    protocol: Protocol,
    base_url: []const u8,
    /// What the route states about this model's own execution.
    declared: ModelFacts,
    source_generation: u64,
};

const custom_provider_prefix = @tagName(Source.custom_provider) ++ ":";

/// The shortest Custom Provider key Product treats as a secret, in Unicode
/// characters. A local service that ignores the key is commonly given a
/// placeholder such as `ollama` or `EMPTY`; masking that would hide the word
/// everywhere and refuse every path, model id and MCP setting containing it.
/// Metask credentials are far longer, so the rule only ever spares
/// placeholders.
pub const min_custom_provider_secret_characters: usize = 16;

/// What Product masks and refuses on for a source's credential: the value
/// itself, or nothing for a Custom Provider placeholder. Requests still send
/// the value; only the projection ignores it.
pub fn projectedCredential(provider_id: []const u8, credential: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, provider_id, custom_provider_prefix)) return credential;
    return if (customProviderKeyIsSecret(credential)) credential else &.{};
}

/// Whether a Custom Provider key is long enough to be a secret; bytes that
/// are not UTF-8 count one character each.
pub fn customProviderKeyIsSecret(credential: []const u8) bool {
    const characters = std.unicode.utf8CountCodepoints(credential) catch credential.len;
    return characters >= min_custom_provider_secret_characters;
}

/// The source a resolved provider identity names.
pub fn providerSourceId(provider_id: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, provider_id, metask_source_id)) return metask_source_id;
    if (std.mem.startsWith(u8, provider_id, custom_provider_prefix)) return provider_id[custom_provider_prefix.len..];
    return null;
}

pub const CustomProviderState = enum {
    configuring,
    ready,
    disabled,
};

pub const CustomModelTestStatus = enum {
    untested,
    testing,
    connected,
    failed,
};

/// What a custom model's test came to, as Application reports it. The
/// person sees only whether it connected; the failure's detail is for its
/// one record.
pub const CustomModelTestResult = union(enum) {
    connected,
    failed: CustomModelTestFailure,
};

pub const CustomModelTestFailure = struct {
    reason: Reason,
    /// What the Provider answered when it refused the request.
    http_status: ?u16 = null,
    category: ?Category = null,
    /// Where a request that got no answer failed.
    transport: ?Transport = null,
    /// Why the test could not start on this computer.
    err: ?anyerror = null,

    pub const Reason = enum { invalid_input, run_failed, provider_rejected, timed_out, invalid_result, cancelled, not_started };
    pub const Category = enum { invalid_request, unauthorized, forbidden, not_found, rate_limited, provider_failure, other };
    pub const Transport = enum { dns, connect, tls, write, read, invalid_http, other };
};

pub const CustomProviderCredentialStatus = enum {
    missing,
    ready,
    invalid,
    capture_unavailable,
};

pub const CustomProviderModelView = struct {
    id: []const u8,
    display_name: []const u8 = "",
    metadata: ModelMetadata = .{},
    metadata_provenance: ModelMetadataProvenance = .unknown,
    test_status: CustomModelTestStatus = .untested,
    /// A successful probe for the current source authority exists. A later
    /// failed retry updates test_status without revoking that proof.
    ready: bool = false,
};

pub const CustomProviderView = struct {
    id: []const u8,
    builtin_provider_id: ?BuiltinProviderId = null,
    display_name: []const u8,
    protocol: Protocol,
    normalized_base_url: []const u8,
    state: CustomProviderState,
    credential_status: CustomProviderCredentialStatus,
    enabled: bool,
    models: []const CustomProviderModelView = &.{},
    provider_revision: u64,
    source_generation: u64,
    catalog_generation: u64,
};

pub const CustomProviderSpec = struct {
    builtin_provider_id: ?BuiltinProviderId = null,
    display_name: []const u8,
    protocol: Protocol,
    normalized_base_url: []const u8,
    initial_model: ?CustomModelInput = null,
};

pub const CustomProviderCredentialSlot = struct {
    id: []const u8,
};

pub const CustomProviderSelectionCommand = struct {
    source_id: []const u8,
    expected_provider_revision: u64,
};

pub const CustomModelInput = struct {
    id: []const u8,
    display_name: []const u8 = "",
    metadata: ModelMetadata = .{},
};

pub const CustomProviderCreateCommand = struct {
    provider_id: []const u8,
    spec: CustomProviderSpec,
    credential_slot: CustomProviderCredentialSlot,
};

pub const CustomProviderUpdateCommand = struct {
    selection: CustomProviderSelectionCommand,
    spec: CustomProviderSpec,
};

pub const CustomModelTestCommand = struct {
    model: ModelRef,
    expected_provider_revision: u64,
    expected_source_generation: u64,
    expected_catalog_generation: u64,
};

pub const CustomModelAddCommand = struct {
    source_id: []const u8,
    expected_provider_revision: u64,
    expected_catalog_generation: u64,
    model: CustomModelInput,
};

pub const CustomModelReplaceCommand = struct {
    selection: ModelRef,
    expected_provider_revision: u64,
    expected_catalog_generation: u64,
    replacement: CustomModelInput,
};

pub const CustomModelRemoveCommand = struct {
    selection: ModelRef,
    expected_provider_revision: u64,
    expected_catalog_generation: u64,
};

/// The shortest and the longest of each stretch of lengths a video model
/// makes, in whole seconds; a length on its own is both. Zeros follow the
/// last. All zeros: the model list does not say.
pub const VideoLengths = [32][2]u16;

/// A prepared media target. Its bearer was read through Models' Metask
/// credential port for this preparation; Models keeps no copy of it.
pub const MediaCandidateInput = struct {
    selection: ModelRef,
    endpoint: []const u8,
    bearer: []const u8,
    catalog_generation: u64,
    /// Null when the model list does not say.
    video_lengths: ?*const VideoLengths,
};

pub const MediaPreparation = union(enum) {
    ready: OwnedMediaCandidate,
    rejected: ManagementError,
};

pub const CustomProviderCommand = union(enum) {
    create: CustomProviderCreateCommand,
    update: CustomProviderUpdateCommand,
    remove: CustomProviderSelectionCommand,
    test_model: CustomModelTestCommand,
    add_custom_model: CustomModelAddCommand,
    replace_custom_model: CustomModelReplaceCommand,
    remove_custom_model: CustomModelRemoveCommand,
};

/// Product-internal Models management result. Bridge adapters may map these
/// stable failures onto the Renderer wire error vocabulary.
pub const ManagementError = enum {
    authorization_unavailable,
    catalog_unavailable,
    invalid_provider,
    provider_not_found,
    generation_mismatch,
    model_not_found,
    capacity,
    persistence_unavailable,
    capture_unavailable,
    credential_write_failed,
    operation_in_progress,
    test_unavailable,
    user_cancelled,
    local_resource_exhausted,
};

/// The source an accepted create committed, as the Models view publishes it.
/// Held by value: Models generated the identity, so the command holds none.
pub const CreatedProvider = struct {
    id_bytes: [Limits.instance_id_bytes]u8,
    id_len: u8,
    provider_revision: u64,
    source_generation: u64,
    catalog_generation: u64,

    pub fn of(view: CustomProviderView) CreatedProvider {
        std.debug.assert(view.id.len != 0 and view.id.len <= Limits.instance_id_bytes);
        var created: CreatedProvider = .{
            .id_bytes = undefined,
            .id_len = @intCast(view.id.len),
            .provider_revision = view.provider_revision,
            .source_generation = view.source_generation,
            .catalog_generation = view.catalog_generation,
        };
        @memcpy(created.id_bytes[0..view.id.len], view.id);
        return created;
    }

    pub fn id(self: *const CreatedProvider) []const u8 {
        return self.id_bytes[0..self.id_len];
    }
};

pub const CommandResult = struct {
    accepted: bool,
    error_code: ?ManagementError = null,
    /// The source whose identity an accepted command may have changed:
    /// what was bound to it is judged again. Borrowed from the command.
    authority_changed: ?[]const u8 = null,
    /// The source an accepted create committed; null for every other result.
    created: ?CreatedProvider = null,

    pub fn acceptedResult() CommandResult {
        return .{ .accepted = true };
    }

    pub fn rejected(error_code: ManagementError) CommandResult {
        return .{ .accepted = false, .error_code = error_code };
    }
};

pub const CommandSink = struct {
    context: *anyopaque,
    submit_fn: *const fn (*anyopaque, CustomProviderCommand) CommandResult,

    pub fn submit(self: CommandSink, command: CustomProviderCommand) CommandResult {
        return self.submit_fn(self.context, command);
    }
};

pub const Preparation = union(enum) {
    ready: OwnedConfig,
    rejected: ManagementError,
};

pub const ValidationError = error{
    FieldEmpty,
    FieldTooLarge,
    CollectionTooLarge,
    InvalidGeneration,
    InvalidBaseUrl,
    InvalidEncoding,
    InvalidMetadata,
    InconsistentState,
    SecretExposed,
    UnsupportedProtocol,
};

/// Heap secret bytes with one owner, zeroed when released.
pub const SecretBuffer = struct {
    allocator: std.mem.Allocator = undefined,
    bytes: []u8 = &.{},
    owned: bool = false,

    pub fn initOwned(allocator: std.mem.Allocator, bytes: []u8) SecretBuffer {
        std.debug.assert(bytes.len > 0);
        return .{ .allocator = allocator, .bytes = bytes, .owned = true };
    }

    fn take(self: *SecretBuffer) SecretBuffer {
        std.debug.assert(self.owned);
        const result = self.*;
        self.* = .{};
        return result;
    }

    pub fn view(self: *const SecretBuffer) []const u8 {
        std.debug.assert(self.owned);
        return self.bytes;
    }

    pub fn deinit(self: *SecretBuffer) void {
        if (!self.owned) return;
        secureFree(self.allocator, self.bytes);
        self.* = .{};
    }
};

/// Owns its bytes for as long as it holds any.
const OwnedBuffer = struct {
    allocator: std.mem.Allocator = undefined,
    bytes: []u8 = &.{},

    fn initOwned(allocator: std.mem.Allocator, bytes: []u8) OwnedBuffer {
        std.debug.assert(bytes.len > 0);
        return .{ .allocator = allocator, .bytes = bytes };
    }

    fn take(self: *OwnedBuffer) OwnedBuffer {
        std.debug.assert(self.bytes.len > 0);
        const result = self.*;
        self.* = .{};
        return result;
    }

    fn view(self: *const OwnedBuffer) []const u8 {
        std.debug.assert(self.bytes.len > 0);
        return self.bytes;
    }

    fn deinit(self: *OwnedBuffer) void {
        if (self.bytes.len == 0) return;
        self.allocator.free(self.bytes);
        self.* = .{};
    }
};

/// Linear image input with one Models-owned target. No dialogue protocol or
/// principal is transferred to the executor. It carries the Account
/// generation of its credential, for renewing it in place and for telling
/// Account of a 401.
pub const OwnedMediaCandidate = struct {
    kind: MediaKind,
    model: OwnedBuffer,
    secret: SecretBuffer,
    catalog_generation: u64,
    credential_generation: u64 = 0,
    /// Apart from the candidate, and only when the model list says them: every
    /// Run's record has room for a candidate of each kind.
    video_lengths: ?*const VideoLengths = null,

    pub fn copy(
        allocator: std.mem.Allocator,
        kind: MediaKind,
        model: []const u8,
        bearer: []const u8,
        catalog_generation: u64,
    ) (ValidationError || std.mem.Allocator.Error)!OwnedMediaCandidate {
        try validateRequired(model, Limits.model_id_bytes);
        for (model) |byte| if (std.ascii.isControl(byte)) return error.InvalidEncoding;
        try validateOpaqueRequired(bearer, Limits.credential_bytes);
        if (catalog_generation == 0) return error.InvalidGeneration;
        const owned_model = try allocator.dupe(u8, model);
        errdefer allocator.free(owned_model);
        const owned_bearer = try allocator.dupe(u8, bearer);
        return .{
            .kind = kind,
            .model = .initOwned(allocator, owned_model),
            .secret = .initOwned(allocator, owned_bearer),
            .catalog_generation = catalog_generation,
        };
    }

    /// Once, on a new candidate. It is still the caller's when this fails.
    pub fn keepVideoLengths(self: *OwnedMediaCandidate, lengths: VideoLengths) std.mem.Allocator.Error!void {
        std.debug.assert(self.video_lengths == null);
        if (lengths[0][0] == 0) return;
        const kept = try self.model.allocator.create(VideoLengths);
        kept.* = lengths;
        self.video_lengths = kept;
    }

    pub fn input(self: *const OwnedMediaCandidate) MediaCandidateInput {
        return .{
            .selection = .{ .source_id = metask_source_id, .model_id = self.model.view() },
            .endpoint = switch (self.kind) {
                .image => metask_images_generations_url,
                .video => metask_videos_url,
                .audio => metask_audio_generations_url,
            },
            .bearer = self.secret.view(),
            .catalog_generation = self.catalog_generation,
            .video_lengths = self.video_lengths,
        };
    }

    pub fn take(self: *OwnedMediaCandidate) OwnedMediaCandidate {
        defer self.video_lengths = null;
        return .{
            .kind = self.kind,
            .model = self.model.take(),
            .secret = self.secret.take(),
            .catalog_generation = self.catalog_generation,
            .credential_generation = self.credential_generation,
            .video_lengths = self.video_lengths,
        };
    }

    pub fn deinit(self: *OwnedMediaCandidate) void {
        if (self.video_lengths) |lengths| self.model.allocator.destroy(lengths);
        self.video_lengths = null;
        self.secret.deinit();
        self.model.deinit();
        self.catalog_generation = 0;
        self.credential_generation = 0;
    }
};

/// Linear candidate transferred from an execution source into Product
/// Control. It deliberately has no Product execution generation.
pub const OwnedSourceCandidate = struct {
    model_declarations: OwnedModelDeclarations = .{},
    provider_id: OwnedBuffer,
    protocol: Protocol,
    model: OwnedBuffer,
    base_url: OwnedBuffer,
    source_generation: u64,
    credential_generation: u64 = 0,
    secret: SecretBuffer,
    source: Source,

    pub fn initOwned(
        allocator: std.mem.Allocator,
        source: Source,
        protocol: Protocol,
        owned_model: []u8,
        owned_base_url: []u8,
        source_generation: u64,
        owned_api_key: []u8,
        instance_id: []const u8,
    ) (error{InvalidSourceCandidate} || std.mem.Allocator.Error)!OwnedSourceCandidate {
        errdefer allocator.free(owned_model);
        errdefer allocator.free(owned_base_url);
        errdefer secureFree(allocator, owned_api_key);
        const provider_id = switch (source) {
            .metask => blk: {
                if (instance_id.len != 0) return error.InvalidSourceCandidate;
                break :blk try allocator.dupe(u8, metask_source_id);
            },
            .custom_provider => blk: {
                validateRequired(instance_id, Limits.instance_id_bytes) catch
                    return error.InvalidSourceCandidate;
                break :blk try std.fmt.allocPrint(
                    allocator,
                    "{s}:{s}",
                    .{ @tagName(source), instance_id },
                );
            },
        };
        errdefer allocator.free(provider_id);
        const candidate_input: SourceCandidateInput = .{
            .target = .{
                .provider_id = provider_id,
                .protocol = protocol,
                .model = owned_model,
                .base_url = owned_base_url,
            },
            .api_key = owned_api_key,
            .source_generation = source_generation,
        };
        validateSourceCandidateStructure(candidate_input) catch
            return error.InvalidSourceCandidate;
        return .{
            .provider_id = .initOwned(allocator, provider_id),
            .protocol = protocol,
            .model = .initOwned(allocator, owned_model),
            .base_url = .initOwned(allocator, owned_base_url),
            .source_generation = source_generation,
            .secret = .initOwned(allocator, owned_api_key),
            .source = source,
        };
    }

    pub fn take(self: *OwnedSourceCandidate) OwnedSourceCandidate {
        return .{
            .model_declarations = self.model_declarations.take(),
            .provider_id = self.provider_id.take(),
            .protocol = self.protocol,
            .model = self.model.take(),
            .base_url = self.base_url.take(),
            .source_generation = self.source_generation,
            .credential_generation = self.credential_generation,
            .secret = self.secret.take(),
            .source = self.source,
        };
    }

    pub fn input(self: *const OwnedSourceCandidate) SourceCandidateInput {
        return .{
            .target = .{
                .model_declarations = self.model_declarations.entries,
                .provider_id = self.provider_id.view(),
                .protocol = self.protocol,
                .model = self.model.view(),
                .base_url = self.base_url.view(),
            },
            .api_key = self.secret.view(),
            .source_generation = self.source_generation,
            .credential_generation = self.credential_generation,
        };
    }

    /// Product Control is the only caller allowed to assign this generation.
    pub fn intoConfig(
        self: *OwnedSourceCandidate,
        execution_generation: u64,
    ) error{InvalidExecutionConfig}!OwnedConfig {
        if (execution_generation == 0) return error.InvalidExecutionConfig;
        var result: OwnedConfig = .{
            .model_declarations = self.model_declarations.take(),
            .provider_id = self.provider_id.take(),
            .protocol = self.protocol,
            .model = self.model.take(),
            .base_url = self.base_url.take(),
            .execution_generation = execution_generation,
            .secret = self.secret.take(),
            .source = self.source,
        };
        self.source_generation = 0;
        self.credential_generation = 0;
        validateConfigStructure(result.input()) catch {
            result.deinit();
            return error.InvalidExecutionConfig;
        };
        return result;
    }

    pub fn deinit(self: *OwnedSourceCandidate) void {
        self.model_declarations.deinit();
        self.provider_id.deinit();
        self.model.deinit();
        self.base_url.deinit();
        self.secret.deinit();
        self.protocol = undefined;
        self.source_generation = 0;
        self.credential_generation = 0;
        self.source = undefined;
    }
};

/// Linear resolved configuration carrying a generation assigned by its
/// receiving owner. The provider does not choose that consumer identity.
pub const OwnedConfig = struct {
    model_declarations: OwnedModelDeclarations = .{},
    provider_id: OwnedBuffer,
    protocol: Protocol,
    model: OwnedBuffer,
    base_url: OwnedBuffer,
    execution_generation: u64,
    secret: SecretBuffer,
    source: Source,

    pub fn initOwned(
        allocator: std.mem.Allocator,
        source: Source,
        protocol: Protocol,
        owned_model: []u8,
        owned_base_url: []u8,
        execution_generation: u64,
        owned_api_key: []u8,
        instance_id: []const u8,
    ) (error{InvalidExecutionConfig} || std.mem.Allocator.Error)!OwnedConfig {
        errdefer allocator.free(owned_model);
        errdefer allocator.free(owned_base_url);
        errdefer secureFree(allocator, owned_api_key);
        const provider_id = switch (source) {
            .metask => blk: {
                if (instance_id.len != 0) return error.InvalidExecutionConfig;
                break :blk try allocator.dupe(u8, metask_source_id);
            },
            .custom_provider => blk: {
                validateRequired(instance_id, Limits.instance_id_bytes) catch
                    return error.InvalidExecutionConfig;
                break :blk try std.fmt.allocPrint(
                    allocator,
                    "{s}:{s}",
                    .{ @tagName(source), instance_id },
                );
            },
        };
        errdefer allocator.free(provider_id);
        const config_input: ConfigInput = .{
            .target = .{
                .provider_id = provider_id,
                .protocol = protocol,
                .model = owned_model,
                .base_url = owned_base_url,
            },
            .api_key = owned_api_key,
            .execution_generation = execution_generation,
        };
        validateConfigStructure(config_input) catch return error.InvalidExecutionConfig;
        if (source == .custom_provider)
            validateCustomProviderExecutionConfig(config_input) catch
                return error.InvalidExecutionConfig;
        return .{
            .provider_id = .initOwned(allocator, provider_id),
            .protocol = protocol,
            .model = .initOwned(allocator, owned_model),
            .base_url = .initOwned(allocator, owned_base_url),
            .execution_generation = execution_generation,
            .secret = .initOwned(allocator, owned_api_key),
            .source = source,
        };
    }

    pub fn take(self: *OwnedConfig) OwnedConfig {
        return .{
            .model_declarations = self.model_declarations.take(),
            .provider_id = self.provider_id.take(),
            .protocol = self.protocol,
            .model = self.model.take(),
            .base_url = self.base_url.take(),
            .execution_generation = self.execution_generation,
            .secret = self.secret.take(),
            .source = self.source,
        };
    }

    pub fn input(self: *const OwnedConfig) ConfigInput {
        return .{
            .target = .{
                .model_declarations = self.model_declarations.entries,
                .provider_id = self.provider_id.view(),
                .protocol = self.protocol,
                .model = self.model.view(),
                .base_url = self.base_url.view(),
            },
            .api_key = self.secret.view(),
            .execution_generation = self.execution_generation,
        };
    }

    pub fn deinit(self: *OwnedConfig) void {
        self.model_declarations.deinit();
        self.provider_id.deinit();
        self.model.deinit();
        self.base_url.deinit();
        self.secret.deinit();
        self.protocol = undefined;
        self.execution_generation = 0;
        self.source = undefined;
    }
};

pub fn customProviderProtocolAvailable(protocol: Protocol) bool {
    return switch (protocol) {
        .openai_responses,
        .anthropic_messages,
        .openai_chat_completions,
        .gemini_native,
        => true,
    };
}

pub fn validateCustomProviderCommand(command: CustomProviderCommand) ValidationError!void {
    switch (command) {
        .create => |value| {
            try validateRequired(value.provider_id, Limits.instance_id_bytes);
            try validateCustomProviderSpec(value.spec);
            try validateRequired(value.credential_slot.id, Limits.instance_id_bytes);
        },
        .update => |value| {
            try validateRequired(value.selection.source_id, Limits.instance_id_bytes);
            if (value.selection.expected_provider_revision == 0)
                return error.InvalidGeneration;
            try validateCustomProviderSpec(value.spec);
        },
        .remove => |value| {
            try validateRequired(value.source_id, Limits.instance_id_bytes);
            if (value.expected_provider_revision == 0)
                return error.InvalidGeneration;
        },
        .test_model => |value| {
            try validateRequired(value.model.source_id, Limits.instance_id_bytes);
            try validateRequired(value.model.model_id, Limits.model_id_bytes);
            if (value.expected_provider_revision == 0 or
                value.expected_source_generation == 0 or
                value.expected_catalog_generation == 0)
                return error.InvalidGeneration;
        },
        .add_custom_model => |value| {
            try validateRequired(value.source_id, Limits.instance_id_bytes);
            if (value.expected_provider_revision == 0 or
                value.expected_catalog_generation == 0)
                return error.InvalidGeneration;
            try validateCustomModelInput(value.model);
        },
        .replace_custom_model => |value| {
            try validateRequired(value.selection.source_id, Limits.instance_id_bytes);
            try validateRequired(value.selection.model_id, Limits.model_id_bytes);
            if (value.expected_provider_revision == 0 or
                value.expected_catalog_generation == 0)
                return error.InvalidGeneration;
            try validateCustomModelInput(value.replacement);
        },
        .remove_custom_model => |value| {
            try validateRequired(value.selection.source_id, Limits.instance_id_bytes);
            try validateRequired(value.selection.model_id, Limits.model_id_bytes);
            if (value.expected_provider_revision == 0 or
                value.expected_catalog_generation == 0)
                return error.InvalidGeneration;
        },
    }
}

pub fn validateCustomModelInput(model: CustomModelInput) ValidationError!void {
    try validateRequired(model.id, Limits.model_id_bytes);
    try validateOptional(model.display_name, Limits.model_display_name_bytes);
    if ((model.metadata.max_input_tokens orelse 1) == 0 or
        (model.metadata.max_output_tokens orelse 1) == 0)
        return error.InvalidMetadata;
}

pub fn validateCustomProviderSpec(spec: CustomProviderSpec) ValidationError!void {
    if (spec.initial_model) |model| try validateCustomModelInput(model);
    try validateRequired(spec.display_name, Limits.display_name_bytes);
    try validateRequired(spec.normalized_base_url, Limits.base_url_bytes);
    if (!customProviderProtocolAvailable(spec.protocol))
        return error.UnsupportedProtocol;
    if (!validCustomProviderEndpoint(spec.protocol, spec.normalized_base_url))
        return error.InvalidBaseUrl;
}

pub fn validCustomProviderEndpoint(protocol: Protocol, value: []const u8) bool {
    if (value.len == 0 or value.len > Limits.base_url_bytes or
        !std.unicode.utf8ValidateSlice(value)) return false;
    for (value) |byte| if (byte <= 0x20 or byte == 0x7f or byte == '\\')
        return false;
    const uri = std.Uri.parse(value) catch return false;
    if (uri.user != null or uri.password != null or uri.query != null or
        uri.fragment != null or uri.host == null) return false;
    const is_https = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    const is_http_loopback = std.ascii.eqlIgnoreCase(uri.scheme, "http") and
        isLoopbackHost(uri.host.?);
    if (!is_https and !is_http_loopback) return false;
    const path = switch (uri.path) {
        .raw, .percent_encoded => |bytes| bytes,
    };
    return switch (protocol) {
        .openai_responses => std.mem.endsWith(u8, path, "/responses"),
        .anthropic_messages => std.mem.endsWith(u8, path, "/v1/messages"),
        .openai_chat_completions => std.mem.endsWith(u8, path, "/chat/completions"),
        .gemini_native => path.len == 0 or std.mem.eql(u8, path, "/"),
    };
}

pub fn validProviderBaseUrl(value: []const u8) bool {
    if (value.len == 0 or value.len > Limits.base_url_bytes or
        !std.unicode.utf8ValidateSlice(value)) return false;
    for (value) |byte| if (byte <= 0x20 or byte == 0x7f or byte == '\\')
        return false;
    const uri = std.Uri.parse(value) catch return false;
    if (uri.user != null or uri.password != null or uri.query != null or
        uri.fragment != null or uri.host == null) return false;
    const is_https = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    const is_http_loopback = std.ascii.eqlIgnoreCase(uri.scheme, "http") and
        isLoopbackHost(uri.host.?);
    return is_https or is_http_loopback;
}

pub fn completionEndpointFromBaseUrlAlloc(
    allocator: std.mem.Allocator,
    protocol: Protocol,
    value: []const u8,
) (std.mem.Allocator.Error || ValidationError)![]u8 {
    if (!customProviderProtocolAvailable(protocol))
        return error.UnsupportedProtocol;
    if (!validProviderBaseUrl(value)) return error.InvalidBaseUrl;
    var base_url_end = value.len;
    while (base_url_end > 0 and value[base_url_end - 1] == '/') : (base_url_end -= 1) {}
    const base_url = value[0..base_url_end];
    const suffix = switch (protocol) {
        .openai_responses => "/responses",
        .anthropic_messages => "/v1/messages",
        .openai_chat_completions => "/chat/completions",
        .gemini_native => "",
    };
    if (base_url.len + suffix.len > Limits.base_url_bytes)
        return error.InvalidBaseUrl;
    const candidate = try std.mem.concat(allocator, u8, &.{ base_url, suffix });
    defer allocator.free(candidate);
    return normalizeCustomProviderEndpointAlloc(allocator, protocol, candidate);
}

pub fn normalizeCustomProviderEndpointAlloc(
    allocator: std.mem.Allocator,
    protocol: Protocol,
    value: []const u8,
) (std.mem.Allocator.Error || ValidationError)![]u8 {
    if (!customProviderProtocolAvailable(protocol))
        return error.UnsupportedProtocol;
    if (!validCustomProviderEndpoint(protocol, value))
        return error.InvalidBaseUrl;
    const scheme_end = std.mem.indexOf(u8, value, "://") orelse
        return error.InvalidBaseUrl;
    const authority_start = scheme_end + 3;
    const authority_end = std.mem.indexOfScalarPos(
        u8,
        value,
        authority_start,
        '/',
    ) orelse value.len;
    if (authority_start == authority_end or
        std.mem.indexOfScalar(u8, value[authority_start..authority_end], '%') != null)
        return error.InvalidBaseUrl;
    const omit_gemini_root = protocol == .gemini_native and
        authority_end + 1 == value.len and value[authority_end] == '/';
    const result_len = value.len - @intFromBool(omit_gemini_root);
    const result = try allocator.alloc(u8, result_len);
    errdefer allocator.free(result);
    for (value[0..scheme_end], 0..) |byte, index|
        result[index] = std.ascii.toLower(byte);
    @memcpy(result[scheme_end..authority_start], "://");
    for (value[authority_start..authority_end], authority_start..) |byte, index|
        result[index] = std.ascii.toLower(byte);
    if (authority_end < result_len)
        @memcpy(result[authority_end..], value[authority_end..result_len]);
    return result;
}

pub fn validateCustomProviderView(view: CustomProviderView) ValidationError!void {
    try validateRequired(view.id, Limits.instance_id_bytes);
    try validateRequired(view.display_name, Limits.display_name_bytes);
    try validateRequired(view.normalized_base_url, Limits.base_url_bytes);
    if (!customProviderProtocolAvailable(view.protocol))
        return error.UnsupportedProtocol;
    if (!validCustomProviderEndpoint(view.protocol, view.normalized_base_url))
        return error.InvalidBaseUrl;
    if (view.provider_revision == 0 or view.source_generation == 0 or
        view.catalog_generation == 0)
        return error.InvalidGeneration;
    if (view.models.len > Limits.custom_provider_model_entries)
        return error.CollectionTooLarge;
    if (view.models.len == 0 and view.state != .configuring)
        return error.InconsistentState;
    var ready_models: usize = 0;
    for (view.models, 0..) |model, index| {
        try validateCustomModelInput(.{
            .id = model.id,
            .display_name = model.display_name,
            .metadata = model.metadata,
        });
        if (model.ready) ready_models += 1;
        if ((model.test_status == .connected and !model.ready) or
            (model.ready and model.test_status == .untested))
            return error.InconsistentState;
        for (view.models[0..index]) |prior|
            if (std.mem.eql(u8, prior.id, model.id))
                return error.InconsistentState;
    }
    if (view.state == .ready and
        (view.credential_status != .ready or !view.enabled or ready_models == 0))
        return error.InconsistentState;
    if (view.state != .ready and ready_models != 0)
        return error.InconsistentState;
}

fn validateModelDeclarations(entries: []const ModelDeclaration) ValidationError!void {
    if (entries.len > max_model_declarations) return error.CollectionTooLarge;
    for (entries, 0..) |entry, index| {
        try validateRequired(entry.model, Limits.model_id_bytes);
        if (!entry.facts.known() or
            (entry.facts.max_input_tokens orelse 1) == 0 or
            (entry.facts.max_output_tokens orelse 1) == 0)
            return error.InvalidMetadata;
        for (entries[0..index]) |prior| {
            if (std.ascii.eqlIgnoreCase(prior.model, entry.model)) return error.InvalidMetadata;
        }
    }
}

pub fn validateConfigStructure(input: ConfigInput) ValidationError!void {
    try validateModelDeclarations(input.target.model_declarations);
    try validateRequired(input.target.provider_id, Limits.provider_id_bytes);
    try validateRequired(input.target.model, Limits.model_id_bytes);
    try validateRequired(input.target.base_url, Limits.base_url_bytes);
    try validateOpaqueRequired(input.api_key, Limits.credential_bytes);
    if (input.execution_generation == 0) return error.InvalidGeneration;
}

pub fn validateSourceCandidateStructure(input: SourceCandidateInput) ValidationError!void {
    try validateModelDeclarations(input.target.model_declarations);
    try validateRequired(input.target.provider_id, Limits.provider_id_bytes);
    try validateRequired(input.target.model, Limits.model_id_bytes);
    try validateRequired(input.target.base_url, Limits.base_url_bytes);
    try validateOpaqueRequired(input.api_key, Limits.credential_bytes);
    if (input.source_generation == 0) return error.InvalidGeneration;
}

pub fn validateMetaskSourceCandidate(input: SourceCandidateInput) ValidationError!void {
    try validateSourceCandidateStructure(input);
    if (!std.mem.eql(u8, input.target.provider_id, metask_source_id))
        return error.InconsistentState;
    const endpoint = metaskEndpoint(input.target.protocol) orelse return error.UnsupportedProtocol;
    if (!std.mem.eql(u8, input.target.base_url, endpoint))
        return error.InvalidBaseUrl;
}

pub fn validateCustomProviderExecutionConfig(input: ConfigInput) ValidationError!void {
    try validateConfigStructure(input);
    if (!customProviderProtocolAvailable(input.target.protocol))
        return error.UnsupportedProtocol;
    if (!validCustomProviderEndpoint(input.target.protocol, input.target.base_url))
        return error.InvalidBaseUrl;
}

fn isLoopbackHost(host: std.Uri.Component) bool {
    const value = switch (host) {
        .raw, .percent_encoded => |bytes| bytes,
    };
    return std.ascii.eqlIgnoreCase(value, "localhost") or
        std.mem.eql(u8, value, "127.0.0.1") or
        std.mem.eql(u8, value, "[::1]");
}

fn secureFree(allocator: std.mem.Allocator, bytes: []u8) void {
    if (bytes.len == 0) return;
    std.crypto.secureZero(u8, bytes);
    allocator.rawFree(bytes, .of(u8), @returnAddress());
}

fn validateRequired(value: []const u8, max_bytes: usize) ValidationError!void {
    if (value.len == 0) return error.FieldEmpty;
    try validateOptional(value, max_bytes);
}

fn validateOpaqueRequired(value: []const u8, max_bytes: usize) ValidationError!void {
    if (value.len == 0) return error.FieldEmpty;
    if (value.len > max_bytes) return error.FieldTooLarge;
}

fn validateOptional(value: []const u8, max_bytes: usize) ValidationError!void {
    if (value.len > max_bytes) return error.FieldTooLarge;
    if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidEncoding;
}

const ObservingAllocator = struct {
    backing: std.mem.Allocator,
    secret_ptr: ?[*]u8 = null,
    secret_len: usize = 0,
    saw_secret_free: bool = false,
    secret_was_zero: bool = false,

    const Self = @This();
    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn allocator(self: *Self) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn observe(self: *Self, secret: []u8) void {
        self.secret_ptr = secret.ptr;
        self.secret_len = secret.len;
        self.saw_secret_free = false;
        self.secret_was_zero = false;
    }

    fn alloc(
        raw: *anyopaque,
        len: usize,
        alignment: std.mem.Alignment,
        ret_addr: usize,
    ) ?[*]u8 {
        const self: *Self = @ptrCast(@alignCast(raw));
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(
        raw: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) bool {
        const self: *Self = @ptrCast(@alignCast(raw));
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(
        raw: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) ?[*]u8 {
        const self: *Self = @ptrCast(@alignCast(raw));
        return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(
        raw: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        ret_addr: usize,
    ) void {
        const self: *Self = @ptrCast(@alignCast(raw));
        if (self.secret_ptr) |secret_ptr| {
            if (memory.ptr == secret_ptr and memory.len == self.secret_len) {
                self.saw_secret_free = true;
                self.secret_was_zero = true;
                for (memory) |byte| if (byte != 0) {
                    self.secret_was_zero = false;
                    break;
                };
            }
        }
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

fn observingSourceCandidate(
    allocator: std.mem.Allocator,
    secret: []u8,
) !OwnedSourceCandidate {
    return OwnedSourceCandidate.initOwned(
        allocator,
        .metask,
        .anthropic_messages,
        try allocator.dupe(u8, "metask-model"),
        try allocator.dupe(u8, metask_anthropic_messages_url),
        7,
        secret,
        "",
    );
}

test "image candidate owns borrowed inputs and zeroes moved credentials" {
    var observing: ObservingAllocator = .{ .backing = std.testing.allocator };
    var model = "image-model".*;
    var bearer = "lease-secret".*;
    var candidate = try OwnedMediaCandidate.copy(observing.allocator(), .image, &model, &bearer, 7);
    candidate.credential_generation = 9;
    var lengths: VideoLengths = @splat(@splat(0));
    // A model list that does not say takes no room.
    try candidate.keepVideoLengths(lengths);
    try std.testing.expectEqual(null, candidate.input().video_lengths);
    lengths[0] = .{ 4, 15 };
    try candidate.keepVideoLengths(lengths);
    observing.observe(candidate.secret.bytes);
    @memset(&model, 'x');
    @memset(&bearer, 0);
    var moved = candidate.take();
    candidate.deinit();
    // The credential's Account generation moves with it.
    try std.testing.expectEqual(@as(u64, 9), moved.credential_generation);
    try std.testing.expectEqual(null, candidate.video_lengths);
    try std.testing.expectEqual(lengths, moved.input().video_lengths.?.*);
    try std.testing.expectEqualStrings("image-model", moved.input().selection.model_id);
    try std.testing.expectEqualStrings(metask_source_id, moved.input().selection.source_id);
    try std.testing.expectEqualStrings(metask_images_generations_url, moved.input().endpoint);
    try std.testing.expectEqualStrings("lease-secret", moved.input().bearer);
    try std.testing.expectEqual(@as(u64, 7), moved.input().catalog_generation);
    moved.deinit();
    try std.testing.expect(observing.saw_secret_free);
    try std.testing.expect(observing.secret_was_zero);
    try std.testing.expectError(error.FieldEmpty, OwnedMediaCandidate.copy(std.testing.allocator, .image, "image", "", 7));
    try std.testing.expectError(error.InvalidGeneration, OwnedMediaCandidate.copy(std.testing.allocator, .image, "image", "secret", 0));
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var owned = try OwnedMediaCandidate.copy(allocator, .image, "image", "secret", 7);
            defer owned.deinit();
            try owned.keepVideoLengths(@splat(.{ 5, 5 }));
        }
    }.run, .{});
}

test "source candidate secure-zeroes rejected and released owned secrets" {
    var observing: ObservingAllocator = .{ .backing = std.testing.allocator };
    const allocator = observing.allocator();

    const rejected_secret = try allocator.dupe(u8, "rejected-secret");
    observing.observe(rejected_secret);
    try std.testing.expectError(
        error.InvalidSourceCandidate,
        OwnedSourceCandidate.initOwned(
            allocator,
            .metask,
            .anthropic_messages,
            try allocator.dupe(u8, "metask-model"),
            try allocator.dupe(u8, metask_anthropic_messages_url),
            0,
            rejected_secret,
            "key-1",
        ),
    );
    try std.testing.expect(observing.saw_secret_free);
    try std.testing.expect(observing.secret_was_zero);

    const released_secret = try allocator.dupe(u8, "released-secret");
    observing.observe(released_secret);
    var candidate = try observingSourceCandidate(allocator, released_secret);
    var moved = candidate.take();
    candidate.deinit();
    moved.deinit();
    try std.testing.expect(observing.saw_secret_free);
    try std.testing.expect(observing.secret_was_zero);
}

test "source candidate secure-zero survives intoConfig success and failure" {
    var observing: ObservingAllocator = .{ .backing = std.testing.allocator };
    const allocator = observing.allocator();

    const success_secret = try allocator.dupe(u8, "success-secret");
    observing.observe(success_secret);
    var success_candidate = try observingSourceCandidate(allocator, success_secret);
    var config = try success_candidate.intoConfig(29);
    success_candidate.deinit();
    config.deinit();
    try std.testing.expect(observing.saw_secret_free);
    try std.testing.expect(observing.secret_was_zero);

    const failed_secret = try allocator.dupe(u8, "failed-secret");
    observing.observe(failed_secret);
    var failed_candidate = try observingSourceCandidate(allocator, failed_secret);
    try std.testing.expectError(
        error.InvalidExecutionConfig,
        failed_candidate.intoConfig(0),
    );
    failed_candidate.deinit();
    try std.testing.expect(observing.saw_secret_free);
    try std.testing.expect(observing.secret_was_zero);
}

test "source candidate keeps source and execution generations independent" {
    const allocator = std.testing.allocator;
    var candidate = try OwnedSourceCandidate.initOwned(
        allocator,
        .metask,
        .anthropic_messages,
        try allocator.dupe(u8, "metask-model"),
        try allocator.dupe(u8, metask_anthropic_messages_url),
        7,
        try allocator.dupe(u8, "secret"),
        "",
    );
    defer candidate.deinit();

    try std.testing.expectEqual(@as(u64, 7), candidate.input().source_generation);
    var config = try candidate.intoConfig(29);
    defer config.deinit();
    try std.testing.expectEqual(@as(u64, 29), config.input().execution_generation);
    try std.testing.expectEqualStrings("metask", config.input().target.provider_id);
    try std.testing.expectEqualStrings("secret", config.input().api_key);
}

test "custom provider protocols have endpoint contracts" {
    inline for (.{
        .{ Protocol.openai_responses, "https://api.openai.com/v1/responses" },
        .{ Protocol.anthropic_messages, "https://api.anthropic.com/v1/messages" },
        .{ Protocol.anthropic_messages, "http://127.0.0.1:43123/v1/messages" },
        .{ Protocol.openai_chat_completions, "https://api.openai.com/v1/chat/completions" },
        .{ Protocol.openai_chat_completions, "https://open.bigmodel.cn/api/paas/v4/chat/completions" },
        .{ Protocol.anthropic_messages, "https://api.minimaxi.com/anthropic/v1/messages" },
        .{ Protocol.gemini_native, "https://generativelanguage.googleapis.com" },
    }) |case| try std.testing.expect(validCustomProviderEndpoint(case[0], case[1]));
    try validateCustomProviderSpec(.{
        .display_name = "Local Gemini",
        .protocol = .gemini_native,
        .normalized_base_url = "http://127.0.0.1:9000",
    });
    try std.testing.expectError(error.InvalidBaseUrl, validateCustomProviderSpec(.{
        .display_name = "Protocol path mismatch",
        .protocol = .openai_chat_completions,
        .normalized_base_url = "https://api.example.com/v1/responses",
    }));
    try std.testing.expectError(error.InvalidBaseUrl, validateCustomProviderSpec(.{
        .display_name = "Remote HTTP is not allowed",
        .protocol = .gemini_native,
        .normalized_base_url = "http://api.example.com",
    }));
    try std.testing.expectError(error.InvalidBaseUrl, validateCustomProviderSpec(.{
        .display_name = "Automation path must remain exact",
        .protocol = .anthropic_messages,
        .normalized_base_url = "http://127.0.0.1:43123/v1/messages?fixture=true",
    }));
}

test "custom provider endpoint normalization is deterministic" {
    const responses = try normalizeCustomProviderEndpointAlloc(
        std.testing.allocator,
        .openai_responses,
        "HTTPS://API.OpenAI.COM/v1/responses",
    );
    defer std.testing.allocator.free(responses);
    try std.testing.expectEqualStrings("https://api.openai.com/v1/responses", responses);
    const anthropic = try normalizeCustomProviderEndpointAlloc(
        std.testing.allocator,
        .anthropic_messages,
        "HTTPS://API.Anthropic.COM/v1/messages",
    );
    defer std.testing.allocator.free(anthropic);
    try std.testing.expectEqualStrings("https://api.anthropic.com/v1/messages", anthropic);
    const chat = try normalizeCustomProviderEndpointAlloc(
        std.testing.allocator,
        .openai_chat_completions,
        "HTTPS://API.Example.COM/v1/chat/completions",
    );
    defer std.testing.allocator.free(chat);
    try std.testing.expectEqualStrings("https://api.example.com/v1/chat/completions", chat);
    const gemini = try normalizeCustomProviderEndpointAlloc(
        std.testing.allocator,
        .gemini_native,
        "https://GenerativeLanguage.GoogleApis.com/",
    );
    defer std.testing.allocator.free(gemini);
    try std.testing.expectEqualStrings("https://generativelanguage.googleapis.com", gemini);
    try std.testing.expectError(error.InvalidBaseUrl, normalizeCustomProviderEndpointAlloc(
        std.testing.allocator,
        .openai_chat_completions,
        "https://api%2eexample.com/v1/chat/completions",
    ));
}

test "provider Base URLs map to exact protocol endpoints" {
    inline for (.{
        .{ Protocol.openai_responses, "https://api.openai.com/v1/", "https://api.openai.com/v1/responses" },
        .{ Protocol.anthropic_messages, "https://api.minimaxi.com/anthropic", "https://api.minimaxi.com/anthropic/v1/messages" },
        .{ Protocol.openai_chat_completions, "HTTPS://API.Moonshot.CN/v1/", "https://api.moonshot.cn/v1/chat/completions" },
        .{ Protocol.gemini_native, "https://generativelanguage.googleapis.com/", "https://generativelanguage.googleapis.com" },
    }) |case| {
        const endpoint = try completionEndpointFromBaseUrlAlloc(
            std.testing.allocator,
            case[0],
            case[1],
        );
        defer std.testing.allocator.free(endpoint);
        try std.testing.expectEqualStrings(case[2], endpoint);
    }
    try std.testing.expectError(error.InvalidBaseUrl, completionEndpointFromBaseUrlAlloc(
        std.testing.allocator,
        .openai_chat_completions,
        "https://user@example.com/v1",
    ));
    try std.testing.expectError(error.InvalidBaseUrl, completionEndpointFromBaseUrlAlloc(
        std.testing.allocator,
        .openai_chat_completions,
        "https://api.example.com/v1?token=secret",
    ));
    try std.testing.expectError(error.InvalidBaseUrl, completionEndpointFromBaseUrlAlloc(
        std.testing.allocator,
        .openai_chat_completions,
        "http://api.example.com/v1",
    ));
}

test "ready custom provider view requires a ready credential and exact model proof" {
    const models = [_]CustomProviderModelView{.{
        .id = "gemini-2.5-flash",
        .test_status = .connected,
        .ready = true,
    }};
    try std.testing.expectError(error.InconsistentState, validateCustomProviderView(.{
        .id = "provider-1",
        .display_name = "Gemini",
        .protocol = .gemini_native,
        .normalized_base_url = "https://generativelanguage.googleapis.com",
        .state = .ready,
        .credential_status = .capture_unavailable,
        .enabled = true,
        .models = &models,
        .provider_revision = 1,
        .source_generation = 2,
        .catalog_generation = 3,
    }));
    try validateCustomProviderView(.{
        .id = "provider-1",
        .display_name = "Gemini",
        .protocol = .gemini_native,
        .normalized_base_url = "https://generativelanguage.googleapis.com",
        .state = .ready,
        .credential_status = .ready,
        .enabled = true,
        .models = &models,
        .provider_revision = 1,
        .source_generation = 2,
        .catalog_generation = 3,
    });
}

fn copyModelDeclarationsUnderAllocationFailure(allocator: std.mem.Allocator) !void {
    var model = "vision-model".*;
    const entries = [_]ModelDeclaration{
        .{ .model = &model, .facts = .{ .image_input = true, .max_input_tokens = 1_048_576, .max_output_tokens = 64_000 } },
        .{ .model = "text-model", .facts = .{ .image_input = false } },
    };
    var owned = try OwnedModelDeclarations.copy(allocator, &entries);
    defer owned.deinit();
    var moved = owned.take();
    defer moved.deinit();
    @memset(&model, 'x');
    try std.testing.expectEqualStrings("vision-model", moved.entries[0].model);
    try std.testing.expectEqualDeep(entries[0].facts, moved.entries[0].facts);
    try std.testing.expectEqualDeep(ModelFacts{ .image_input = false }, moved.entries[1].facts);
    try std.testing.expectEqual(@as(usize, 0), owned.entries.len);
}

test "model declaration ownership survives transfer and allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, copyModelDeclarationsUnderAllocationFailure, .{});
    const duplicate = [_]ModelDeclaration{ .{ .model = "GLM", .facts = .{ .image_input = true } }, .{ .model = "glm", .facts = .{ .image_input = false } } };
    try std.testing.expectError(error.InvalidMetadata, validateModelDeclarations(&duplicate));
    const excessive = [_]ModelDeclaration{.{ .model = "m", .facts = .{ .image_input = true } }} ** (max_model_declarations + 1);
    try std.testing.expectError(error.CollectionTooLarge, validateModelDeclarations(&excessive));
    // A listed model states something, and a stated limit is a real one.
    for ([_]ModelFacts{ .{}, .{ .max_input_tokens = 0 }, .{ .image_input = true, .max_output_tokens = 0 } }) |facts| {
        const entry = [_]ModelDeclaration{.{ .model = "m", .facts = facts }};
        try std.testing.expectError(error.InvalidMetadata, validateModelDeclarations(&entry));
    }
    const limits_only = [_]ModelDeclaration{.{ .model = "m", .facts = .{ .max_input_tokens = 200_000 } }};
    try validateModelDeclarations(&limits_only);
    try std.testing.expectEqualDeep(ModelFacts{ .max_input_tokens = 200_000 }, declaredFacts(&limits_only, "m"));
    try std.testing.expectEqualDeep(ModelFacts{}, declaredFacts(&limits_only, "other"));
}

test "a Custom Provider placeholder key is not projected as a secret" {
    const custom = custom_provider_prefix ++ "local";
    // Requests still send these; the projection neither masks nor refuses on them.
    try std.testing.expectEqualStrings("", projectedCredential(custom, "ollama"));
    try std.testing.expectEqualStrings("", projectedCredential(custom, "EMPTY"));
    try std.testing.expectEqualStrings("", projectedCredential(custom, "fifteen-chars-x"));
    try std.testing.expectEqualStrings("sixteen-chars-xx", projectedCredential(custom, "sixteen-chars-xx"));
    // Characters, not bytes: fifteen three-byte characters are still short.
    try std.testing.expectEqualStrings("", projectedCredential(custom, "密" ** 15));
    try std.testing.expectEqualStrings("密" ** 16, projectedCredential(custom, "密" ** 16));
    // Bytes that are not UTF-8 count one each.
    try std.testing.expectEqualStrings("\xff" ** 16, projectedCredential(custom, "\xff" ** 16));
    // Only Custom Providers have placeholders.
    try std.testing.expectEqualStrings("ollama", projectedCredential(metask_source_id, "ollama"));
    const input: ConfigInput = .{
        .target = .{ .provider_id = custom, .protocol = .openai_chat_completions, .model = "m", .base_url = "http://127.0.0.1:11434/v1/chat/completions" },
        .api_key = "ollama",
        .execution_generation = 1,
    };
    try std.testing.expectEqualStrings("", input.projectedKey());
    try std.testing.expectEqualStrings("ollama", input.api_key);
}
