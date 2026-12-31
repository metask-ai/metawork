//! Models-owned Metask provider policy: the catalog, and what the model menu
//! reads of its models.
const std = @import("std");
const builtin = @import("builtin");
const contract = @import("metawork_product_models_contract");
const models_ports = @import("product_models_ports");
const transport_api = @import("metask_transport");

pub const models_url = "https://www.metask-ai.com/v1/models";
pub const model_load_url = "https://www.metask-ai.com/v1/model-load";
pub const model_ratios_url = "https://www.metask-ai.com/api/models/ratios";
pub const anthropic_messages_url = contract.metask_anthropic_messages_url;

pub const Limits = struct {
    pub const response_bytes: usize = 4 * 1024 * 1024;
    pub const json_scratch_bytes: usize = 8 * 1024 * 1024;
};

pub const Error = contract.CatalogError;

pub fn errorCode(err: Error) contract.ModelsError {
    return switch (err) {
        error.Forbidden => .account_suspended,
        error.Unauthorized,
        error.RateLimited,
        error.ServiceUnavailable,
        error.Cancelled,
        error.DeadlineExceeded,
        => .catalog_unavailable,
        error.ProtocolInvalid => .catalog_invalid,
        error.CatalogTooLarge => .catalog_too_large,
        error.CatalogFieldTooLarge => .catalog_too_large,
        error.ModelNotFound,
        error.SourceCandidateInvalid,
        => .catalog_invalid,
        error.OutOfMemory => .local_resource_exhausted,
    };
}

/// How often a catalog in hand is asked for again while MetaWork is in front.
pub const refresh_interval_ms: u64 = 5 * 60 * 1000;
/// How long a load nobody has content for waits before its one second try.
pub const retry_delay_ms: u64 = 2 * 1000;

/// What one failed request means for the next: a refused token may be
/// renewed meanwhile, and a service or a deadline may recover in a moment.
/// A refused account, a limit or a malformed answer does not change soon.
pub fn failure(err: Error) contract.CatalogFailure {
    return .{
        .code = errorCode(err),
        .cause = err,
        .retryable = err == error.ServiceUnavailable or err == error.DeadlineExceeded or err == error.Unauthorized,
    };
}

fn BoundedString(comptime capacity: usize) type {
    return struct {
        bytes: [capacity]u8 = undefined,
        len: usize = 0,

        const Self = @This();

        fn init(value: []const u8) Error!Self {
            var result: Self = .{};
            if (value.len == 0) return error.ProtocolInvalid;
            if (value.len > capacity) return error.CatalogFieldTooLarge;
            if (!std.unicode.utf8ValidateSlice(value))
                return error.ProtocolInvalid;
            @memcpy(result.bytes[0..value.len], value);
            result.len = value.len;
            return result;
        }

        fn optional(value: []const u8) Error!Self {
            if (value.len == 0) return .{};
            return init(value);
        }

        fn view(self: *const Self) []const u8 {
            return self.bytes[0..self.len];
        }
    };
}

const AccountId = BoundedString(contract.Limits.principal_ref_bytes);
const ModelId = BoundedString(contract.Limits.model_id_bytes);
const ModelDisplayName =
    BoundedString(contract.Limits.model_display_name_bytes);

const ModelEntry = struct {
    id: ModelId,
    display_name: ModelDisplayName,
    metadata: contract.ModelMetadata = .{},
    protocol: ?contract.Protocol = null,
    image_generation: bool = false,
    video_generation: bool = false,
    video_lengths: contract.VideoLengths = @splat(@splat(0)),
    audio_generation: bool = false,
    /// What a dialogue model offers to choose; nothing for any other.
    reasoning: contract.ReasoningEffortChoices = .{},
    vip_lock: ?contract.VipLock = null,

    fn facts(self: *const ModelEntry) contract.ModelFacts {
        var result: contract.ModelFacts = .fromMetadata(self.metadata);
        result.lowest_effort = self.reasoning.lowest();
        return result;
    }

    fn seesImages(self: *const ModelEntry) bool {
        return self.protocol != null and self.facts().image_input == true;
    }

    fn generatesImages(self: *const ModelEntry) bool {
        return self.image_generation;
    }

    fn generatesVideos(self: *const ModelEntry) bool {
        return self.video_generation;
    }

    fn generatesAudio(self: *const ModelEntry) bool {
        return self.audio_generation;
    }
};

/// One account's catalog as Metask answered it. It holds no token: whoever
/// resolves from it brings the credential of that moment.
pub const CatalogSession = struct {
    allocator: std.mem.Allocator,
    models: std.ArrayList(ModelEntry) = .empty,
    owner_account_id: AccountId = .{},
    http: contract.CatalogHttp = .{},

    pub fn init(allocator: std.mem.Allocator) CatalogSession {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *CatalogSession) void {
        self.models.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn take(self: *CatalogSession) CatalogSession {
        const result = self.*;
        self.* = .{ .allocator = result.allocator };
        return result;
    }

    pub fn reset(self: *CatalogSession) void {
        self.models.clearRetainingCapacity();
        self.owner_account_id = .{};
    }

    /// Loads the catalog with the token of this request, which is not kept.
    /// A display name carrying that token is dropped here, where the token
    /// and the server's bytes meet, so nothing taken from this catalog can
    /// hold it.
    pub fn loadModels(
        self: *CatalogSession,
        transport: transport_api.Transport,
        oauth_access_token: []const u8,
        account_id: []const u8,
        control: ?transport_api.RequestControl,
    ) Error!void {
        self.http = .{};
        const validated_account_id = try AccountId.init(account_id);
        var replacement = try fetch(
            ParsedModels,
            parseModels,
            .models,
            self.allocator,
            transport,
            oauth_access_token,
            validated_account_id.view(),
            control,
            &self.http,
        );
        errdefer replacement.deinit();
        if (oauth_access_token.len != 0) for (replacement.entries.items) |*entry| {
            if (std.mem.indexOf(u8, entry.display_name.view(), oauth_access_token) != null) entry.display_name = .{};
        };
        self.models.deinit(self.allocator);
        self.models = replacement.entries;
        replacement.entries = .empty;
        self.owner_account_id = validated_account_id;
    }

    /// `bearer` is the credential of this moment, copied into the candidate.
    pub fn prepareSourceCandidate(
        self: *CatalogSession,
        model_id: []const u8,
        metask_source_generation: u64,
        stored_bearer: []const u8,
    ) Error!contract.OwnedSourceCandidate {
        if (metask_source_generation == 0)
            return error.SourceCandidateInvalid;
        const model_index = self.findModel(model_id) orelse return error.ModelNotFound;
        const protocol = self.models.items[model_index].protocol orelse return error.ModelNotFound;
        const bearer = std.mem.trim(u8, stored_bearer, " \t");
        if (!validHeaderCredential(bearer))
            return error.SourceCandidateInvalid;

        var owned_model: ?[]u8 = self.allocator.dupe(
            u8,
            model_id,
        ) catch return error.OutOfMemory;
        errdefer if (owned_model) |bytes| self.allocator.free(bytes);
        var owned_base_url: ?[]u8 = self.allocator.dupe(
            u8,
            contract.metaskEndpoint(protocol) orelse return error.SourceCandidateInvalid,
        ) catch return error.OutOfMemory;
        errdefer if (owned_base_url) |bytes| self.allocator.free(bytes);
        // Each candidate receives a bounded copy that it will secure-zero on
        // every terminal path.
        const owned_secret = self.allocator.dupe(u8, bearer) catch return error.OutOfMemory;
        const transferred_model = owned_model.?;
        const transferred_base_url = owned_base_url.?;
        owned_model = null;
        owned_base_url = null;
        var result = contract.OwnedSourceCandidate.initOwned(
            self.allocator,
            .metask,
            protocol,
            transferred_model,
            transferred_base_url,
            metask_source_generation,
            owned_secret,
            "",
        ) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.SourceCandidateInvalid;
        errdefer result.deinit();
        var declarations: [contract.max_model_declarations]contract.ModelDeclaration = undefined;
        var count: usize = 0;
        for (self.models.items) |*entry| {
            if (entry.protocol != protocol) continue;
            const facts = entry.facts();
            if (!facts.known()) continue;
            if (count == declarations.len) return error.SourceCandidateInvalid;
            declarations[count] = .{ .model = entry.id.view(), .facts = facts };
            count += 1;
        }
        result.model_declarations = try .copy(self.allocator, declarations[0..count]);
        contract.validateMetaskSourceCandidate(result.input()) catch
            return error.SourceCandidateInvalid;
        return result;
    }

    pub fn writeModelViews(
        self: *const CatalogSession,
        output: []contract.ModelView,
    ) []const contract.ModelView {
        return self.writeViews(output, false);
    }

    pub fn writeImageModelViews(self: *const CatalogSession, output: []contract.ModelView) []const contract.ModelView {
        return self.writeViews(output, true);
    }

    fn writeViews(self: *const CatalogSession, output: []contract.ModelView, image_generation: bool) []const contract.ModelView {
        std.debug.assert(output.len >= self.models.items.len);
        var count: usize = 0;
        for (self.models.items) |*entry| {
            if (image_generation and !entry.image_generation or !image_generation and entry.protocol == null) continue;
            output[count] = .{
                .id = entry.id.view(),
                .display_name = entry.display_name.view(),
                .metadata = entry.metadata,
                .vip_lock = entry.vip_lock,
            };
            count += 1;
        }
        return output[0..count];
    }

    pub fn modelProtocol(self: *const CatalogSession, model_id: []const u8) ?contract.Protocol {
        const index = self.findModel(model_id) orelse return null;
        return self.models.items[index].protocol;
    }

    /// A dialogue model's display name; `loadModels` already dropped one that
    /// carried the token it was loaded with.
    pub fn preferenceDisplayName(self: *const CatalogSession, model_id: []const u8) []const u8 {
        const index = self.findModel(model_id) orelse return "";
        const model = &self.models.items[index];
        if (model.protocol == null) return "";
        return model.display_name.view();
    }

    pub fn firstModelId(self: *const CatalogSession) ?[]const u8 {
        for (self.models.items) |*entry| if (entry.protocol != null) return entry.id.view();
        return null;
    }

    pub fn hasModel(self: *const CatalogSession, id: []const u8) bool {
        const index = self.findModel(id) orelse return false;
        return self.models.items[index].protocol != null;
    }

    /// What the catalog states about one model's execution.
    pub fn modelFacts(self: *const CatalogSession, model_id: []const u8) contract.ModelFacts {
        const index = self.findModel(model_id) orelse return .{};
        return self.models.items[index].facts();
    }

    pub fn selectVisionModel(self: *const CatalogSession) ?[]const u8 {
        return self.selectModel(contract.metask_default_vision_model, ModelEntry.seesImages);
    }

    pub fn selectImageModel(self: *const CatalogSession, preferred: []const u8) ?[]const u8 {
        return self.selectModel(preferred, ModelEntry.generatesImages);
    }

    pub fn selectVideoModel(self: *const CatalogSession, preferred: []const u8) ?[]const u8 {
        return self.selectModel(preferred, ModelEntry.generatesVideos);
    }

    pub fn videoLengths(self: *const CatalogSession, model_id: []const u8) contract.VideoLengths {
        return if (self.findModel(model_id)) |index| self.models.items[index].video_lengths else @splat(@splat(0));
    }

    pub fn selectAudioModel(self: *const CatalogSession, preferred: []const u8) ?[]const u8 {
        return self.selectModel(preferred, ModelEntry.generatesAudio);
    }

    /// The preferred model, else the first one that serves. One the account
    /// may not use is as good as absent.
    fn selectModel(self: *const CatalogSession, preferred: []const u8, comptime serves: fn (*const ModelEntry) bool) ?[]const u8 {
        var first: ?[]const u8 = null;
        for (self.models.items) |*entry| {
            if (entry.vip_lock != null or !serves(entry)) continue;
            const id = entry.id.view();
            if (std.mem.eql(u8, id, preferred)) return id;
            if (first == null) first = id;
        }
        return first;
    }

    pub fn ownerAccountId(self: *const CatalogSession) []const u8 {
        return self.owner_account_id.view();
    }

    /// The same models with the same declarations, in any order. Order alone
    /// is no change: the order already published stays.
    pub fn sameContent(self: *const CatalogSession, other: *const CatalogSession) bool {
        if (self.models.items.len != other.models.items.len) return false;
        for (other.models.items) |*entry| {
            const index = self.findModel(entry.id.view()) orelse return false;
            if (!sameEntry(&self.models.items[index], entry)) return false;
        }
        return true;
    }

    pub fn droppedModels(self: *const CatalogSession, replacement: *const CatalogSession) usize {
        var dropped: usize = 0;
        for (self.models.items) |*model| {
            if (replacement.findModel(model.id.view()) == null) dropped += 1;
        }
        return dropped;
    }

    /// Every parsed field takes part, so a field added later does too.
    fn sameEntry(a: *const ModelEntry, b: *const ModelEntry) bool {
        inline for (std.meta.fields(ModelEntry)) |field| {
            const left = &@field(a, field.name);
            const right = &@field(b, field.name);
            const same = if (comptime @typeInfo(field.type) == .@"struct" and @hasDecl(field.type, "view"))
                std.mem.eql(u8, left.view(), right.view())
            else
                std.meta.eql(left.*, right.*);
            if (!same) return false;
        }
        return true;
    }

    fn findModel(self: *const CatalogSession, id: []const u8) ?usize {
        for (self.models.items, 0..) |*entry, index| {
            if (std.mem.eql(u8, entry.id.view(), id)) return index;
        }
        return null;
    }
};

pub const OwnedCatalogCompletion = struct {
    session: CatalogSession,
    owned: bool = true,

    pub fn init(session: *CatalogSession) OwnedCatalogCompletion {
        return .{ .session = session.take() };
    }

    pub fn deinit(self: *OwnedCatalogCompletion) void {
        if (!self.owned) return;
        self.session.deinit();
        self.* = undefined;
    }

    /// Erases the provider-private completion at the Application/Control
    /// boundary. The returned port borrows this object and must be consumed
    /// exactly once before its storage is released.
    pub fn ownedPort(self: *OwnedCatalogCompletion) models_ports.OwnedCatalogCompletion {
        return .{
            .context = self,
            .deinit_fn = deinitErasedCatalogCompletion,
        };
    }
};

pub fn fromOwnedPort(
    completion: *models_ports.OwnedCatalogCompletion,
) ?*OwnedCatalogCompletion {
    if (completion.deinit_fn != deinitErasedCatalogCompletion) return null;
    return @ptrCast(@alignCast(completion.context));
}

fn deinitErasedCatalogCompletion(context: *anyopaque) void {
    const completion: *OwnedCatalogCompletion = @ptrCast(@alignCast(context));
    completion.deinit();
}

fn PublicText(comptime capacity: usize) type {
    return struct {
        bytes: [capacity]u8 = undefined,
        len: usize = 0,

        fn set(self: *@This(), value: []const u8) void {
            std.debug.assert(value.len <= capacity);
            @memcpy(self.bytes[0..value.len], value);
            self.len = value.len;
        }

        fn view(self: *const @This()) []const u8 {
            return self.bytes[0..self.len];
        }
    };
}

const PublicModel = struct {
    id: PublicText(contract.Limits.model_id_bytes) = .{},
    display_name: PublicText(contract.Limits.model_display_name_bytes) = .{},
    metadata: contract.ModelMetadata = .{},
    image_generation: bool = false,
    dialogue: bool = false,
    reasoning: contract.ReasoningEffortChoices = .{},
    vip_lock: ?contract.VipLock = null,
};

/// Secret-free, fixed-capacity Models projection. Network workers mutate the
/// private candidate CatalogSession, then the App main thread snapshots a
/// successful stage here. The composition root keeps committed and candidate
/// PublicCatalog slots stay separate until source preference persistence succeeds. Other
/// state changes read only those secret-free caches, so cancel and shutdown
/// never race worker-owned secrets.
pub const PublicCatalog = struct {
    models: [contract.Limits.model_entries]PublicModel = @splat(.{}),
    model_views: [contract.Limits.model_entries]contract.ModelView =
        undefined,
    model_count: usize = 0,
    image_model_count: usize = 0,
    entry_count: usize = 0,

    pub fn replaceFromSession(
        self: *PublicCatalog,
        session: *const CatalogSession,
    ) void {
        const source_models = session.models.items;
        std.debug.assert(source_models.len <= self.models.len);
        self.clear();
        self.entry_count = source_models.len;
        for (
            source_models,
            self.models[0..source_models.len],
        ) |source, *storage| {
            storage.id.set(source.id.view());
            storage.display_name.set(source.display_name.view());
            storage.metadata = source.metadata;
            storage.image_generation = source.image_generation;
            storage.dialogue = source.protocol != null;
            storage.reasoning = source.reasoning;
            storage.vip_lock = source.vip_lock;
            if (source.image_generation) self.image_model_count += 1;
            if (storage.dialogue) self.model_count += 1;
        }
    }

    pub fn clear(self: *PublicCatalog) void {
        self.model_count = 0;
        self.image_model_count = 0;
        self.entry_count = 0;
    }

    pub fn hasModel(self: *const PublicCatalog, id: []const u8) bool {
        for (self.models[0..self.entryCount()]) |*entry|
            if (entry.dialogue and std.mem.eql(u8, entry.id.view(), id)) return true;
        return false;
    }

    pub fn hasImageModel(self: *const PublicCatalog, id: []const u8) bool {
        for (self.models[0..self.entryCount()]) |*entry|
            if (entry.image_generation and std.mem.eql(u8, entry.id.view(), id)) return true;
        return false;
    }

    /// What a dialogue model offers to choose; nothing for a model that is
    /// not one, or not here.
    pub fn reasoningChoices(self: *const PublicCatalog, id: []const u8) contract.ReasoningEffortChoices {
        for (self.models[0..self.entryCount()]) |*entry|
            if (entry.dialogue and std.mem.eql(u8, entry.id.view(), id)) return entry.reasoning;
        return .{};
    }

    /// `remembered` decides which offered effort each view shows chosen.
    pub fn modelViews(self: *PublicCatalog, remembered: []const contract.RememberedReasoningEffort) []const contract.ModelView {
        return self.writeViews(self.model_views[0..self.model_count], false, remembered);
    }

    pub fn imageModelViews(self: *PublicCatalog) []const contract.ModelView {
        return self.writeViews(self.model_views[self.model_count..][0..self.image_model_count], true, &.{});
    }

    fn entryCount(self: *const PublicCatalog) usize {
        return self.entry_count;
    }

    fn writeViews(self: *const PublicCatalog, output: []contract.ModelView, image_generation: bool, remembered: []const contract.RememberedReasoningEffort) []const contract.ModelView {
        var count: usize = 0;
        for (self.models[0..self.entryCount()]) |*storage| {
            if (image_generation and !storage.image_generation or !image_generation and !storage.dialogue) continue;
            output[count] = .{
                .id = storage.id.view(),
                .display_name = storage.display_name.view(),
                .metadata = storage.metadata,
                .reasoning_effort = reasoning: {
                    if (image_generation) break :reasoning null;
                    const selected = storage.reasoning.selected(contract.rememberedReasoningEffort(remembered, storage.id.view())) orelse break :reasoning null;
                    break :reasoning .{ .efforts = storage.reasoning.slice(), .selected = selected };
                },
                .vip_lock = storage.vip_lock,
            };
            count += 1;
        }
        return output[0..count];
    }
};

pub const TestSupport = if (builtin.is_test) struct {
    pub fn loadCatalogResponse(session: *CatalogSession, principal_ref: []const u8, access_token: []const u8, response_body: []const u8) !void {
        const Fake = struct {
            body: []const u8,
            fn perform(context: *anyopaque, _: transport_api.Request, output: []u8) transport_api.TransportError!transport_api.Response {
                const self: *@This() = @ptrCast(@alignCast(context));
                if (self.body.len > output.len) return error.ResponseTooLarge;
                @memcpy(output[0..self.body.len], self.body);
                return .{ .status = 200, .body = output[0..self.body.len] };
            }
        };
        var fake: Fake = .{ .body = response_body };
        try session.loadModels(.{ .context = &fake, .perform_fn = Fake.perform }, access_token, principal_ref, null);
    }

    pub fn replaceOwnedCatalog(
        session: *CatalogSession,
        account_id: []const u8,
        models: []const contract.ModelView,
    ) Error!void {
        session.reset();
        session.owner_account_id = try .init(account_id);
        for (models) |model| {
            // A view's efforts stand for the declaration, its selection for the default.
            var reasoning: contract.ReasoningEffortChoices = .{};
            if (model.reasoning_effort) |view| {
                for (view.efforts) |effort| {
                    reasoning.efforts[reasoning.len] = effort;
                    reasoning.len += 1;
                }
                reasoning.default_effort = view.selected;
            }
            session.models.append(session.allocator, .{
                .id = try .init(model.id),
                .display_name = try .optional(model.display_name),
                .metadata = model.metadata,
                .protocol = .anthropic_messages,
                .reasoning = reasoning,
                .vip_lock = model.vip_lock,
            }) catch return error.OutOfMemory;
        }
    }
} else struct {};

const ParsedModels = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(ModelEntry) = .empty,

    fn deinit(self: *ParsedModels) void {
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }
};

/// One bearer GET to the gateway, and the strict reading of its answer.
fn fetch(
    comptime Answer: type,
    comptime parse: fn (std.mem.Allocator, []const u8) Error!Answer,
    kind: transport_api.RequestKind,
    allocator: std.mem.Allocator,
    transport: transport_api.Transport,
    access_token: []const u8,
    principal: []const u8,
    control: ?transport_api.RequestControl,
    http: *contract.CatalogHttp,
) Error!Answer {
    const response_buffer = allocator.alloc(
        u8,
        Limits.response_bytes,
    ) catch return error.OutOfMemory;
    defer {
        std.crypto.secureZero(u8, response_buffer);
        allocator.free(response_buffer);
    }
    const response = transport.perform(.{
        .kind = kind,
        .principal = principal,
        .bearer = access_token,
        .control = if (control) |c| .{ .cancellation = c.cancellation, .deadline = c.deadline, .observation = http } else null,
    }, response_buffer) catch |err| return transportError(err);
    http.received(response.status, response.request_id);
    try requireSuccess(response.status);
    return parse(allocator, response.body);
}

/// What the gateway answered of one menu fact, once. A model it left out, or
/// said nothing usable of, is not in it; an answer of another shape is refused
/// whole.
pub fn MenuAnswer(comptime fact: contract.MenuFact) type {
    const Wire = switch (fact) {
        .load => LoadsWire,
        .ratio => RatiosWire,
    };
    return struct {
        arena: std.heap.ArenaAllocator,
        models: []const Model,

        const Self = @This();
        const Model = fact.Model();

        /// Asks with the token of this request, which is not kept.
        pub fn load(
            allocator: std.mem.Allocator,
            transport: transport_api.Transport,
            access_token: []const u8,
            principal: []const u8,
            control: ?transport_api.RequestControl,
            http: *contract.CatalogHttp,
        ) Error!Self {
            return fetch(Self, parse, Wire.kind, allocator, transport, access_token, principal, control, http);
        }

        pub fn deinit(self: *Self) void {
            self.arena.deinit();
            self.* = undefined;
        }

        fn parse(allocator: std.mem.Allocator, body: []const u8) Error!Self {
            var scratch = try JsonScratch.init(allocator, body);
            defer scratch.deinit();
            const entries = try (try scratch.parse(Wire, body)).entries();
            if (entries.len > contract.Limits.model_entries) return error.CatalogTooLarge;
            var arena = std.heap.ArenaAllocator.init(allocator);
            errdefer arena.deinit();
            const models = arena.allocator().alloc(Model, entries.len) catch return error.OutOfMemory;
            var count: usize = 0;
            for (entries, 0..) |entry, index| {
                const id = try ModelId.init(@field(entry, Wire.id_field));
                for (entries[0..index]) |existing| if (std.mem.eql(u8, @field(existing, Wire.id_field), id.view()))
                    return error.ProtocolInvalid;
                const owned = arena.allocator().dupe(u8, id.view()) catch return error.OutOfMemory;
                models[count] = entry.model(owned) orelse continue;
                count += 1;
            }
            return .{ .arena = arena, .models = models[0..count] };
        }
    };
}

const LoadsWire = struct {
    object: []const u8,
    data: []const Entry,

    const kind: transport_api.RequestKind = .model_load;
    const id_field = "model_id";

    fn entries(self: LoadsWire) Error![]const Entry {
        if (!std.mem.eql(u8, self.object, "list")) return error.ProtocolInvalid;
        return self.data;
    }

    const Entry = struct {
        model_id: []const u8,
        level: []const u8,

        /// A level this version does not know says nothing.
        fn model(self: Entry, owned_id: []const u8) ?contract.ModelLoad {
            return .{ .model_id = owned_id, .level = std.meta.stringToEnum(contract.ModelLoadLevel, self.level) orelse return null };
        }
    };
};

const RatiosWire = struct {
    models: []const Entry,

    const kind: transport_api.RequestKind = .model_ratios;
    const id_field = "id";

    fn entries(self: RatiosWire) Error![]const Entry {
        return self.models;
    }

    const Entry = struct {
        id: []const u8,
        ratio: std.json.Value = .null,

        /// Only a finite positive number is a ratio.
        fn model(self: Entry, owned_id: []const u8) ?contract.ModelRatio {
            const text = switch (self.ratio) {
                .number_string => |text| text,
                else => return null,
            };
            const ratio = std.fmt.parseFloat(f64, text) catch return null;
            if (!std.math.isFinite(ratio) or ratio <= 0) return null;
            return .{ .model_id = owned_id, .ratio = ratio };
        }
    };
};

const ModelsResponse = struct {
    object: []const u8,
    data: []const ModelWire,
    has_more: bool,
};

const ModelWire = struct {
    id: []const u8,
    object: []const u8,
    type: []const u8,
    display_name: ?[]const u8 = null,
    max_input_tokens: std.json.Value = .null,
    max_tokens: std.json.Value = .null,
    capabilities: ?ModelCapabilitiesWire = null,
    generation_limits: GenerationLimitsWire = .{},
    vip_locked: std.json.Value = .null,
    min_vip_level: std.json.Value = .null,

    /// `vip_locked` alone locks the model; the level only words it. What this
    /// version cannot read locks nothing: the gateway decides all the same.
    fn vipLock(self: ModelWire) ?contract.VipLock {
        if (self.vip_locked != .bool or !self.vip_locked.bool) return null;
        const text = switch (self.min_vip_level) {
            .number_string => |text| text,
            else => return .{},
        };
        for (text) |byte| if (!std.ascii.isDigit(byte)) return .{};
        const level = std.fmt.parseInt(u8, text, 10) catch return .{};
        return .{ .min_level = if (level == 0 or level > contract.VipLock.max_level) null else level };
    }
};

/// What a model can be asked to make, kept as its own bytes and decoded
/// apart: nothing in it can fail the list it came in.
const GenerationLimitsWire = struct {
    bytes: []const u8 = "null",

    pub fn jsonParse(_: std.mem.Allocator, source: anytype, _: std.json.ParseOptions) !GenerationLimitsWire {
        // Moves to where the value begins.
        _ = try source.peekNextTokenType();
        const start = source.cursor;
        try source.skipValue();
        return .{ .bytes = source.input[start..source.cursor] };
    }

    /// The fixed lengths when the model has some, else the range. Whatever
    /// cannot be read or makes no sense says nothing: the gateway decides.
    fn videoLengths(self: GenerationLimitsWire, allocator: std.mem.Allocator) Error!contract.VideoLengths {
        const unsaid: contract.VideoLengths = @splat(@splat(0));
        const parsed = std.json.parseFromSlice(struct {
            minSeconds: std.json.Value = .null,
            maxSeconds: std.json.Value = .null,
            durationSeconds: std.json.Value = .null,
        }, allocator, self.bytes, .{ .ignore_unknown_fields = true }) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else unsaid;
        defer parsed.deinit();
        var lengths = unsaid;
        const fixed: []const std.json.Value = switch (parsed.value.durationSeconds) {
            .null => &.{},
            .array => |values| values.items,
            else => return unsaid,
        };
        if (fixed.len > lengths.len) return unsaid;
        for (fixed, lengths[0..fixed.len]) |value, *length| length.* = @splat(seconds(value) orelse return unsaid);
        if (fixed.len > 0) return lengths;
        lengths[0] = .{ seconds(parsed.value.minSeconds) orelse return unsaid, seconds(parsed.value.maxSeconds) orelse return unsaid };
        return if (lengths[0][0] <= lengths[0][1]) lengths else unsaid;
    }

    fn seconds(value: std.json.Value) ?u16 {
        if (value != .integer or value.integer < 1) return null;
        return std.math.cast(u16, value.integer);
    }
};

const CapabilityWire = struct { supported: ?bool = null };

const ModelEndpointsWire = struct {
    messages: ?CapabilityWire = null,
    responses: ?CapabilityWire = null,
    chat_completions: ?CapabilityWire = null,
    images_generations: ?CapabilityWire = null,
    videos: ?CapabilityWire = null,
    audio_generations: ?CapabilityWire = null,
    embeddings: ?CapabilityWire = null,

    fn selectedProtocol(self: ModelEndpointsWire) ?contract.Protocol {
        if (supported(self.messages)) return .anthropic_messages;
        if (supported(self.responses)) return .openai_responses;
        if (supported(self.chat_completions)) return .openai_chat_completions;
        return null;
    }
};

/// Only `supported`, `efforts` and `default_effort` decide what a person may
/// choose; `disable` serves the auxiliary calls alone. The older Anthropic-style
/// `effort` and `thinking` declarations and the gateway's `translated` never
/// do.
const ReasoningWire = struct {
    supported: ?bool = null,
    efforts: ?[]const []const u8 = null,
    default_effort: ?[]const u8 = null,
    disable: ?struct {
        supported: ?bool = null,
        status: ?[]const u8 = null,
    } = null,

    fn choices(self: ReasoningWire) contract.ReasoningEffortChoices {
        return .fromDeclaration(self.supported, self.efforts orelse &.{}, self.default_effort);
    }
};

const ModelCapabilitiesWire = struct {
    endpoints: ?ModelEndpointsWire = null,
    input: ?struct {
        text: ?CapabilityWire = null,
        audio: ?CapabilityWire = null,
        video: ?CapabilityWire = null,
        image: ?CapabilityWire = null,
        pdf: ?CapabilityWire = null,
    } = null,
    output: ?struct {
        text: ?CapabilityWire = null,
        image: ?CapabilityWire = null,
        audio: ?CapabilityWire = null,
        video: ?CapabilityWire = null,
        embedding: ?CapabilityWire = null,
    } = null,
    batch: ?CapabilityWire = null,
    citations: ?CapabilityWire = null,
    code_execution: ?CapabilityWire = null,
    structured_outputs: ?CapabilityWire = null,
    reasoning: ?ReasoningWire = null,
    thinking: ?struct {
        supported: ?bool = null,
        types: ?struct {
            adaptive: ?CapabilityWire = null,
            enabled: ?CapabilityWire = null,
        } = null,
    } = null,
    effort: ?struct {
        supported: ?bool = null,
        low: ?CapabilityWire = null,
        medium: ?CapabilityWire = null,
        high: ?CapabilityWire = null,
        max: ?CapabilityWire = null,
    } = null,
    context_management: ?struct {
        supported: ?bool = null,
        clear_thinking_20251015: ?CapabilityWire = null,
        clear_tool_uses_20250919: ?CapabilityWire = null,
        compact_20260112: ?CapabilityWire = null,
    } = null,

    fn projection(self: ModelCapabilitiesWire) contract.ModelCapabilities {
        var result: contract.ModelCapabilities = .{
            .text_input = if (self.input) |input| supported(input.text) else false,
            .audio_input = if (self.input) |input| supported(input.audio) else false,
            .video_input = if (self.input) |input| supported(input.video) else false,
            .output = .{
                .text = if (self.output) |output| supported(output.text) else false,
                .image = if (self.output) |output| supported(output.image) else false,
                .audio = if (self.output) |output| supported(output.audio) else false,
                .video = if (self.output) |output| supported(output.video) else false,
                .embedding = if (self.output) |output| supported(output.embedding) else false,
            },
            .image_input = if (self.input) |input| supported(input.image) else false,
            .pdf_input = if (self.input) |input| supported(input.pdf) else false,
            .batch = supported(self.batch),
            .citations = supported(self.citations),
            .code_execution = supported(self.code_execution),
            .structured_outputs = supported(self.structured_outputs),
            .thinking = .{ .supported = false, .adaptive = false, .enabled = false },
            .effort = .{ .supported = false, .low = false, .medium = false, .high = false, .max = false },
            .context_management = .{
                .supported = false,
                .clear_thinking_20251015 = false,
                .clear_tool_uses_20250919 = false,
                .compact_20260112 = false,
            },
        };
        if (self.reasoning) |reasoning| if (reasoning.disable) |disable| {
            result.can_disable_reasoning = disable.supported == true and !std.mem.eql(u8, disable.status orelse "", "unknown");
        };
        if (self.thinking) |thinking| {
            result.thinking.supported = thinking.supported orelse false;
            if (thinking.types) |types| {
                result.thinking.adaptive = supported(types.adaptive);
                result.thinking.enabled = supported(types.enabled);
            }
        }
        if (self.effort) |effort| result.effort = .{
            .supported = effort.supported orelse false,
            .low = supported(effort.low),
            .medium = supported(effort.medium),
            .high = supported(effort.high),
            .max = supported(effort.max),
        };
        if (self.context_management) |context| result.context_management = .{
            .supported = context.supported orelse false,
            .clear_thinking_20251015 = supported(context.clear_thinking_20251015),
            .clear_tool_uses_20250919 = supported(context.clear_tool_uses_20250919),
            .compact_20260112 = supported(context.compact_20260112),
        };
        return result;
    }
};

fn supported(capability: ?CapabilityWire) bool {
    return if (capability) |value| value.supported orelse false else false;
}

fn tokenLimit(value: std.json.Value) Error!?u64 {
    const number = switch (value) {
        .null => return null,
        .number_string => |text| blk: {
            for (text) |byte| if (!std.ascii.isDigit(byte)) return error.ProtocolInvalid;
            break :blk std.fmt.parseInt(u64, text, 10) catch return error.ProtocolInvalid;
        },
        else => return error.ProtocolInvalid,
    };
    return if (number == 0) null else number;
}

fn parseModels(
    allocator: std.mem.Allocator,
    body: []const u8,
) Error!ParsedModels {
    var scratch = try JsonScratch.init(allocator, body);
    defer scratch.deinit();
    const response = try scratch.parse(ModelsResponse, body);
    if (!std.mem.eql(u8, response.object, "list") or
        response.has_more)
        return error.ProtocolInvalid;
    if (response.data.len > contract.Limits.model_entries)
        return error.CatalogTooLarge;

    var result: ParsedModels = .{ .allocator = allocator };
    errdefer result.deinit();
    for (response.data, 0..) |model, index| {
        if (!std.mem.eql(u8, model.object, "model") or
            !std.mem.eql(u8, model.type, "model"))
            return error.ProtocolInvalid;
        const id = try ModelId.init(model.id);
        for (response.data[0..index]) |existing| {
            if (std.mem.eql(u8, existing.id, id.view()))
                return error.ProtocolInvalid;
        }
        const capabilities: ModelCapabilitiesWire = model.capabilities orelse .{};
        var entry: ModelEntry = .{
            .id = id,
            .display_name = try .optional(model.display_name orelse ""),
            .metadata = .{
                .max_input_tokens = try tokenLimit(model.max_input_tokens),
                .max_output_tokens = try tokenLimit(model.max_tokens),
                .capabilities = capabilities.projection(),
            },
            .vip_lock = model.vipLock(),
        };
        // Endpoint declarations own both model purpose and execution protocol.
        // A dialogue endpoint does not admit a mixed media-generation model.
        const endpoints: ModelEndpointsWire = capabilities.endpoints orelse .{};
        entry.image_generation = supported(endpoints.images_generations);
        entry.video_generation = supported(endpoints.videos);
        if (entry.video_generation) entry.video_lengths = try model.generation_limits.videoLengths(allocator);
        entry.audio_generation = supported(endpoints.audio_generations);
        if (!entry.image_generation and !entry.video_generation and !entry.audio_generation) {
            entry.protocol = endpoints.selectedProtocol() orelse continue;
            if (capabilities.reasoning) |reasoning| entry.reasoning = reasoning.choices();
        }
        result.entries.append(allocator, entry) catch return error.OutOfMemory;
    }
    return result;
}

/// The bounded memory one gateway answer is decoded in. What it decodes is
/// lent until it goes.
const JsonScratch = struct {
    allocator: std.mem.Allocator,
    bytes: []u8,

    fn init(allocator: std.mem.Allocator, body: []const u8) Error!JsonScratch {
        if (body.len == 0 or body.len > Limits.response_bytes)
            return error.CatalogTooLarge;
        return .{
            .allocator = allocator,
            .bytes = allocator.alloc(u8, jsonScratchSize(body.len)) catch return error.OutOfMemory,
        };
    }

    fn parse(self: *JsonScratch, comptime T: type, body: []const u8) Error!T {
        var fba = std.heap.FixedBufferAllocator.init(self.bytes);
        return std.json.parseFromSliceLeaky(T, fba.allocator(), body, .{
            .ignore_unknown_fields = true,
            .parse_numbers = false,
            .max_value_len = contract.Limits.model_display_name_bytes,
            .allocate = .alloc_if_needed,
        }) catch |err| return parseError(err);
    }

    fn deinit(self: *JsonScratch) void {
        std.crypto.secureZero(u8, self.bytes);
        self.allocator.free(self.bytes);
        self.* = undefined;
    }
};

fn jsonScratchSize(body_len: usize) usize {
    const minimum = 64 * 1024;
    return @min(
        Limits.json_scratch_bytes,
        @max(minimum, body_len * 4),
    );
}

fn validHeaderCredential(value: []const u8) bool {
    if (value.len == 0 or
        value.len > contract.Limits.credential_bytes)
        return false;
    for (value) |byte| {
        if (byte < 0x21 or byte > 0x7e) return false;
    }
    return true;
}

fn requireSuccess(status: u16) Error!void {
    return switch (status) {
        200 => {},
        401 => error.Unauthorized,
        403 => error.Forbidden,
        429 => error.RateLimited,
        500...599 => error.ServiceUnavailable,
        else => error.ProtocolInvalid,
    };
}

fn transportError(err: transport_api.TransportError) Error {
    return switch (err) {
        error.NetworkFailed, error.NetworkNotSent => error.ServiceUnavailable,
        error.ResponseTooLarge => error.CatalogTooLarge,
        error.ProtocolFailed => error.ProtocolInvalid,
        error.Cancelled, error.CancelledNotSent => error.Cancelled,
        error.DeadlineExceeded, error.DeadlineExceededNotSent => error.DeadlineExceeded,
    };
}

fn parseError(err: anyerror) Error {
    return switch (err) {
        error.ValueTooLong => error.CatalogFieldTooLarge,
        error.OutOfMemory => error.CatalogTooLarge,
        else => error.ProtocolInvalid,
    };
}

const key_fixture =
    \\{"code":0,"message":"success","data":{"items":[{
    \\"id":325,"user_id":7,"key":"test-api-key-1234","name":"Prod",
    \\"group_id":11,"status":"active","ip_whitelist":null,
    \\"ip_blacklist":null,"last_used_at":"2026-07-20T00:00:00Z",
    \\"quota":100,"quota_used":1,"expires_at":null,
    \\"created_at":"2026-07-19T00:00:00Z",
    \\"updated_at":"2026-07-20T00:00:00Z",
    \\"rate_limit_5h":100,"rate_limit_1d":200,"rate_limit_7d":300,
    \\"usage_5h":1,"usage_1d":2,"usage_7d":3,
    \\"window_5h_start":null,"window_1d_start":null,
    \\"window_7d_start":null,"group":{"id":11,"name":"Group",
    \\"description":"","platform":"anthropic","rate_multiplier":1,
    \\"visibility":"public","is_exclusive":false,"status":"active",
    \\"image_price_1k":null,"image_price_2k":null,
    \\"image_price_4k":null,"sora_image_price_360":null,
    \\"sora_image_price_540":null,
    \\"sora_video_price_per_request":null,
    \\"sora_video_price_per_request_hd":null,
    \\"claude_code_only":false,"fallback_group_id":null,
    \\"fallback_group_id_on_invalid_request":null,
    \\"sora_storage_quota_bytes":0,"allow_messages_dispatch":false,
    \\"created_at":"2026-07-19T00:00:00Z",
    \\"updated_at":"2026-07-20T00:00:00Z"}}],
    \\"total":1,"page":1,"page_size":100,"pages":1}}
;

const model_fixture =
    \\{"object":"list","data":[{"id":"model-1","object":"model",
    \\"created":1,"owned_by":"Metask","type":"model",
    \\"display_name":"Model 1","created_at":"2026-07-20T00:00:00Z",
    \\"max_input_tokens":0,"max_tokens":0,"capabilities":{"endpoints":{"messages":{"supported":true}}}}],
    \\"first_id":"model-1","last_id":"model-1","has_more":false,
    \\"remaining":0,"unit":"model"}
;

const declared_model_fixture =
    \\{"object":"list","has_more":false,"data":[{
    \\"id":"model-1","object":"model","type":"model","display_name":"Model 1",
    \\"max_input_tokens":1048576,"max_tokens":64000,"capabilities":{"endpoints":{"messages":{"supported":true}},
    \\"input":{"image":{"supported":true},"pdf":{"supported":true}},
    \\"batch":{"supported":false},"citations":{"supported":false},
    \\"code_execution":{"supported":false},"structured_outputs":{"supported":true},
    \\"thinking":{"supported":true,"types":{"adaptive":{"supported":false},"enabled":{"supported":true}}},
    \\"effort":{"supported":false,"low":{"supported":false},"medium":{"supported":false},"high":{"supported":false},"max":{"supported":false}},
    \\"context_management":{"supported":true,"clear_thinking_20251015":{"supported":false},"clear_tool_uses_20250919":{"supported":false},"compact_20260112":{"supported":true}},
    \\"future_capability":{"supported":true}}}]}
;

test "model declarations survive owned catalog copies and never leak into a replacement" {
    const expected: contract.ModelMetadata = .{
        .max_input_tokens = 1048576,
        .max_output_tokens = 64000,
        .capabilities = .{
            .text_input = false,
            .audio_input = false,
            .video_input = false,
            .output = .{ .text = false, .image = false, .audio = false, .video = false, .embedding = false },
            .image_input = true,
            .pdf_input = true,
            .batch = false,
            .citations = false,
            .code_execution = false,
            .structured_outputs = true,
            .thinking = .{ .supported = true, .adaptive = false, .enabled = true },
            .effort = .{ .supported = false, .low = false, .medium = false, .high = false, .max = false },
            .context_management = .{
                .supported = true,
                .clear_thinking_20251015 = false,
                .clear_tool_uses_20250919 = false,
                .compact_20260112 = true,
            },
        },
    };
    var session = CatalogSession.init(std.testing.allocator);
    defer session.deinit();
    var parsed = try parseModels(std.testing.allocator, declared_model_fixture);
    session.models = parsed.entries;
    parsed.entries = .empty;
    var views: [contract.Limits.model_entries]contract.ModelView = undefined;
    try std.testing.expectEqualDeep(expected, session.writeModelViews(&views)[0].metadata);

    var committed: PublicCatalog = .{};
    committed.replaceFromSession(&session);
    session.reset();
    try std.testing.expectEqualDeep(expected, committed.modelViews(&.{})[0].metadata);

    parsed = try parseModels(std.testing.allocator, model_fixture);
    session.models.deinit(session.allocator);
    session.models = parsed.entries;
    parsed.entries = .empty;
    committed.replaceFromSession(&session);
    try std.testing.expectEqualDeep(contract.ModelMetadata{ .capabilities = (ModelCapabilitiesWire{}).projection() }, committed.modelViews(&.{})[0].metadata);
}

test "a Metask dialogue model offers the efforts its reasoning declaration names" {
    var session = CatalogSession.init(std.testing.allocator);
    defer session.deinit();
    // The 12-10 catalog's shapes. DeepSeek's older `effort` block says no
    // while `reasoning` names three: only `reasoning` counts.
    try TestSupport.loadCatalogResponse(&session, "principal", "synthetic-token",
        \\{"object":"list","has_more":false,"data":[
        \\{"id":"hy4","object":"model","type":"model","capabilities":{"endpoints":{"messages":{"supported":true}},"reasoning":{"supported":true,"efforts":["low","high"],"default_effort":"high","translated":true}}},
        \\{"id":"DeepSeek-V4.1-Flash-1017","object":"model","type":"model","capabilities":{"endpoints":{"chat_completions":{"supported":true}},"effort":{"supported":false},"thinking":{"supported":false},"reasoning":{"supported":true,"efforts":["low","high","max"],"default_effort":"high"}}},
        \\{"id":"kimi-k3.1-pro","object":"model","type":"model","capabilities":{"endpoints":{"messages":{"supported":true}},"reasoning":{"supported":true,"efforts":["low","high","max"],"default_effort":"max"}}},
        \\{"id":"glm-5.3","object":"model","type":"model","capabilities":{"endpoints":{"responses":{"supported":true}},"reasoning":{"supported":true,"disable":{"supported":false},"efforts":["low","high","max"],"default_effort":"max"}}},
        \\{"id":"no-default","object":"model","type":"model","capabilities":{"endpoints":{"messages":{"supported":true}},"reasoning":{"supported":true,"disable":{"supported":false},"efforts":["low","high","max"]}}},
        \\{"id":"off-by-default","object":"model","type":"model","capabilities":{"endpoints":{"messages":{"supported":true}},"reasoning":{"supported":true,"efforts":["low","medium","high"],"default_effort":"none"}}},
        \\{"id":"one-effort","object":"model","type":"model","capabilities":{"endpoints":{"messages":{"supported":true}},"reasoning":{"supported":true,"efforts":["none","high"],"default_effort":"high"}}},
        \\{"id":"undeclared","object":"model","type":"model","capabilities":{"endpoints":{"messages":{"supported":true}},"effort":{"supported":true,"low":{"supported":true},"high":{"supported":true}}}},
        \\{"id":"painter","object":"model","type":"model","capabilities":{"endpoints":{"images_generations":{"supported":true}},"reasoning":{"supported":true,"efforts":["low","high"]}}}]}
    );
    var public: PublicCatalog = .{};
    public.replaceFromSession(&session);
    const Expect = struct { id: []const u8, efforts: []const contract.ReasoningEffort, default: ?contract.ReasoningEffort };
    for ([_]Expect{
        .{ .id = "hy4", .efforts = &.{ .low, .high }, .default = .high },
        .{ .id = "DeepSeek-V4.1-Flash-1017", .efforts = &.{ .low, .high, .max }, .default = .high },
        .{ .id = "kimi-k3.1-pro", .efforts = &.{ .low, .high, .max }, .default = .max },
        .{ .id = "glm-5.3", .efforts = &.{ .low, .high, .max }, .default = .max },
        .{ .id = "no-default", .efforts = &.{ .low, .high, .max }, .default = null },
        .{ .id = "off-by-default", .efforts = &.{ .low, .medium, .high }, .default = null },
        .{ .id = "one-effort", .efforts = &.{}, .default = null },
        .{ .id = "undeclared", .efforts = &.{}, .default = null },
        .{ .id = "painter", .efforts = &.{}, .default = null },
        .{ .id = "missing", .efforts = &.{}, .default = null },
    }) |expect| {
        const choices = public.reasoningChoices(expect.id);
        try std.testing.expectEqualSlices(contract.ReasoningEffort, expect.efforts, choices.slice());
        try std.testing.expectEqual(expect.default, choices.default_effort);
    }

    const remembered = [_]contract.RememberedReasoningEffort{
        .{ .model_id = "kimi-k3.1-pro", .effort = .low },
        // Not offered by this model: it shows its default.
        .{ .model_id = "hy4", .effort = .max },
    };
    const views = public.modelViews(&remembered);
    try std.testing.expectEqual(@as(usize, 8), views.len);
    for (views) |view| {
        if (std.mem.eql(u8, view.id, "kimi-k3.1-pro")) {
            try std.testing.expectEqualSlices(contract.ReasoningEffort, &.{ .low, .high, .max }, view.reasoning_effort.?.efforts);
            try std.testing.expectEqual(contract.ReasoningEffort.low, view.reasoning_effort.?.selected);
        } else if (std.mem.eql(u8, view.id, "hy4") or std.mem.eql(u8, view.id, "no-default")) {
            try std.testing.expectEqual(contract.ReasoningEffort.high, view.reasoning_effort.?.selected);
        } else if (std.mem.eql(u8, view.id, "glm-5.3")) {
            try std.testing.expectEqual(contract.ReasoningEffort.max, view.reasoning_effort.?.selected);
        } else if (std.mem.eql(u8, view.id, "off-by-default")) {
            try std.testing.expectEqual(contract.ReasoningEffort.medium, view.reasoning_effort.?.selected);
        } else if (std.mem.eql(u8, view.id, "one-effort") or std.mem.eql(u8, view.id, "undeclared")) {
            try std.testing.expect(view.reasoning_effort == null);
        }
    }
    for (public.imageModelViews()) |view| try std.testing.expect(view.reasoning_effort == null);
}

test "Metask reasoning control requires an explicit known disable capability" {
    var session = CatalogSession.init(std.testing.allocator);
    defer session.deinit();
    try TestSupport.loadCatalogResponse(&session, "principal", "synthetic-token",
        \\{"object":"list","has_more":false,"data":[
        \\{"id":"yes","object":"model","type":"model","capabilities":{"endpoints":{"messages":{"supported":true}},"reasoning":{"disable":{"supported":true}}}},
        \\{"id":"no","object":"model","type":"model","capabilities":{"endpoints":{"messages":{"supported":true}},"reasoning":{"supported":true,"disable":{"supported":false}}}},
        \\{"id":"unknown","object":"model","type":"model","capabilities":{"endpoints":{"messages":{"supported":true}},"reasoning":{"disable":{"supported":true,"status":"unknown"}}}},
        \\{"id":"absent","object":"model","type":"model","capabilities":{"endpoints":{"messages":{"supported":true}}}}]}
    );
    try std.testing.expect(session.modelFacts("yes").can_disable_reasoning);
    for ([_][]const u8{ "no", "unknown", "absent" }) |id| {
        try std.testing.expect(session.hasModel(id));
        try std.testing.expect(!session.modelFacts(id).can_disable_reasoning);
    }
}

test "Metask capabilities default to unsupported without coercion" {
    const prefix = "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"m\",\"object\":\"model\",\"type\":\"model\"";
    const unsupported_metadata: contract.ModelMetadata = .{ .capabilities = (ModelCapabilitiesWire{}).projection() };
    const image_capabilities = blk: {
        var capabilities = (ModelCapabilitiesWire{}).projection();
        capabilities.image_input = true;
        break :blk capabilities;
    };
    const cases = [_]struct { fields: []const u8, expected: contract.ModelMetadata, eligible: bool = true }{
        .{ .fields = ",\"capabilities\":{\"endpoints\":{\"messages\":{\"supported\":true}}}", .expected = unsupported_metadata },
        .{ .fields = ",\"max_input_tokens\":null,\"max_tokens\":0,\"capabilities\":null", .expected = unsupported_metadata, .eligible = false },
        .{ .fields = ",\"capabilities\":{\"endpoints\":{\"messages\":{\"supported\":true}},\"input\":{\"image\":null,\"pdf\":{}},\"thinking\":{\"types\":null},\"effort\":null}", .expected = unsupported_metadata },
        .{ .fields = ",\"capabilities\":{\"endpoints\":{\"messages\":{\"supported\":true}},\"input\":{\"image\":{\"supported\":true},\"pdf\":{\"supported\":false}},\"batch\":{\"supported\":null}}", .expected = .{ .capabilities = image_capabilities } },
        .{ .fields = ",\"max_input_tokens\":18446744073709551615,\"max_tokens\":1,\"capabilities\":{\"endpoints\":{\"messages\":{\"supported\":true}}}", .expected = .{ .max_input_tokens = std.math.maxInt(u64), .max_output_tokens = 1, .capabilities = unsupported_metadata.capabilities } },
    };
    for (cases) |case| {
        const body = try std.fmt.allocPrint(std.testing.allocator, "{s}{s}}}]}}", .{ prefix, case.fields });
        defer std.testing.allocator.free(body);
        var models = try parseModels(std.testing.allocator, body);
        defer models.deinit();
        try std.testing.expectEqual(@as(usize, if (case.eligible) 1 else 0), models.entries.items.len);
        if (case.eligible) try std.testing.expectEqualDeep(case.expected, models.entries.items[0].metadata);
    }
    const invalid_fields = [_][]const u8{
        ",\"max_input_tokens\":\"1024\"",
        ",\"max_tokens\":-1",
        ",\"max_input_tokens\":-0",
        ",\"max_input_tokens\":1.5",
        ",\"max_tokens\":1e3",
        ",\"max_tokens\":18446744073709551616",
        ",\"max_tokens\":true",
        ",\"max_input_tokens\":{}",
        ",\"capabilities\":false",
        ",\"capabilities\":{\"input\":{\"image\":true}}",
        ",\"capabilities\":{\"input\":{\"pdf\":{\"supported\":1}}}",
        ",\"capabilities\":{\"thinking\":{\"types\":{\"adaptive\":{\"supported\":\"true\"}}}}",
        ",\"capabilities\":{\"effort\":{\"low\":{\"supported\":[]}}}",
        ",\"capabilities\":{\"context_management\":{\"compact_20260112\":{\"supported\":{}}}}",
    };
    for (invalid_fields) |fields| {
        const body = try std.fmt.allocPrint(std.testing.allocator, "{s}{s}}}]}}", .{ prefix, fields });
        defer std.testing.allocator.free(body);
        try std.testing.expectError(error.ProtocolInvalid, parseModels(std.testing.allocator, body));
    }
}

test "OAuth catalog issues independent Anthropic Messages candidates" {
    var session = CatalogSession.init(std.testing.allocator);
    defer session.deinit();
    session.owner_account_id = try .init("account-1");
    var models = try parseModels(std.testing.allocator, model_fixture);
    session.models = models.entries;
    models.entries = .empty;
    try std.testing.expectEqualStrings("model-1", session.firstModelId().?);
    var public_catalog: PublicCatalog = .{};
    public_catalog.replaceFromSession(&session);
    // The catalog keeps no token: each candidate is given the one of its moment.
    try std.testing.expectError(error.SourceCandidateInvalid, session.prepareSourceCandidate("model-1", 1, ""));

    var candidate = try session.prepareSourceCandidate("model-1", 1, "oauth-access");
    defer candidate.deinit();
    try std.testing.expectEqual(
        contract.Protocol.anthropic_messages,
        candidate.input().target.protocol,
    );
    try std.testing.expectEqualStrings(
        anthropic_messages_url,
        candidate.input().target.base_url,
    );
    try std.testing.expectEqualStrings(
        "oauth-access",
        candidate.input().api_key,
    );
    var second_candidate = try session.prepareSourceCandidate("model-1", 2, "oauth-access-renewed");
    defer second_candidate.deinit();
    try std.testing.expectEqualStrings(
        "oauth-access-renewed",
        second_candidate.input().api_key,
    );
    try std.testing.expectEqualStrings("oauth-access", candidate.input().api_key);
    session.reset();
    const public_models = public_catalog.modelViews(&.{});
    try std.testing.expectEqual(@as(usize, 1), public_models.len);
    try std.testing.expectEqualStrings("model-1", public_models[0].id);
}

test "catalog accepts additive model metadata" {
    const model_unknown = std.mem.replaceOwned(
        u8,
        std.testing.allocator,
        model_fixture,
        "\"object\":\"list\"",
        "\"object\":\"list\",\"metadata\":{\"revision\":2}",
    ) catch return error.SkipZigTest;
    defer std.testing.allocator.free(model_unknown);
    var additive_models = try parseModels(
        std.testing.allocator,
        model_unknown,
    );
    defer additive_models.deinit();
    try std.testing.expectEqual(
        @as(usize, 1),
        additive_models.entries.items.len,
    );
}

test "catalog request flow uses OAuth access token directly" {
    const Fake = struct {
        step: usize = 0,

        fn perform(
            context: *anyopaque,
            request: transport_api.Request,
            response_buffer: []u8,
        ) transport_api.TransportError!transport_api.Response {
            const self: *@This() = @ptrCast(@alignCast(context));
            const body = switch (self.step) {
                0 => blk: {
                    if (request.kind != .models or
                        !std.mem.eql(u8, request.bearer orelse "", "oauth-access"))
                        return error.ProtocolFailed;
                    break :blk model_fixture;
                },
                else => return error.ProtocolFailed,
            };
            if (body.len > response_buffer.len)
                return error.ResponseTooLarge;
            @memcpy(response_buffer[0..body.len], body);
            self.step += 1;
            return .{
                .status = 200,
                .body = response_buffer[0..body.len],
            };
        }
    };

    var fake: Fake = .{};
    var session = CatalogSession.init(std.testing.allocator);
    defer session.deinit();
    const transport: transport_api.Transport = .{
        .context = &fake,
        .perform_fn = Fake.perform,
    };
    try session.loadModels(
        transport,
        "oauth-access",
        "account-1",
        null,
    );
    try std.testing.expectEqualStrings(
        "account-1",
        session.ownerAccountId(),
    );
    try std.testing.expectEqual(@as(usize, 1), fake.step);
}

test "the models' load keeps the levels it knows and leaves every other model out" {
    var loads = try MenuAnswer(.load).parse(std.testing.allocator,
        \\{"object":"list","revision":2,"data":[
        \\{"model_id":"calm","level":"normal","sampled_at":"2026-12-23T01:16:13.000Z"},
        \\{"model_id":"busy","level":"busy","sampled_at":null},
        \\{"model_id":"new","level":"melting"},
        \\{"model_id":"full","level":"congested"},
        \\{"model_id":"back","level":"recovering","queue":{"depth":3}},
        \\{"model_id":"gone","level":"unavailable"}]}
    );
    defer loads.deinit();
    const expected = [_]contract.ModelLoad{
        .{ .model_id = "calm", .level = .normal },
        .{ .model_id = "busy", .level = .busy },
        .{ .model_id = "full", .level = .congested },
        .{ .model_id = "back", .level = .recovering },
        .{ .model_id = "gone", .level = .unavailable },
    };
    try std.testing.expectEqual(expected.len, loads.models.len);
    for (expected, loads.models) |want, got| {
        try std.testing.expectEqualStrings(want.model_id, got.model_id);
        try std.testing.expectEqual(want.level, got.level);
    }
    // No model has anything to say: an answer, not a failure.
    var empty = try MenuAnswer(.load).parse(std.testing.allocator, "{\"object\":\"list\",\"data\":[]}");
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.models.len);
}

test "a malformed or oversized load answer is refused whole" {
    for ([_][]const u8{
        "not json",
        "[]",
        "{\"object\":\"list\"}",
        "{\"object\":\"model\",\"data\":[]}",
        "{\"object\":\"list\",\"data\":{}}",
        "{\"object\":\"list\",\"data\":[{\"model_id\":\"a\"}]}",
        "{\"object\":\"list\",\"data\":[{\"level\":\"busy\"}]}",
        "{\"object\":\"list\",\"data\":[{\"model_id\":\"\",\"level\":\"busy\"}]}",
        "{\"object\":\"list\",\"data\":[{\"model_id\":\"a\",\"level\":3}]}",
        "{\"object\":\"list\",\"data\":[{\"model_id\":\"a\",\"level\":\"busy\"},{\"model_id\":\"a\",\"level\":\"normal\"}]}",
        "{\"error\":{\"code\":\"token_expired\",\"message\":\"expired\",\"type\":\"auth\"}}",
    }) |body| try std.testing.expectError(error.ProtocolInvalid, MenuAnswer(.load).parse(std.testing.allocator, body));
    try std.testing.expectError(error.CatalogFieldTooLarge, MenuAnswer(.load).parse(std.testing.allocator, "{\"object\":\"list\",\"data\":[{\"model_id\":\"" ++ "m" ** (contract.Limits.model_id_bytes + 1) ++ "\",\"level\":\"busy\"}]}"));
    var body: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer body.deinit();
    try body.writer.writeAll("{\"object\":\"list\",\"data\":[");
    for (0..contract.Limits.model_entries + 1) |index|
        try body.writer.print("{s}{{\"model_id\":\"m{d}\",\"level\":\"busy\"}}", .{ if (index == 0) "" else ",", index });
    try body.writer.writeAll("]}");
    try std.testing.expectError(error.CatalogTooLarge, MenuAnswer(.load).parse(std.testing.allocator, body.written()));
}

test "the models' ratios keep each finite positive number exactly and skip every other one" {
    var ratios = try MenuAnswer(.ratio).parse(std.testing.allocator,
        \\{"models":[
        \\{"id":"kimi-k3.1-pro","name":"kimi-k3.1-pro","ratio":1.19,"peak":null,"offpeak":null,"peak_hours":null},
        \\{"id":"small","name":"small","ratio":0.1,"peak":0.2,"offpeak":0.1,"peak_hours":[{"from":"09:00"}]},
        \\{"id":"finer","ratio":0.059},
        \\{"id":"zero","ratio":0},
        \\{"id":"negative","ratio":-1.5},
        \\{"id":"huge","ratio":1e999},
        \\{"id":"tiny","ratio":1e-999},
        \\{"id":"text","ratio":"1.19"},
        \\{"id":"none","ratio":null},
        \\{"id":"left-out"},
        \\{"id":"nested","ratio":{"now":2}},
        \\{"id":"glm-5.3","ratio":0.84}]}
    );
    defer ratios.deinit();
    const expected = [_]contract.ModelRatio{
        .{ .model_id = "kimi-k3.1-pro", .ratio = 1.19 },
        .{ .model_id = "small", .ratio = 0.1 },
        .{ .model_id = "finer", .ratio = 0.059 },
        .{ .model_id = "glm-5.3", .ratio = 0.84 },
    };
    try std.testing.expectEqual(expected.len, ratios.models.len);
    for (expected, ratios.models) |want, got| {
        try std.testing.expectEqualStrings(want.model_id, got.model_id);
        try std.testing.expectEqual(want.ratio, got.ratio);
    }
    var empty = try MenuAnswer(.ratio).parse(std.testing.allocator, "{\"models\":[]}");
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.models.len);
    for ([_][]const u8{
        "not json",
        "[]",
        "{}",
        "{\"models\":null}",
        "{\"models\":{}}",
        "{\"models\":[1.19]}",
        "{\"models\":[{\"ratio\":1.19}]}",
        "{\"models\":[{\"id\":\"\",\"ratio\":1.19}]}",
        "{\"models\":[{\"id\":\"a\",\"ratio\":1},{\"id\":\"a\",\"ratio\":2}]}",
        "{\"error\":{\"code\":\"ratios_unavailable\"}}",
    }) |body| try std.testing.expectError(error.ProtocolInvalid, MenuAnswer(.ratio).parse(std.testing.allocator, body));
}

test "a menu read is one request with the account's own token, and fails by what came back" {
    const Fake = struct {
        kind: transport_api.RequestKind,
        answer: transport_api.TransportError!u16,
        requests: usize = 0,

        fn perform(context: *anyopaque, request: transport_api.Request, output: []u8) transport_api.TransportError!transport_api.Response {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.requests += 1;
            if (request.kind != self.kind or !std.mem.eql(u8, request.bearer.?, "oauth-access") or !std.mem.eql(u8, request.principal.?, "account-1"))
                return error.ProtocolFailed;
            const body = if (self.kind == .model_load) "{\"object\":\"list\",\"data\":[{\"model_id\":\"a\",\"level\":\"busy\"}]}" else "{\"models\":[{\"id\":\"a\",\"ratio\":1.19}]}";
            @memcpy(output[0..body.len], body);
            return .{ .status = try self.answer, .body = output[0..body.len], .request_id = transport_api.RequestId.init("gw-menu") };
        }
    };
    for ([_]struct { transport_api.TransportError!u16, ?Error }{
        .{ 200, null },
        .{ 401, error.Unauthorized },
        .{ 403, error.Forbidden },
        .{ 404, error.ProtocolInvalid },
        .{ 429, error.RateLimited },
        .{ 503, error.ServiceUnavailable },
        .{ error.NetworkNotSent, error.ServiceUnavailable },
        .{ error.DeadlineExceeded, error.DeadlineExceeded },
        .{ error.ResponseTooLarge, error.CatalogTooLarge },
    }) |case| inline for (.{ .load, .ratio }, .{ .model_load, .model_ratios }) |fact, kind| {
        var fake: Fake = .{ .kind = kind, .answer = case[0] };
        var http: contract.CatalogHttp = .{};
        var result = MenuAnswer(fact).load(std.testing.allocator, .{ .context = &fake, .perform_fn = Fake.perform }, "oauth-access", "account-1", null, &http);
        if (case[1]) |expected| try std.testing.expectError(expected, result) else {
            var answer = try result;
            defer answer.deinit();
            try std.testing.expectEqualStrings("a", answer.models[0].model_id);
        }
        _ = &result;
        // Nothing is asked again here, whatever came back.
        try std.testing.expectEqual(@as(usize, 1), fake.requests);
        const status: ?u16 = case[0] catch null;
        try std.testing.expectEqual(status, http.http_status);
    };
}

test "one OAuth catalog request owns both purpose projections across reset and image-only replacement" {
    const mixed =
        \\{"object":"list","has_more":false,"data":[
        \\{"id":"image","object":"model","type":"model","display_name":"Image","max_tokens":42,"capabilities":{"endpoints":{"images_generations":{"supported":true}},"output":{"image":{"supported":false}}}},
        \\{"id":"mixed","object":"model","type":"model","capabilities":{"endpoints":{"messages":{"supported":true},"images_generations":{"supported":true},"videos":{"supported":true}}}},
        \\{"id":"chat","object":"model","type":"model","capabilities":{"endpoints":{"messages":{"supported":true},"responses":{"supported":true}}}},
        \\{"id":"video","object":"model","type":"model","capabilities":{"endpoints":{"videos":{"supported":true}}}},
        \\{"id":"audio","object":"model","type":"model","capabilities":{"endpoints":{"audio_generations":{"supported":true}},"output":{"audio":{"supported":true}}}},
        \\{"id":"no-endpoint","object":"model","type":"model","capabilities":{"output":{"image":{"supported":true},"audio":{"supported":true}}}}
        \\]}
    ;
    const image_only =
        \\{"object":"list","has_more":false,"data":[{"id":"new-image","object":"model","type":"model","capabilities":{"endpoints":{"images_generations":{"supported":true}}}}]}
    ;
    const Fake = struct {
        calls: usize = 0,
        body: []const u8,
        fn perform(context: *anyopaque, request: transport_api.Request, output: []u8) transport_api.TransportError!transport_api.Response {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (request.kind != .models or !std.mem.eql(u8, request.bearer orelse "", "catalog-only-secret")) return error.ProtocolFailed;
            self.calls += 1;
            if (self.body.len > output.len) return error.ResponseTooLarge;
            @memcpy(output[0..self.body.len], self.body);
            return .{ .status = 200, .body = output[0..self.body.len] };
        }
    };
    var fake: Fake = .{ .body = mixed };
    const transport: transport_api.Transport = .{ .context = &fake, .perform_fn = Fake.perform };
    var session = CatalogSession.init(std.testing.allocator);
    defer session.deinit();
    try session.loadModels(transport, "catalog-only-secret", "principal", null);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(@as(usize, 5), session.models.items.len);
    // The endpoint alone makes an audio model; what a model puts out does not.
    for ([_][]const u8{ "audio", "missing", "no-endpoint", "chat" }) |preferred|
        try std.testing.expectEqualStrings("audio", session.selectAudioModel(preferred).?);
    try std.testing.expect(!session.hasModel("audio"));
    try std.testing.expectError(error.ModelNotFound, session.prepareSourceCandidate("audio", 1, "catalog-only-secret"));
    try std.testing.expectEqualStrings("video", session.selectVideoModel("video").?);
    try std.testing.expectEqualStrings("mixed", session.selectVideoModel("missing").?);
    try std.testing.expectEqualStrings("chat", session.firstModelId().?);
    try std.testing.expectEqual(contract.Protocol.anthropic_messages, session.modelProtocol("chat").?);
    try std.testing.expect(!session.hasModel("image"));
    try std.testing.expectError(error.ModelNotFound, session.prepareSourceCandidate("image", 1, "catalog-only-secret"));
    try std.testing.expectEqualStrings("image", session.selectImageModel("image").?);
    try std.testing.expect(!std.mem.eql(u8, "chat", session.selectImageModel("chat").?));
    var image_storage: [contract.Limits.model_entries]contract.ModelView = undefined;
    try std.testing.expectEqual(@as(usize, 2), session.writeImageModelViews(&image_storage).len);
    try std.testing.expectEqual(@as(?u64, 42), image_storage[0].metadata.max_output_tokens);
    var public: PublicCatalog = .{};
    public.replaceFromSession(&session);
    session.reset();
    const images = public.imageModelViews();
    const dialogue = public.modelViews(&.{});
    try std.testing.expectEqual(@as(usize, 2), images.len);
    try std.testing.expectEqual(@as(usize, 1), dialogue.len);
    try std.testing.expectEqualStrings("image", images[0].id);
    try std.testing.expectEqualStrings("Image", images[0].display_name);
    try std.testing.expectEqualStrings("mixed", images[1].id);
    try std.testing.expectEqualStrings("chat", dialogue[0].id);
    try std.testing.expect(!public.hasModel("mixed"));
    try std.testing.expect(public.hasImageModel("mixed"));
    try std.testing.expect(!public.hasImageModel("no-endpoint"));
    try std.testing.expect(!public.hasImageModel("video"));
    try std.testing.expect(!public.hasModel("video"));
    try std.testing.expect(!public.hasModel("audio") and !public.hasImageModel("audio"));
    fake.body = image_only;
    try session.loadModels(transport, "catalog-only-secret", "principal", null);
    public.replaceFromSession(&session);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    try std.testing.expect(session.firstModelId() == null);
    try std.testing.expectEqual(@as(usize, 0), public.modelViews(&.{}).len);
    try std.testing.expectEqual(@as(usize, 1), public.image_model_count);
    try std.testing.expectEqualStrings("new-image", public.imageModelViews()[0].id);
    try std.testing.expect(!public.hasImageModel("mixed"));
    try std.testing.expect(!public.hasModel("chat"));
    try std.testing.expect(session.modelProtocol("new-image") == null);
    public.clear();
    try std.testing.expectEqual(@as(usize, 0), public.entryCount());
    try std.testing.expectEqual(@as(usize, 0), public.imageModelViews().len);
    try std.testing.expect(!public.hasImageModel("new-image"));
}

test "catalog enforces response and field bounds before publication" {
    const oversized = try std.testing.allocator.alloc(
        u8,
        Limits.response_bytes + 1,
    );
    defer std.testing.allocator.free(oversized);
    @memset(oversized, ' ');
    try std.testing.expectError(
        error.CatalogTooLarge,
        parseModels(std.testing.allocator, oversized),
    );
}

test "catalog status mapping is fail closed" {
    try requireSuccess(200);
    try std.testing.expectError(error.Unauthorized, requireSuccess(401));
    try std.testing.expectError(error.Forbidden, requireSuccess(403));
    // Neither says the login is gone: only Account may decide that. A
    // refused account is told as such, since asking again will not help.
    try std.testing.expectEqual(contract.ModelsError.catalog_unavailable, errorCode(error.Unauthorized));
    try std.testing.expectEqual(contract.ModelsError.account_suspended, errorCode(error.Forbidden));
    try std.testing.expectError(error.RateLimited, requireSuccess(429));
    try std.testing.expectError(
        error.ServiceUnavailable,
        requireSuccess(503),
    );
    try std.testing.expectError(error.ProtocolInvalid, requireSuccess(302));
}

test "empty catalog is a valid authoritative result" {
    var models = try parseModels(std.testing.allocator, "{\"object\":\"list\",\"has_more\":false,\"data\":[]}");
    defer models.deinit();
    try std.testing.expectEqual(@as(usize, 0), models.entries.items.len);
}

test "one catalog classifies image generation independently and preserves dialogue exclusions" {
    const cases = [_]struct { endpoints: []const u8, count: usize, images: usize = 0, video: bool = false, audio: bool = false }{
        .{ .endpoints = "{\"messages\":{\"supported\":true}}", .count = 1 },
        .{ .endpoints = "{\"messages\":{\"supported\":true},\"images_generations\":null,\"videos\":{}}", .count = 1 },
        .{ .endpoints = "{\"chat_completions\":{\"supported\":true},\"images_generations\":{\"supported\":null}}", .count = 1 },
        .{ .endpoints = "{\"responses\":{\"supported\":true},\"images_generations\":{\"supported\":false},\"videos\":{\"supported\":false}}", .count = 1 },
        .{ .endpoints = "{\"messages\":{\"supported\":true},\"images_generations\":{\"supported\":true}}", .count = 0, .images = 1 },
        .{ .endpoints = "{\"chat_completions\":{\"supported\":true},\"videos\":{\"supported\":true}}", .count = 0, .video = true },
        .{ .endpoints = "{\"responses\":{\"supported\":true},\"images_generations\":{\"supported\":true},\"videos\":{\"supported\":true}}", .count = 0, .images = 1 },
        .{ .endpoints = "{\"images_generations\":{\"supported\":true}}", .count = 0, .images = 1 },
        .{ .endpoints = "{\"images_generations\":{\"supported\":false}}", .count = 0 },
        .{ .endpoints = "{\"images_generations\":{\"status\":\"supported\"}}", .count = 0 },
        .{ .endpoints = "{\"videos\":{\"supported\":true}}", .count = 0, .video = true },
        .{ .endpoints = "{\"audio_generations\":{\"supported\":true}}", .count = 0, .audio = true },
        .{ .endpoints = "{\"chat_completions\":{\"supported\":true},\"audio_generations\":{\"supported\":true}}", .count = 0, .audio = true },
        .{ .endpoints = "{\"chat_completions\":{\"supported\":true},\"audio_generations\":{\"supported\":false}}", .count = 1 },
        .{ .endpoints = "{\"chat_completions\":{\"supported\":true},\"audio_generations\":null}", .count = 1 },
        .{ .endpoints = "{\"embeddings\":{\"supported\":true}}", .count = 0 },
    };
    for (cases) |case| {
        const body = try std.fmt.allocPrint(std.testing.allocator, "{{\"object\":\"list\",\"has_more\":false,\"data\":[{{\"id\":\"m\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{{\"endpoints\":{s}}}}}]}}", .{case.endpoints});
        defer std.testing.allocator.free(body);
        var parsed = try parseModels(std.testing.allocator, body);
        defer parsed.deinit();
        try std.testing.expectEqual(case.count + case.images + @intFromBool(case.video) + @intFromBool(case.audio), parsed.entries.items.len);
        var image_count: usize = 0;
        for (parsed.entries.items) |entry| {
            if (entry.image_generation) {
                try std.testing.expect(entry.protocol == null);
                image_count += 1;
            } else try std.testing.expect((entry.protocol == null) == (entry.video_generation or entry.audio_generation));
            try std.testing.expectEqual(case.audio, entry.audio_generation);
        }
        try std.testing.expectEqual(case.images, image_count);
    }
}

test "excluded media models cannot hide invalid catalog metadata or duplicate identity" {
    const cases = [_][]const u8{
        "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"media\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"images_generations\":{\"supported\":\"true\"}}}}]}",
        "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"media\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"videos\":true}}}]}",
        "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"media\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"audio_generations\":true}}}]}",
        "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"media\",\"object\":\"model\",\"type\":\"model\",\"max_tokens\":-1,\"capabilities\":{\"endpoints\":{\"images_generations\":{\"supported\":true}}}}]}",
        "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"media\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"images_generations\":{\"supported\":true}}}},{\"id\":\"media\",\"object\":\"model\",\"type\":\"model\"}]}",
    };
    for (cases) |body| {
        try std.testing.expectError(error.ProtocolInvalid, parseModels(std.testing.allocator, body));
    }
}

test "image endpoints exclude dialogue resolution and enter only the public image catalog" {
    var session = CatalogSession.init(std.testing.allocator);
    defer session.deinit();
    session.owner_account_id = try .init("account-1");
    var parsed = try parseModels(std.testing.allocator, "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"media\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"chat_completions\":{\"supported\":true},\"images_generations\":{\"supported\":true}}}},{\"id\":\"chat\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"messages\":{\"supported\":true}}}}]}");
    session.models = parsed.entries;
    parsed.entries = .empty;
    try std.testing.expect(!session.hasModel("media"));
    try std.testing.expectEqualStrings("media", session.selectImageModel("missing").?);
    try std.testing.expect(session.modelProtocol("media") == null);
    try std.testing.expectError(error.ModelNotFound, session.prepareSourceCandidate("media", 1, "oauth-access"));
    try std.testing.expectEqualStrings("chat", session.firstModelId().?);
    var catalog: PublicCatalog = .{};
    catalog.replaceFromSession(&session);
    try std.testing.expectEqual(@as(usize, 1), catalog.modelViews(&.{}).len);
    try std.testing.expectEqualStrings("chat", catalog.modelViews(&.{})[0].id);
    try std.testing.expectEqual(@as(usize, 1), catalog.imageModelViews().len);
    try std.testing.expectEqualStrings("media", catalog.imageModelViews()[0].id);
}

test "endpoint declarations choose a deterministic protocol with no implicit support" {
    const prefix = "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"model\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":";
    const cases = [_]struct { endpoints: []const u8, protocol: ?contract.Protocol }{
        .{ .endpoints = "null", .protocol = null },
        .{ .endpoints = "{}", .protocol = null },
        .{ .endpoints = "{\"messages\":null,\"responses\":{},\"chat_completions\":{\"supported\":null}}", .protocol = null },
        .{ .endpoints = "{\"messages\":{\"supported\":false,\"status\":\"unknown\"},\"responses\":{\"supported\":false},\"chat_completions\":{\"supported\":false}}", .protocol = null },
        .{ .endpoints = "{\"messages\":{\"supported\":true},\"responses\":{\"supported\":true},\"chat_completions\":{\"supported\":true}}", .protocol = .anthropic_messages },
        .{ .endpoints = "{\"responses\":{\"supported\":true},\"messages\":{\"supported\":false},\"chat_completions\":{\"supported\":true}}", .protocol = .openai_responses },
        .{ .endpoints = "{\"chat_completions\":{\"supported\":true},\"responses\":{\"supported\":false},\"messages\":{\"supported\":false}}", .protocol = .openai_chat_completions },
    };
    for (cases) |case| {
        const body = try std.mem.concat(std.testing.allocator, u8, &.{ prefix, case.endpoints, "}}]}" });
        defer std.testing.allocator.free(body);
        var parsed = try parseModels(std.testing.allocator, body);
        defer parsed.deinit();
        try std.testing.expectEqual(@as(usize, if (case.protocol != null) 1 else 0), parsed.entries.items.len);
        if (case.protocol) |protocol| {
            var session = CatalogSession.init(std.testing.allocator);
            defer session.deinit();
            session.models = parsed.entries;
            parsed.entries = .empty;
            session.owner_account_id = try .init("principal");
            try std.testing.expectEqual(protocol, session.modelProtocol("model").?);
            var candidate = try session.prepareSourceCandidate("model", 17, "oauth-access");
            defer candidate.deinit();
            try std.testing.expectEqual(protocol, candidate.input().target.protocol);
            try std.testing.expectEqualStrings(contract.metaskEndpoint(protocol).?, candidate.input().target.base_url);
            try contract.validateMetaskSourceCandidate(candidate.input());
        }
    }
    var missing = try parseModels(std.testing.allocator, "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"model\",\"object\":\"model\",\"type\":\"model\"}]}");
    defer missing.deinit();
    try std.testing.expectEqual(@as(usize, 0), missing.entries.items.len);
}

test "invalid endpoint supported declarations reject the whole response" {
    const prefix = "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"model\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":";
    for ([_][]const u8{ "true", "{\"messages\":true}", "{\"responses\":{\"supported\":\"true\"}}", "{\"chat_completions\":{\"supported\":1}}" }) |endpoints| {
        const body = try std.mem.concat(std.testing.allocator, u8, &.{ prefix, endpoints, "}}]}" });
        defer std.testing.allocator.free(body);
        try std.testing.expectError(error.ProtocolInvalid, parseModels(std.testing.allocator, body));
    }
}

test "only endpoints decide admission despite redundant output declarations" {
    const cases = [_]struct { body: []const u8, count: usize }{
        .{ .body = "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"media\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"messages\":{\"supported\":true}},\"image_output\":{\"supported\":true},\"video_output\":{\"supported\":true},\"output\":{\"image\":{\"supported\":true},\"video\":{\"supported\":true}}}}]}", .count = 1 },
        .{ .body = "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"media\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"chat_completions\":{\"supported\":true,\"input\":[\"image\"],\"output\":[\"image\",\"video\"]}},\"image_input\":{\"supported\":true}}}]}", .count = 1 },
        .{ .body = "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"media\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"messages\":{\"supported\":true},\"images_generations\":{\"supported\":true}},\"image_output\":{\"supported\":false},\"output\":{\"image\":{\"supported\":false}}}}]}", .count = 0 },
        .{ .body = "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"media\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"image_output\":{\"supported\":false},\"text_output\":{\"supported\":true},\"output\":{\"text\":{\"supported\":true}}}}]}", .count = 0 },
    };
    for (cases) |case| {
        var parsed = try parseModels(std.testing.allocator, case.body);
        defer parsed.deinit();
        var conversation_count: usize = 0;
        for (parsed.entries.items) |entry| if (entry.protocol != null) {
            conversation_count += 1;
        };
        try std.testing.expectEqual(case.count, conversation_count);
    }
}

test "input image and pdf declarations are authoritative without legacy or document fallback" {
    const cases = [_]struct { body: []const u8, image: bool, pdf: bool }{
        .{ .body = "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"m\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"messages\":{\"supported\":true}}}}]}", .image = false, .pdf = false },
        .{ .body = "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"m\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"input\":null,\"endpoints\":{\"messages\":{\"supported\":true}}}}]}", .image = false, .pdf = false },
        .{ .body = "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"m\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"input\":{},\"endpoints\":{\"messages\":{\"supported\":true}}}}]}", .image = false, .pdf = false },
        .{ .body = "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"m\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"input\":{\"image\":null,\"pdf\":{\"supported\":null}},\"endpoints\":{\"messages\":{\"supported\":true}}}}]}", .image = false, .pdf = false },
        .{ .body = "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"m\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"input\":{\"image\":{\"supported\":true},\"pdf\":{\"supported\":true}},\"image_input\":{\"supported\":false},\"pdf_input\":{\"supported\":false},\"endpoints\":{\"messages\":{\"supported\":true}}}}]}", .image = true, .pdf = true },
        .{ .body = "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"m\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"input\":{\"image\":{\"supported\":false},\"pdf\":{\"supported\":false},\"document\":{\"supported\":true}},\"image_input\":{\"supported\":true},\"pdf_input\":{\"supported\":true},\"endpoints\":{\"messages\":{\"supported\":true}}}}]}", .image = false, .pdf = false },
        .{ .body = "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"m\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"input\":{\"image\":{\"supported\":true},\"document\":{\"supported\":true}},\"pdf_input\":{\"supported\":true},\"limits\":{\"document\":{\"formats\":[\"application/pdf\"]}},\"endpoints\":{\"messages\":{\"supported\":true}}}}]}", .image = true, .pdf = false },
        .{ .body = "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"m\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"image_input\":{\"supported\":true},\"pdf_input\":{\"supported\":true},\"endpoints\":{\"messages\":{\"supported\":true}}}}]}", .image = false, .pdf = false },
        .{ .body = "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"m\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"messages\":{\"supported\":true,\"input\":[\"image\",\"pdf\"]}}}}]}", .image = false, .pdf = false },
    };
    for (cases) |case| {
        var parsed = try parseModels(std.testing.allocator, case.body);
        defer parsed.deinit();
        try std.testing.expectEqual(@as(usize, 1), parsed.entries.items.len);
        const caps = parsed.entries.items[0].metadata.capabilities;
        try std.testing.expectEqual(@as(?bool, case.image), caps.image_input);
        try std.testing.expectEqual(@as(?bool, case.pdf), caps.pdf_input);
    }
}

test "input declarations reject malformed known fields" {
    const inputs = [_][]const u8{
        "true",
        "[]",
        "{\"image\":false}",
        "{\"image\":{\"supported\":1}}",
        "{\"pdf\":true}",
        "{\"pdf\":{\"supported\":\"true\"}}",
        "{\"pdf\":{\"supported\":[]}}",
    };
    for (inputs) |input| {
        const body = try std.fmt.allocPrint(std.testing.allocator, "{{\"object\":\"list\",\"has_more\":false,\"data\":[{{\"id\":\"m\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{{\"input\":{s},\"endpoints\":{{\"messages\":{{\"supported\":true}}}}}}}}]}}", .{input});
        defer std.testing.allocator.free(body);
        try std.testing.expectError(error.ProtocolInvalid, parseModels(std.testing.allocator, body));
    }
}

test "all global input and output supported declarations use exact booleans" {
    inline for (.{ "input", "output" }) |direction| {
        inline for (if (comptime std.mem.eql(u8, direction, "input")) .{ "text", "image", "pdf", "audio", "video" } else .{ "text", "image", "audio", "video", "embedding" }) |kind| {
            inline for (.{ "true", "false", "null" }) |flag| {
                const body = "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"m\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"messages\":{\"supported\":true}},\"" ++ direction ++ "\":{\"" ++ kind ++ "\":{\"supported\":" ++ flag ++ "}}}}]}";
                var parsed = try parseModels(std.testing.allocator, body);
                defer parsed.deinit();
                const caps = parsed.entries.items[0].metadata.capabilities;
                const actual = if (comptime std.mem.eql(u8, direction, "input")) @field(caps, kind ++ "_input") else @field(caps.output, kind);
                try std.testing.expectEqual(@as(?bool, std.mem.eql(u8, flag, "true")), actual);
            }
            inline for (.{ "1", "\"true\"", "[]", "{}" }) |flag| {
                const body = "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"m\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"" ++ direction ++ "\":{\"" ++ kind ++ "\":{\"supported\":" ++ flag ++ "}}}}]}";
                try std.testing.expectError(error.ProtocolInvalid, parseModels(std.testing.allocator, body));
            }
        }
    }
}

test "root tokens and full modalities survive catalog ownership and authoritative replacement" {
    const body =
        \\{"object":"list","has_more":false,"data":[{"id":"m","object":"model","type":"model",
        \\"max_input_tokens":1000000,"max_tokens":131072,"capabilities":{"endpoints":{"responses":{"supported":true}},
        \\"input":{"text":{"supported":true},"image":{"supported":true},"pdf":{"supported":true},"audio":{"supported":true},"video":{"supported":true}},
        \\"output":{"text":{"supported":true},"image":{"supported":true},"audio":{"supported":true},"video":{"supported":true},"embedding":{"supported":true}},
        \\"limits":{"max_input_tokens":1,"max_output_tokens":2}}}]}
    ;
    var session = CatalogSession.init(std.testing.allocator);
    defer session.deinit();
    const catalog = try std.testing.allocator.create(PublicCatalog);
    defer std.testing.allocator.destroy(catalog);
    catalog.* = .{};
    try TestSupport.loadCatalogResponse(&session, "principal", "access", body);
    catalog.replaceFromSession(&session);
    session.reset();
    const metadata = catalog.modelViews(&.{})[0].metadata;
    try std.testing.expectEqual(@as(?u64, 1000000), metadata.max_input_tokens);
    try std.testing.expectEqual(@as(?u64, 131072), metadata.max_output_tokens);
    inline for (.{ "text", "image", "pdf", "audio", "video" }) |kind|
        try std.testing.expectEqual(@as(?bool, true), @field(metadata.capabilities, kind ++ "_input"));
    inline for (.{ "text", "image", "audio", "video", "embedding" }) |kind|
        try std.testing.expectEqual(@as(?bool, true), @field(metadata.capabilities.output, kind));
    try TestSupport.loadCatalogResponse(&session, "principal", "access", model_fixture);
    catalog.replaceFromSession(&session);
    try std.testing.expectEqualDeep(contract.ModelMetadata{ .capabilities = (ModelCapabilitiesWire{}).projection() }, catalog.modelViews(&.{})[0].metadata);
}

test "root token fields are authoritative and nested limits are ignored" {
    const cases = [_]struct { root: []const u8, limits: []const u8, input: ?u64 = null, output: ?u64 = null }{
        .{ .root = ",\"max_input_tokens\":12,\"max_tokens\":34", .limits = "{\"max_input_tokens\":56,\"max_output_tokens\":78}", .input = 12, .output = 34 },
        .{ .root = "", .limits = "{\"max_input_tokens\":56,\"max_output_tokens\":78}" },
        .{ .root = ",\"max_input_tokens\":null,\"max_tokens\":0", .limits = "{\"max_input_tokens\":56,\"max_output_tokens\":78}" },
        .{ .root = ",\"max_input_tokens\":12,\"max_tokens\":34", .limits = "false", .input = 12, .output = 34 },
        .{ .root = ",\"max_input_tokens\":12,\"max_tokens\":34", .limits = "{\"max_input_tokens\":-1,\"image\":{\"formats\":[1]}}", .input = 12, .output = 34 },
    };
    for (cases) |case| {
        const body = try std.fmt.allocPrint(std.testing.allocator, "{{\"object\":\"list\",\"has_more\":false,\"data\":[{{\"id\":\"m\",\"object\":\"model\",\"type\":\"model\"{s},\"capabilities\":{{\"limits\":{s},\"endpoints\":{{\"messages\":{{\"supported\":true}}}}}}}}]}}", .{ case.root, case.limits });
        defer std.testing.allocator.free(body);
        var parsed = try parseModels(std.testing.allocator, body);
        defer parsed.deinit();
        try std.testing.expectEqual(case.input, parsed.entries.items[0].metadata.max_input_tokens);
        try std.testing.expectEqual(case.output, parsed.entries.items[0].metadata.max_output_tokens);
    }
}

test "Metask model declarations freeze the exact execution route and survive ownership transfers" {
    var session = CatalogSession.init(std.testing.allocator);
    defer session.deinit();
    try TestSupport.loadCatalogResponse(&session, "principal", "synthetic-token",
        \\{"object":"list","has_more":false,"data":[
        \\{"id":"glm-5.3-flash","object":"model","type":"model","max_input_tokens":1048576,"max_tokens":64000,"capabilities":{"endpoints":{"messages":{"supported":true}},"input":{"image":{"supported":true}},"reasoning":{"supported":true,"efforts":["high","low","max"],"default_effort":"max"}}},
        \\{"id":"text-model","object":"model","type":"model","capabilities":{"endpoints":{"messages":{"supported":true}},"input":{"image":{"supported":false}}}},
        \\{"id":"other-route","object":"model","type":"model","max_input_tokens":200000,"capabilities":{"endpoints":{"responses":{"supported":true}},"input":{"image":{"supported":true}}}},
        \\{"id":"image-model","object":"model","type":"model","capabilities":{"endpoints":{"images_generations":{"supported":true}},"input":{"image":{"supported":true}}}}
        \\]}
    );
    var candidate = try session.prepareSourceCandidate("glm-5.3-flash", 1, "synthetic-token");
    defer candidate.deinit();
    var moved = candidate.take();
    defer moved.deinit();
    var config = try moved.intoConfig(3);
    defer config.deinit();
    var owned = config.take();
    defer owned.deinit();
    try std.testing.expectEqualDeep(session.modelFacts("glm-5.3-flash"), owned.input().target.declared());
    session.reset();
    const declarations = owned.input().target.model_declarations;
    try std.testing.expectEqual(@as(usize, 2), declarations.len);
    try std.testing.expectEqualStrings("glm-5.3-flash", declarations[0].model);
    try std.testing.expectEqualDeep(contract.ModelFacts{ .lowest_effort = .low, .image_input = true, .max_input_tokens = 1_048_576, .max_output_tokens = 64_000 }, declarations[0].facts);
    try std.testing.expectEqualStrings("text-model", declarations[1].model);
    try std.testing.expectEqualDeep(contract.ModelFacts{ .image_input = false }, declarations[1].facts);
}

test "a display name carrying the token it was loaded with is dropped at load" {
    var session = CatalogSession.init(std.testing.allocator);
    defer session.deinit();
    try TestSupport.loadCatalogResponse(&session, "principal", "synthetic-token-1234",
        \\{"object":"list","has_more":false,"data":[
        \\{"id":"echo","object":"model","type":"model","display_name":"Echo synthetic-token-1234","capabilities":{"endpoints":{"messages":{"supported":true}}}},
        \\{"id":"plain","object":"model","type":"model","display_name":"Plain","capabilities":{"endpoints":{"messages":{"supported":true}}}}
        \\]}
    );
    try std.testing.expectEqualStrings("", session.preferenceDisplayName("echo"));
    try std.testing.expectEqualStrings("Plain", session.preferenceDisplayName("plain"));
    var views: [contract.Limits.model_entries]contract.ModelView = undefined;
    for (session.writeModelViews(&views)) |view|
        try std.testing.expect(std.mem.indexOf(u8, view.display_name, "synthetic-token-1234") == null);
}

test "catalog content is the same models with the same declarations, in any order" {
    const base =
        \\{"object":"list","has_more":false,"data":[
        \\{"id":"a","object":"model","type":"model","display_name":"A","max_tokens":10,"capabilities":{"endpoints":{"messages":{"supported":true}},"input":{"image":{"supported":true}}}},
        \\{"id":"b","object":"model","type":"model","display_name":"B","capabilities":{"endpoints":{"images_generations":{"supported":true}}}}
        \\]}
    ;
    const reordered =
        \\{"object":"list","has_more":false,"data":[
        \\{"id":"b","object":"model","type":"model","display_name":"B","capabilities":{"endpoints":{"images_generations":{"supported":true}}}},
        \\{"id":"a","object":"model","type":"model","display_name":"A","max_tokens":10,"capabilities":{"endpoints":{"messages":{"supported":true}},"input":{"image":{"supported":true}}}}
        \\]}
    ;
    const changes = [_][]const u8{
        // A display name.
        \\{"object":"list","has_more":false,"data":[
        \\{"id":"a","object":"model","type":"model","display_name":"A2","max_tokens":10,"capabilities":{"endpoints":{"messages":{"supported":true}},"input":{"image":{"supported":true}}}},
        \\{"id":"b","object":"model","type":"model","display_name":"B","capabilities":{"endpoints":{"images_generations":{"supported":true}}}}
        \\]}
        ,
        // A token limit.
        \\{"object":"list","has_more":false,"data":[
        \\{"id":"a","object":"model","type":"model","display_name":"A","max_tokens":11,"capabilities":{"endpoints":{"messages":{"supported":true}},"input":{"image":{"supported":true}}}},
        \\{"id":"b","object":"model","type":"model","display_name":"B","capabilities":{"endpoints":{"images_generations":{"supported":true}}}}
        \\]}
        ,
        // A capability.
        \\{"object":"list","has_more":false,"data":[
        \\{"id":"a","object":"model","type":"model","display_name":"A","max_tokens":10,"capabilities":{"endpoints":{"messages":{"supported":true}},"input":{"image":{"supported":false}}}},
        \\{"id":"b","object":"model","type":"model","display_name":"B","capabilities":{"endpoints":{"images_generations":{"supported":true}}}}
        \\]}
        ,
        // A protocol.
        \\{"object":"list","has_more":false,"data":[
        \\{"id":"a","object":"model","type":"model","display_name":"A","max_tokens":10,"capabilities":{"endpoints":{"responses":{"supported":true}},"input":{"image":{"supported":true}}}},
        \\{"id":"b","object":"model","type":"model","display_name":"B","capabilities":{"endpoints":{"images_generations":{"supported":true}}}}
        \\]}
        ,
        // A model the account may not use any more.
        \\{"object":"list","has_more":false,"data":[
        \\{"id":"a","object":"model","type":"model","display_name":"A","max_tokens":10,"min_vip_level":3,"vip_locked":true,"capabilities":{"endpoints":{"messages":{"supported":true}},"input":{"image":{"supported":true}}}},
        \\{"id":"b","object":"model","type":"model","display_name":"B","capabilities":{"endpoints":{"images_generations":{"supported":true}}}}
        \\]}
        ,
        // A model gone.
        \\{"object":"list","has_more":false,"data":[
        \\{"id":"a","object":"model","type":"model","display_name":"A","max_tokens":10,"capabilities":{"endpoints":{"messages":{"supported":true}},"input":{"image":{"supported":true}}}}
        \\]}
        ,
        // A model in its place.
        \\{"object":"list","has_more":false,"data":[
        \\{"id":"a","object":"model","type":"model","display_name":"A","max_tokens":10,"capabilities":{"endpoints":{"messages":{"supported":true}},"input":{"image":{"supported":true}}}},
        \\{"id":"c","object":"model","type":"model","display_name":"B","capabilities":{"endpoints":{"images_generations":{"supported":true}}}}
        \\]}
        ,
    };
    var current = CatalogSession.init(std.testing.allocator);
    defer current.deinit();
    try TestSupport.loadCatalogResponse(&current, "principal", "token", base);
    var other = CatalogSession.init(std.testing.allocator);
    defer other.deinit();
    try TestSupport.loadCatalogResponse(&other, "principal", "token", base);
    try std.testing.expect(current.sameContent(&other));
    try TestSupport.loadCatalogResponse(&other, "principal", "token", reordered);
    try std.testing.expect(current.sameContent(&other));
    for (changes) |body| {
        try TestSupport.loadCatalogResponse(&other, "principal", "token", body);
        try std.testing.expect(!current.sameContent(&other));
        try std.testing.expect(!other.sameContent(&current));
    }
}

test "a video model's lengths are read apart: whatever they are, the rest of the list stands" {
    const Case = struct { limits: []const u8, lengths: []const [2]u16 };
    for ([_]Case{
        .{ .limits = "", .lengths = &.{} },
        .{ .limits = "{\"minSeconds\":4,\"maxSeconds\":15}", .lengths = &.{.{ 4, 15 }} },
        .{ .limits = " { \"maxSeconds\" : 8 , \"minSeconds\" : 8 , \"resolutions\" : [\"720p\"] } ", .lengths = &.{.{ 8, 8 }} },
        // Fixed lengths go before the range.
        .{ .limits = "{\"minSeconds\":5,\"maxSeconds\":10,\"durationSeconds\":[5,10]}", .lengths = &.{ .{ 5, 5 }, .{ 10, 10 } } },
        .{ .limits = "{\"minSeconds\":5,\"maxSeconds\":10,\"durationSeconds\":[]}", .lengths = &.{.{ 5, 10 }} },
        // Nothing that can be used.
        .{ .limits = "null", .lengths = &.{} },
        .{ .limits = "{}", .lengths = &.{} },
        .{ .limits = "[4,15]", .lengths = &.{} },
        .{ .limits = "\"4-15\"", .lengths = &.{} },
        .{ .limits = "{\"minSeconds\":4}", .lengths = &.{} },
        .{ .limits = "{\"minSeconds\":\"4\",\"maxSeconds\":15}", .lengths = &.{} },
        .{ .limits = "{\"minSeconds\":4.5,\"maxSeconds\":15}", .lengths = &.{} },
        .{ .limits = "{\"minSeconds\":15,\"maxSeconds\":4}", .lengths = &.{} },
        .{ .limits = "{\"minSeconds\":0,\"maxSeconds\":15}", .lengths = &.{} },
        .{ .limits = "{\"minSeconds\":-4,\"maxSeconds\":99999999999999999999}", .lengths = &.{} },
        .{ .limits = "{\"minSeconds\":4,\"minSeconds\":4,\"maxSeconds\":15}", .lengths = &.{} },
        .{ .limits = "{\"minSeconds\":4,\"maxSeconds\":15,\"durationSeconds\":5}", .lengths = &.{} },
        .{ .limits = "{\"durationSeconds\":[5,\"10\"]}", .lengths = &.{} },
        .{ .limits = "{\"durationSeconds\":[5,0]}", .lengths = &.{} },
        .{ .limits = "{\"durationSeconds\":[" ++ "5," ** 32 ++ "5]}", .lengths = &.{} },
        // Longer than any value the list itself takes.
        .{ .limits = "\"" ++ "9" ** 4096 ++ "\"", .lengths = &.{} },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.limits});
        const field = if (case.limits.len == 0) "" else ",\"generation_limits\":";
        const body = try std.fmt.allocPrint(std.testing.allocator,
            \\{{"object":"list","has_more":false,"data":[
            \\{{"id":"chat","object":"model","type":"model","capabilities":{{"endpoints":{{"messages":{{"supported":true}}}}}}{0s}{1s}}},
            \\{{"id":"clip","object":"model","type":"model"{0s}{1s},"capabilities":{{"endpoints":{{"videos":{{"supported":true}}}}}}}},
            \\{{"id":"plain","object":"model","type":"model","capabilities":{{"endpoints":{{"videos":{{"supported":true}}}}}}}}
            \\]}}
        , .{ field, case.limits });
        defer std.testing.allocator.free(body);
        var session = CatalogSession.init(std.testing.allocator);
        defer session.deinit();
        try TestSupport.loadCatalogResponse(&session, "principal", "token", body);
        try std.testing.expectEqual(@as(usize, 3), session.models.items.len);
        try std.testing.expectEqualStrings("clip", session.selectVideoModel("clip").?);
        try std.testing.expect(session.hasModel("chat"));
        var lengths: contract.VideoLengths = @splat(@splat(0));
        // They are a video model's alone.
        try std.testing.expectEqual(lengths, session.videoLengths("chat"));
        try std.testing.expectEqual(lengths, session.videoLengths("plain"));
        @memcpy(lengths[0..case.lengths.len], case.lengths);
        try std.testing.expectEqual(lengths, session.videoLengths("clip"));
    }
}

test "a model is locked by vip_locked alone, and its level only words it" {
    const Case = struct { fields: []const u8, lock: ?contract.VipLock };
    for ([_]Case{
        // An answer from before the VIP levels, and one that locks nothing.
        .{ .fields = "", .lock = null },
        .{ .fields = ",\"min_vip_level\":null,\"vip_locked\":false", .lock = null },
        .{ .fields = ",\"min_vip_level\":3,\"vip_locked\":false", .lock = null },
        .{ .fields = ",\"min_vip_level\":3", .lock = null },
        .{ .fields = ",\"min_vip_level\":1,\"vip_locked\":true", .lock = .{ .min_level = 1 } },
        .{ .fields = ",\"min_vip_level\":5,\"vip_locked\":true", .lock = .{ .min_level = 5 } },
        // Locked, with no level to name.
        .{ .fields = ",\"vip_locked\":true", .lock = .{} },
        .{ .fields = ",\"min_vip_level\":null,\"vip_locked\":true", .lock = .{} },
        .{ .fields = ",\"min_vip_level\":0,\"vip_locked\":true", .lock = .{} },
        .{ .fields = ",\"min_vip_level\":-3,\"vip_locked\":true", .lock = .{} },
        .{ .fields = ",\"min_vip_level\":2.5,\"vip_locked\":true", .lock = .{} },
        .{ .fields = ",\"min_vip_level\":\"3\",\"vip_locked\":true", .lock = .{} },
        .{ .fields = ",\"min_vip_level\":1000,\"vip_locked\":true", .lock = .{} },
        // Not a statement this version reads: the catalog stands without it.
        .{ .fields = ",\"min_vip_level\":3,\"vip_locked\":null", .lock = null },
        .{ .fields = ",\"min_vip_level\":3,\"vip_locked\":1", .lock = null },
        .{ .fields = ",\"min_vip_level\":3,\"vip_locked\":\"true\"", .lock = null },
        .{ .fields = ",\"min_vip_level\":{\"level\":3},\"vip_locked\":{\"locked\":true}", .lock = null },
    }) |case| {
        const body = try std.fmt.allocPrint(std.testing.allocator, "{{\"object\":\"list\",\"has_more\":false,\"data\":[{{\"id\":\"m\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{{\"endpoints\":{{\"messages\":{{\"supported\":true}}}}}}{s}}}]}}", .{case.fields});
        defer std.testing.allocator.free(body);
        var session = CatalogSession.init(std.testing.allocator);
        defer session.deinit();
        try TestSupport.loadCatalogResponse(&session, "principal", "token", body);
        var public: PublicCatalog = .{};
        public.replaceFromSession(&session);
        var storage: [1]contract.ModelView = undefined;
        // A locked model stays in the list, in its place, and still resolves.
        try std.testing.expectEqual(case.lock, public.modelViews(&.{})[0].vip_lock);
        try std.testing.expectEqual(case.lock, session.writeModelViews(&storage)[0].vip_lock);
        try std.testing.expect(session.hasModel("m") and public.hasModel("m"));
        var candidate = try session.prepareSourceCandidate("m", 1, "oauth-access");
        candidate.deinit();
    }
}

test "what picks a model by itself passes over the locked ones" {
    const body_format =
        \\{{"object":"list","has_more":false,"data":[
        \\{{"id":"see-first","object":"model","type":"model","vip_locked":{},"capabilities":{{"endpoints":{{"messages":{{"supported":true}}}},"input":{{"image":{{"supported":true}}}}}}}},
        \\{{"id":"{s}","object":"model","type":"model","vip_locked":{},"capabilities":{{"endpoints":{{"messages":{{"supported":true}}}},"input":{{"image":{{"supported":true}}}}}}}},
        \\{{"id":"draw-first","object":"model","type":"model","vip_locked":{},"capabilities":{{"endpoints":{{"images_generations":{{"supported":true}}}}}}}},
        \\{{"id":"draw","object":"model","type":"model","vip_locked":{},"capabilities":{{"endpoints":{{"images_generations":{{"supported":true}}}}}}}},
        \\{{"id":"film-first","object":"model","type":"model","vip_locked":{},"capabilities":{{"endpoints":{{"videos":{{"supported":true}}}}}}}},
        \\{{"id":"film","object":"model","type":"model","vip_locked":{},"capabilities":{{"endpoints":{{"videos":{{"supported":true}}}}}}}},
        \\{{"id":"speak-first","object":"model","type":"model","vip_locked":{},"capabilities":{{"endpoints":{{"audio_generations":{{"supported":true}}}}}}}},
        \\{{"id":"speak","object":"model","type":"model","vip_locked":{},"capabilities":{{"endpoints":{{"audio_generations":{{"supported":true}}}}}}}}
        \\]}}
    ;
    const vision = contract.metask_default_vision_model;
    const Case = struct { first: bool, preferred: bool, vision: ?[]const u8, image: ?[]const u8, video: ?[]const u8, audio: ?[]const u8 };
    for ([_]Case{
        .{ .first = false, .preferred = false, .vision = vision, .image = "draw", .video = "film", .audio = "speak" },
        .{ .first = true, .preferred = false, .vision = vision, .image = "draw", .video = "film", .audio = "speak" },
        .{ .first = false, .preferred = true, .vision = "see-first", .image = "draw-first", .video = "film-first", .audio = "speak-first" },
        .{ .first = true, .preferred = true, .vision = null, .image = null, .video = null, .audio = null },
    }) |case| {
        const body = try std.fmt.allocPrint(std.testing.allocator, body_format, .{ case.first, vision, case.preferred, case.first, case.preferred, case.first, case.preferred, case.first, case.preferred });
        defer std.testing.allocator.free(body);
        var session = CatalogSession.init(std.testing.allocator);
        defer session.deinit();
        try TestSupport.loadCatalogResponse(&session, "principal", "token", body);
        try std.testing.expectEqualDeep(case.vision, session.selectVisionModel());
        try std.testing.expectEqualDeep(case.image, session.selectImageModel("draw"));
        try std.testing.expectEqualDeep(case.video, session.selectVideoModel("film"));
        try std.testing.expectEqualDeep(case.audio, session.selectAudioModel("speak"));
    }
}
