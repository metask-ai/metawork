//! Product Models runtime owned by Product Control.

const log = @import("metawork_log_contract");
const std = @import("std");
const no_follow_file = @import("no_follow_file");
const http_contract = @import("metawork_http_contract");
const builtin = @import("builtin");
const contract = @import("metawork_product_models_contract");
const ports = @import("product_models_ports");
const registry_impl = @import("product_models_providers");
const metask_provider = @import("product_models_metask");
const builtin_providers = @import("product_models_builtin_providers");

pub const StartError = error{
    CustomProvidersDirectoryUnavailable,
    ModelsStateUnavailable,
};
pub const ModelBinding = registry_impl.Registry.ModelBinding;

/// Which source identity a lookup asks about.
pub const Expect = union(enum) {
    /// Whatever the source is now: a Task intent keeps only the model.
    current,
    /// The identity a binding or a submitted choice was made against.
    bound: u64,
    /// The identity and the wire dialect a binding was made on: a model that
    /// now serves another dialect is not the bound one (`missing`).
    route: contract.Route,
};

/// Every way resolving a model can fail. A refusal of the request itself
/// (an unknown or stale choice) is `null`, not an error.
pub const ResolveError = std.mem.Allocator.Error || error{
    /// The source's provider record cannot make a candidate.
    InvalidProvider,
    /// The credential store cannot be read now.
    CredentialStoreUnavailable,
    /// The model is there at the bound identity but now serves another
    /// wire dialect.
    ProtocolChanged,
};

/// What Models says about one model now, without a credential.
pub const Lookup = union(enum) {
    /// No such source, or `bound` names another identity of it.
    source_changed,
    /// The source is there but cannot answer now.
    not_ready,
    /// The source answers: this model is not in it.
    missing,
    present: Present,
};

pub const Present = struct {
    /// Borrowed until the next Models mutation, as TargetFacts always is.
    target: contract.TargetFacts,
    catalog_generation: u64,
};

pub const TestSupport = if (builtin.is_test) struct {
    /// A Metask credential port for tests, as `TestVault` is for keys. A
    /// test that needs its own values or counts holds its own instance.
    pub const FakeMetaskCredentials = struct {
        account_bytes: [contract.Limits.principal_ref_bytes]u8 = undefined,
        account_len: usize = 0,
        token_bytes: [contract.Limits.credential_bytes]u8 = undefined,
        token_len: usize = 0,
        generation: u64 = default_generation,
        /// How many times Models read it.
        reads: usize = 0,

        /// The generation fixtures have always paired with their catalog.
        pub const default_generation: u64 = 17;

        pub fn init(account: []const u8, token: []const u8, generation: u64) FakeMetaskCredentials {
            var result: FakeMetaskCredentials = .{ .generation = generation };
            result.set(account, token);
            return result;
        }

        pub fn set(self: *FakeMetaskCredentials, account: []const u8, token: []const u8) void {
            @memcpy(self.account_bytes[0..account.len], account);
            self.account_len = account.len;
            @memcpy(self.token_bytes[0..token.len], token);
            self.token_len = token.len;
        }

        pub fn port(self: *FakeMetaskCredentials) ports.MetaskCredentials {
            return .{ .context = self, .read_fn = read };
        }

        fn read(context: *anyopaque, account_storage: []u8, token_storage: []u8) std.mem.Allocator.Error!?ports.MetaskCredential {
            const self: *FakeMetaskCredentials = @ptrCast(@alignCast(context));
            self.reads += 1;
            if (self.token_len == 0) return null;
            @memcpy(account_storage[0..self.account_len], self.account_bytes[0..self.account_len]);
            @memcpy(token_storage[0..self.token_len], self.token_bytes[0..self.token_len]);
            return .{ .account = account_storage[0..self.account_len], .token = token_storage[0..self.token_len], .generation = self.generation };
        }
    };

    /// The one the catalog helpers below install, for the many tests that
    /// compose Models only through them. Every install starts it afresh, so
    /// nothing one test left in it reaches the next.
    pub var shared_credentials: FakeMetaskCredentials = .{};

    /// A port the test installed itself stays: the helper only installs the
    /// shared one where none, or the shared one, is.
    pub fn useSharedCredentials(runtime: *Runtime, account: []const u8, token: []const u8) void {
        shared_credentials = FakeMetaskCredentials.init(account, token, FakeMetaskCredentials.default_generation);
        if (runtime.metask_credentials) |installed| if (installed.context != @as(*anyopaque, @ptrCast(&shared_credentials))) return;
        runtime.metask_credentials = shared_credentials.port();
    }

    pub fn fixtureSelectionAvailable(runtime: *Runtime) bool {
        const target = runtime.view().default_selection orelse return false;
        const view = runtime.view();
        for (view.providers) |provider| if (std.mem.eql(u8, provider.id, target.source_id)) return runtime.exact(target, provider.source_generation, provider.catalog_generation) != null;
        for (view.custom_providers) |provider| if (std.mem.eql(u8, provider.id, target.source_id)) return runtime.exact(target, provider.source_generation, provider.catalog_generation) != null;
        return false;
    }
    pub fn resolveFixtureSelection(runtime: *Runtime) !?contract.OwnedSourceCandidate {
        const target = runtime.view().default_selection orelse return null;
        const view = runtime.view();
        for (view.providers) |provider| if (std.mem.eql(u8, provider.id, target.source_id)) return runtime.resolveModel(target, provider.source_generation, provider.catalog_generation);
        for (view.custom_providers) |provider| if (std.mem.eql(u8, provider.id, target.source_id)) return runtime.resolveModel(target, provider.source_generation, provider.catalog_generation);
        return null;
    }

    pub fn clearFixturePreference(runtime: *Runtime) void {
        _ = runtime.registry.clearDefault(runtime.registry.selection_revision + 1);
    }

    /// Clears the starting preference in models.json too, which no product
    /// path does: a preference is only ever replaced by a confirmed choice.
    pub fn clearStoredPreference(runtime: *Runtime) !void {
        if (!runtime.store_healthy) return error.TestUnexpectedResult;
        var candidate = try runtime.registry.clone();
        defer candidate.deinit();
        if (candidate.defaultSelection() == null) return;
        if (!candidate.clearDefault(try runtime.freshGeneration(candidate.selection_revision))) return error.TestUnexpectedResult;
        if (!runtime.commitCandidate(&candidate, true, .bookkeeping, null).accepted) return error.TestUnexpectedResult;
    }

    pub fn refreshMetaskCatalog(
        runtime: *Runtime,
        principal_ref: []const u8,
        models: []const contract.ModelView,
    ) !contract.ModelsError {
        return refreshMetaskCatalogWithCredential(runtime, principal_ref, "refreshed-secret", models);
    }

    pub fn refreshMetaskCatalogWithCredential(
        runtime: *Runtime,
        principal_ref: []const u8,
        credential: []const u8,
        models: []const contract.ModelView,
    ) !contract.ModelsError {
        var session = metask_provider.CatalogSession.init(runtime.allocator);
        defer session.deinit();
        try metask_provider.TestSupport.replaceOwnedCatalog(&session, principal_ref, models);
        return completeRequest(runtime, principal_ref, credential, &session);
    }

    pub fn refreshMetaskCatalogResponse(
        runtime: *Runtime,
        principal_ref: []const u8,
        response_body: []const u8,
    ) !contract.ModelsError {
        var session = metask_provider.CatalogSession.init(runtime.allocator);
        defer session.deinit();
        try metask_provider.TestSupport.loadCatalogResponse(&session, principal_ref, "refreshed-secret", response_body);
        return completeRequest(runtime, principal_ref, "refreshed-secret", &session);
    }

    /// One whole request as the person would ask for it: Models follows the
    /// account, the request starts with the credential of this moment and
    /// lands with `session`. The catalog error the view then shows, or none.
    fn completeRequest(runtime: *Runtime, principal_ref: []const u8, credential: []const u8, session: *metask_provider.CatalogSession) !contract.ModelsError {
        useSharedCredentials(runtime, principal_ref, credential);
        _ = runtime.followMetaskPrincipal(principal_ref, shared_credentials.generation);
        const id = switch (runtime.beginMetaskCatalogRequest(.user, .{ .ready = .{ .principal_ref = principal_ref, .generation = shared_credentials.generation } }, 0).outcome) {
            .started => |value| value,
            .skipped, .rejected => return error.TestUnexpectedResult,
        };
        var completion = metask_provider.OwnedCatalogCompletion.init(session);
        var port = completion.ownedPort();
        _ = runtime.completeMetaskCatalogRequest(id, &port, 0);
        return if (runtime.metask.catalog != null) .none else runtime.metaskError();
    }

    pub fn installMetaskDefault(
        runtime: *Runtime,
        principal_ref: []const u8,
        secret: []const u8,
        models: []const contract.ModelView,
        selected_model: []const u8,
        source_generation: u64,
        metask_selection_revision: u64,
        default_selection_revision: u64,
        catalog_generation: u64,
    ) !void {
        runtime.assertMainThread();
        runtime.clearMetask(false);
        if (!runtime.metask.principal.set(principal_ref)) return error.InvalidTestModel;
        runtime.metask.catalog = metask_provider.CatalogSession.init(runtime.allocator);
        const catalog = &runtime.metask.catalog.?;
        try metask_provider.TestSupport.replaceOwnedCatalog(catalog, principal_ref, models);
        useSharedCredentials(runtime, principal_ref, secret);
        if (!catalog.hasModel(selected_model))
            return error.InvalidTestModel;
        _ = metask_selection_revision;
        try runtime.registry.configureMetaskSource(principal_ref, source_generation);
        runtime.metask_source = Runtime.MetaskSource.of(principal_ref, source_generation) orelse return error.InvalidTestModel;
        if (runtime.registry.defaultSelection()) |current| {
            if (runtime.registry.selection_revision == default_selection_revision) {
                _ = current;
                runtime.registry.selection_revision = 0;
            }
        }
        try runtime.registry.rememberPreference(
            .{ .source_id = contract.metask_source_id, .model_id = selected_model },
            catalog.preferenceDisplayName(selected_model),
            default_selection_revision,
        );
        runtime.metask.generation = catalog_generation;
        runtime.store_healthy = true;
        if (runtime.metask_public_catalog == null) {
            const public_catalog = try runtime.allocator.create(metask_provider.PublicCatalog);
            public_catalog.* = .{};
            runtime.metask_public_catalog = public_catalog;
        }
        runtime.metask_public_catalog.?.replaceFromSession(catalog);
    }
} else struct {};

/// Where one read of the Metask credential lands; zeroed after the call.
const MetaskCredentialStorage = struct {
    account: [contract.Limits.principal_ref_bytes]u8 = undefined,
    token: [contract.Limits.credential_bytes]u8 = undefined,

    fn zero(self: *MetaskCredentialStorage) void {
        std.crypto.secureZero(u8, &self.token);
        std.crypto.secureZero(u8, &self.account);
    }
};

fn FixedText(comptime capacity: usize) type {
    return struct {
        bytes: [capacity]u8 = undefined,
        len: usize = 0,

        fn set(self: *@This(), value: []const u8) bool {
            if (value.len > capacity or !std.unicode.utf8ValidateSlice(value))
                return false;
            if (value.len != 0) @memcpy(self.bytes[0..value.len], value);
            self.len = value.len;
            return true;
        }

        fn view(self: *const @This()) []const u8 {
            return self.bytes[0..self.len];
        }
    };
}

/// What a person asks of Models, as its failure record names it.
pub const Operation = enum {
    create_provider,
    update_provider,
    remove_provider,
    test_model,
    add_model,
    replace_model,
    remove_model,
    complete_test,
    update_base_url,
    replace_credential,
    set_reasoning_effort,
    reset_store,
    read_load,
    read_ratios,
};

/// The step of a change that failed: fresh generations, building the
/// canonical bytes, the credential store, the registry's own bookkeeping,
/// committing, reading the store back, or replacing it with an empty one.
const FailureStage = enum { entropy, encode, credential, registry, commit, load, replace };

const CanonicalCommitOutcome = enum {
    committed,
    not_committed,
    unresolved,
};

const CanonicalCommit = union(CanonicalCommitOutcome) {
    committed,
    not_committed: anyerror,
    unresolved: anyerror,

    fn failure(self: CanonicalCommit) ?anyerror {
        return switch (self) {
            .committed => null,
            .not_committed, .unresolved => |cause| cause,
        };
    }
};

/// Commits one complete canonical image. A post-rename durability failure is
/// resolved only by reading the canonical file back and comparing exact bytes;
/// callers retain ownership of the policy decision for each outcome.
fn commitCanonical(
    allocator: std.mem.Allocator,
    store: anytype,
    bytes: []const u8,
) CanonicalCommit {
    store.commitWithCause(bytes) catch |err| {
        if (err != error.PersistenceOutcomeUnknown) return .{ .not_committed = err };
        const loaded = store.loadAllocWithCause(allocator) catch |cause| return .{ .unresolved = cause };
        const actual = loaded orelse return .{ .unresolved = err };
        defer allocator.free(actual);
        return if (std.mem.eql(u8, actual, bytes)) .committed else .{ .unresolved = err };
    };
    return .committed;
}

/// Where the Custom Provider keys Models holds for the projection come and
/// go. Each value is borrowed for the duration of its callback only.
pub const ResidentSink = struct {
    context: *anyopaque,
    /// A key about to be held. It is not yet visited, so the callee can tell
    /// whether anything else knew it. False: not held now, asked again at the
    /// next sync.
    admit_fn: *const fn (*anyopaque, []const u8) bool,
    /// A key about to be dropped, still visited. False: kept until the next
    /// sync, which only masks more.
    retire_fn: *const fn (*anyopaque, []const u8) bool,
};

/// One configured Custom Provider whose key Models holds for the projection
/// from the moment it is stored, not from its first use.
const Resident = struct {
    provider_id: []u8,
    /// The provider revision `secret` was read at.
    revision: u64,
    /// Null when the key at `revision` is a placeholder or was not found.
    secret: ?contract.SecretBuffer,
    /// A revision whose read failed. Not read again until the revision
    /// changes: some platform stores ask the person on every read.
    failed_revision: u64 = 0,
    /// A revision whose key the sink would not take or let go. Not read
    /// again until the revision changes or the sink says it can try again.
    refused_revision: u64 = 0,

    fn deinit(self: *Resident, allocator: std.mem.Allocator) void {
        if (self.secret) |*secret| secret.deinit();
        allocator.free(self.provider_id);
        self.* = undefined;
    }
};

pub const reasoning_efforts_file_name = "reasoning-efforts.json";
const reasoning_efforts_schema: u32 = 1;

const ReasoningEffortEntryWire = struct {
    source_id: []const u8,
    model_id: []const u8,
    effort: contract.ReasoningEffort,
};

const ReasoningEffortsWire = struct {
    schema: u32,
    entries: []const ReasoningEffortEntryWire,
};

pub fn encodeReasoningEfforts(allocator: std.mem.Allocator, entries: []const contract.RememberedReasoningEffort) std.mem.Allocator.Error![]u8 {
    const wires = try allocator.alloc(ReasoningEffortEntryWire, entries.len);
    defer allocator.free(wires);
    for (entries, wires) |entry, *wire| wire.* = .{
        .source_id = contract.metask_source_id,
        .model_id = entry.model_id,
        .effort = entry.effort,
    };
    return std.json.Stringify.valueAlloc(allocator, ReasoningEffortsWire{ .schema = reasoning_efforts_schema, .entries = wires }, .{});
}

/// Strict: anything this version would not write is no table at all.
pub fn decodeReasoningEfforts(allocator: std.mem.Allocator, bytes: []const u8) !std.ArrayList(contract.RememberedReasoningEffort) {
    const parsed = try std.json.parseFromSlice(ReasoningEffortsWire, allocator, bytes, .{ .ignore_unknown_fields = false });
    defer parsed.deinit();
    if (parsed.value.schema != reasoning_efforts_schema) return error.InvalidData;
    var result: std.ArrayList(contract.RememberedReasoningEffort) = .empty;
    errdefer freeReasoningEfforts(allocator, &result);
    for (parsed.value.entries) |entry| {
        const target: contract.ModelRef = .{ .source_id = entry.source_id, .model_id = entry.model_id };
        if (!std.mem.eql(u8, entry.source_id, contract.metask_source_id) or !target.valid() or
            contract.rememberedReasoningEffort(result.items, entry.model_id) != null)
            return error.InvalidData;
        try appendReasoningEffort(allocator, &result, entry.model_id, entry.effort);
    }
    return result;
}

fn appendReasoningEffort(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(contract.RememberedReasoningEffort),
    model_id: []const u8,
    effort: contract.ReasoningEffort,
) std.mem.Allocator.Error!void {
    const owned = try allocator.dupe(u8, model_id);
    errdefer allocator.free(owned);
    try list.append(allocator, .{ .model_id = owned, .effort = effort });
}

fn freeReasoningEfforts(allocator: std.mem.Allocator, list: *std.ArrayList(contract.RememberedReasoningEffort)) void {
    for (list.items) |entry| allocator.free(entry.model_id);
    list.deinit(allocator);
    list.* = .empty;
}

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    main_thread_id: std.Thread.Id,
    registry: registry_impl.Registry,
    store: ?registry_impl.FileStore = null,
    /// models.json can be trusted and written: the Custom Providers and the
    /// starting preference stand on it. Nothing Metask does reads it.
    store_healthy: bool = false,
    log_sink: ?log.Sink = null,
    credential_vault: ?ports.CredentialVault = null,
    /// Where the Metask credential of the moment comes from, beside the vault.
    /// Read once per resolution; Models keeps no Metask token.
    metask_credentials: ?ports.MetaskCredentials = null,
    /// The Metask source's catalog, and when to ask for it again.
    metask: Metask = .{},
    /// The source identity of the account whose content Models holds, or
    /// last held: every Metask answer reads it. models.json keeps a record
    /// of it whenever it can; that record never decides a Metask answer.
    metask_source: ?MetaskSource = null,
    metask_public_catalog: ?*metask_provider.PublicCatalog = null,
    /// The last preference write was not confirmed, so the preference in
    /// memory is no evidence of what models.json holds. Never published.
    preference_unconfirmed: bool = false,
    /// What the last explicit reset could not do: keys a discarded file named
    /// that could not be read may still be in the credential store. Held
    /// until the next reset or start; nothing is persisted about it.
    reset_notice: enum { none, credentials_retained } = .none,
    provider_views: [1]contract.ProviderView = undefined,
    resident: std.ArrayList(Resident) = .empty,
    /// reasoning-efforts.json beside models.json; null while Models is not
    /// started or its directory could not be opened.
    efforts_store: ?registry_impl.FileStore = null,
    /// The effort each Metask model was last chosen at, shared by every Task.
    /// Empty when the file is missing or cannot be read; models.json has no
    /// say in it.
    reasoning_efforts: std.ArrayList(contract.RememberedReasoningEffort) = .empty,

    /// The Metask catalog: one account's content, the load someone waits
    /// for while there is none, and the next time to ask. Its timing is
    /// Models' own; the Application only runs the timer and the request.
    const Metask = struct {
        /// The account followed; empty while none is signed in.
        principal: FixedText(contract.Limits.principal_ref_bytes) = .{},
        /// The credential generation of the last Account publication
        /// followed; 0 while no account is.
        followed_generation: u64 = 0,
        /// No account because one signed out or Models stopped.
        signed_out: bool = false,
        /// That account's catalog; a legal empty one is content too.
        catalog: ?metask_provider.CatalogSession = null,
        /// Changes only when the content does; 0 without content.
        generation: u64 = 0,
        /// Without content: the load someone waits for, or how it ended.
        load: union(enum) {
            none,
            loading: struct { failures: u1 = 0 },
            /// `generation`: the credential generation the last failed
            /// request used. Another one is worth one more try.
            failed: struct { code: contract.ModelsError, generation: u64 },
        } = .none,
        /// The one request underway.
        /// `followed`: the publication followed when it began; another one
        /// since means Account has a newer credential to try.
        request: ?struct { id: u64, generation: u64, followed: u64, visible: bool, user: bool } = null,
        next_request_id: u64 = 1,
        /// When to send the next request and why.
        next: union(enum) {
            none,
            /// At this time, in front or not: a load, its second try, a
            /// try with another credential, a reload after a reset.
            soon: u64,
            /// When Account next has a credential to give.
            credential,
            /// The beat: last result plus the interval, only in front.
            beat: u64,
        } = .none,
        /// MetaWork is in front.
        active: bool = false,
    };

    /// One account's Metask source: its principal and the generation every
    /// binding on it names.
    const MetaskSource = struct {
        principal: FixedText(contract.Limits.principal_ref_bytes) = .{},
        generation: u64,

        fn of(principal_ref: []const u8, generation: u64) ?MetaskSource {
            var result: MetaskSource = .{ .generation = generation };
            if (generation == 0 or principal_ref.len == 0 or !result.principal.set(principal_ref)) return null;
            return result;
        }

        fn fromRecord(record: ?registry_impl.Registry.MetaskSource) ?MetaskSource {
            const value = record orelse return null;
            return of(value.principal_ref, value.source_generation);
        }

        fn recorded(self: *const MetaskSource, record: ?registry_impl.Registry.MetaskSource) bool {
            const value = record orelse return false;
            return value.source_generation == self.generation and std.mem.eql(u8, value.principal_ref, self.principal.view());
        }
    };

    /// What one commit changes, so what an unconfirmed outcome may cost.
    const CommitClass = enum {
        /// Custom Providers, their models, proofs or keys: an outcome nobody
        /// can confirm leaves the Custom part untrusted.
        authority,
        /// Only the preference, the Metask record or a credential tombstone:
        /// both possible files grant the same, so nothing is withdrawn.
        bookkeeping,
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io, main_thread_id: std.Thread.Id) Runtime {
        return .{
            .allocator = allocator,
            .io = io,
            .main_thread_id = main_thread_id,
            .registry = registry_impl.Registry.init(allocator),
        };
    }

    pub fn deinit(self: *Runtime) void {
        self.assertMainThread();
        std.debug.assert(self.credential_vault == null);
        if (self.metask_public_catalog) |public_catalog|
            self.allocator.destroy(public_catalog);
        if (self.store) |*store| store.deinit();
        if (self.efforts_store) |*store| store.deinit();
        freeReasoningEfforts(self.allocator, &self.reasoning_efforts);
        if (self.metask.catalog) |*catalog| catalog.deinit();
        for (self.resident.items) |*entry| entry.deinit(self.allocator);
        self.resident.deinit(self.allocator);
        self.registry.deinit();
        self.* = undefined;
    }

    /// Every configured key held for the projection.
    pub fn visitResidentCredentials(
        self: *const Runtime,
        context: *anyopaque,
        visit_fn: *const fn (*anyopaque, []const u8) std.mem.Allocator.Error!void,
    ) std.mem.Allocator.Error!void {
        for (self.resident.items) |*entry| if (entry.secret) |*secret| try visit_fn(context, secret.view());
    }

    /// Brings the held keys in line with the registry: a provider whose
    /// credential is ready is held from the moment it is stored, and dropped
    /// when it is gone, not ready, or Models stopped. Compared with the
    /// registry each time, so no change has to report itself. A placeholder
    /// key is not held: it is not a secret.
    pub fn syncResidentCredentials(self: *Runtime, sink: ResidentSink) void {
        self.assertMainThread();
        const providers: []const contract.CustomProviderView = if (self.credential_vault != null) self.registry.views() else &.{};
        var index: usize = 0;
        while (index < self.resident.items.len) {
            const entry = &self.resident.items[index];
            const ready = if (findProviderView(providers, entry.provider_id)) |provider| provider.credential_status == .ready else false;
            if (ready or !self.dropResident(entry, sink)) {
                index += 1;
                continue;
            }
            var removed = self.resident.orderedRemove(index);
            removed.deinit(self.allocator);
        }
        for (providers) |provider| {
            if (provider.credential_status != .ready) continue;
            const entry = for (self.resident.items) |*candidate| {
                if (std.mem.eql(u8, candidate.provider_id, provider.id)) break candidate;
            } else blk: {
                const provider_id = self.allocator.dupe(u8, provider.id) catch continue;
                self.resident.append(self.allocator, .{ .provider_id = provider_id, .revision = 0, .secret = null }) catch {
                    self.allocator.free(provider_id);
                    continue;
                };
                break :blk &self.resident.items[self.resident.items.len - 1];
            };
            if (entry.revision == provider.provider_revision or
                entry.failed_revision == provider.provider_revision or
                entry.refused_revision == provider.provider_revision) continue;
            self.readResident(entry, provider.provider_revision, sink);
        }
    }

    fn readResident(self: *Runtime, entry: *Resident, revision: u64, sink: ResidentSink) void {
        const vault = self.credential_vault.?;
        var storage: [contract.Limits.credential_bytes]u8 = undefined;
        defer std.crypto.secureZero(u8, &storage);
        const read = vault.get(entry.provider_id, &storage) catch {
            // Keep what was held: a stale key only masks more.
            entry.failed_revision = revision;
            return;
        };
        const key = std.mem.trim(u8, read orelse "", " \t");
        const value: []const u8 = if (contract.customProviderKeyIsSecret(read orelse "")) key else &.{};
        if (entry.secret) |*held| if (std.mem.eql(u8, held.view(), value)) {
            entry.revision = revision;
            return;
        };
        if (!self.dropResident(entry, sink)) {
            entry.refused_revision = revision;
            return;
        }
        if (value.len != 0) {
            const owned = self.allocator.dupe(u8, value) catch {
                entry.failed_revision = revision;
                return;
            };
            if (!sink.admit_fn(sink.context, owned)) {
                std.crypto.secureZero(u8, owned);
                self.allocator.free(owned);
                entry.refused_revision = revision;
                return;
            }
            entry.secret = .initOwned(self.allocator, owned);
        }
        entry.revision = revision;
        entry.failed_revision = 0;
        entry.refused_revision = 0;
    }

    /// The sink can take or let go of keys again, as after its store
    /// recovered: the next sync reads each refused revision once more.
    pub fn retryRefusedResidentCredentials(self: *Runtime) void {
        self.assertMainThread();
        for (self.resident.items) |*entry| entry.refused_revision = 0;
    }

    /// Releases a held key after the sink has let it go. False: still held.
    fn dropResident(self: *Runtime, entry: *Resident, sink: ResidentSink) bool {
        _ = self;
        const held = if (entry.secret) |*value| value else return true;
        if (!sink.retire_fn(sink.context, held.view())) return false;
        held.deinit();
        entry.secret = null;
        return true;
    }

    pub fn start(self: *Runtime, absolute_directory: []const u8, vault: ports.CredentialVault) StartError!void {
        self.assertMainThread();
        std.debug.assert(self.store == null and self.credential_vault == null);
        if (absolute_directory.len == 0 or !std.fs.path.isAbsolute(absolute_directory))
            return error.CustomProvidersDirectoryUnavailable;
        const public_catalog = self.allocator.create(metask_provider.PublicCatalog) catch
            return error.ModelsStateUnavailable;
        public_catalog.* = .{};
        self.metask_public_catalog = public_catalog;
        self.credential_vault = vault;
        self.restore(absolute_directory);
        self.restoreReasoningEfforts(absolute_directory);
    }

    pub fn startUnavailable(self: *Runtime) void {
        self.assertMainThread();
        std.debug.assert(self.store == null and self.credential_vault == null);
    }

    pub fn stop(self: *Runtime) void {
        self.assertMainThread();
        if (self.store) |*store| store.deinit();
        self.store = null;
        self.store_healthy = false;
        if (self.efforts_store) |*store| store.deinit();
        self.efforts_store = null;
        freeReasoningEfforts(self.allocator, &self.reasoning_efforts);
        self.credential_vault = null;
        self.clearMetask(true);
        self.metask_source = null;
        if (self.metask_public_catalog) |public_catalog| {
            self.allocator.destroy(public_catalog);
            self.metask_public_catalog = null;
        }
    }

    pub fn views(self: *Runtime) []const contract.CustomProviderView {
        self.assertMainThread();
        return self.registry.views();
    }

    pub fn view(self: *Runtime) contract.ModelsView {
        self.assertMainThread();
        const source: ?*const MetaskSource = if (self.metask_source) |*value| value else null;
        self.provider_views[0] = .{
            .id = contract.metask_source_id,
            .display_name = "Metask",
            .recommended = true,
            .catalog_state = self.metaskCatalogState(),
            .principal_ref = if (source) |value| value.principal.view() else "",
            .models = if (self.metask_public_catalog) |public_catalog|
                public_catalog.modelViews(self.reasoning_efforts.items)
            else
                &.{},
            .catalog_generation = self.metask.generation,
            .source_generation = if (source) |value| value.generation else 0,
            .error_code = self.metaskError(),
            .safe_diagnostic = "",
        };
        return .{
            .availability = if (self.store_healthy) .ready else .unavailable,
            .persistence_health = if (self.store_healthy)
                .ready
            else if (self.store != null)
                .recovery_required
            else
                .unavailable,
            .providers = self.provider_views[0..],
            .default_selection = self.registry.defaultSelection(),
            .default_selection_display_name = if (self.registry.default_display_name.len == 0) null else self.registry.default_display_name,
            .selection_revision = self.registry.selection_revision,
            .operation = self.metaskOperation(),
            .error_code = if (!self.store_healthy)
                .persistence_unavailable
            else if (self.reset_notice == .credentials_retained)
                .credentials_retained
            else
                self.metaskError(),
            .builtin_provider_presets = builtin_providers.views(),
            .custom_providers = self.registry.views(),
        };
    }

    /// Metask answers by its own catalog alone; only a Custom Provider needs
    /// models.json to be trusted.
    pub fn selectionCatalogAvailability(models: contract.ModelsView) enum { available, catalog_loading, catalog_unavailable } {
        if (models.persistence_health == .ready) for (models.custom_providers) |provider| {
            if (provider.state != .ready or !provider.enabled or provider.credential_status != .ready or
                provider.source_generation == 0 or provider.catalog_generation == 0) continue;
            for (provider.models) |model| {
                if (model.ready) return .available;
            }
        };
        var loading = false;
        for (models.providers) |provider| {
            switch (provider.catalog_state) {
                .ready => {
                    if (provider.source_generation != 0 and provider.catalog_generation != 0 and provider.models.len != 0) return .available;
                },
                .loading => loading = true,
                else => {},
            }
        }
        return if (loading) .catalog_loading else .catalog_unavailable;
    }

    /// What Models says about one model now, without a credential. It reports
    /// Models facts only; what each answer means is the consumer's to decide.
    pub fn lookup(self: *Runtime, target: contract.ModelRef, expect: Expect) Lookup {
        const answer = self.lookupSource(target, switch (expect) {
            .current => null,
            .bound => |generation| generation,
            .route => |route| route.source_generation,
        });
        return switch (expect) {
            .route => |route| switch (answer) {
                .present => |found| if (found.target.protocol == route.protocol) answer else .missing,
                .source_changed, .not_ready, .missing => answer,
            },
            .current, .bound => answer,
        };
    }

    /// What Models says about a model as a binding names it.
    pub fn lookupBound(self: *Runtime, bound: contract.BoundModel) Lookup {
        return self.lookup(bound.target, .{ .route = bound.route });
    }

    /// Whether a source that changed identity stays changed: a Custom
    /// Provider's new key or endpoint never becomes the old one again, while
    /// the Metask source is one account at a time and another account's
    /// catalog may give way to the bound one's.
    pub fn sourceChangeLasts(target: contract.ModelRef) bool {
        return !std.mem.eql(u8, target.source_id, contract.metask_source_id);
    }

    /// `bound`: the source identity asked about; null for the current one.
    fn lookupSource(self: *Runtime, target: contract.ModelRef, bound: ?u64) Lookup {
        self.assertMainThread();
        if (std.mem.eql(u8, target.source_id, contract.metask_source_id)) return self.lookupMetask(target.model_id, bound);
        // Before any provider is looked for: a models.json this version
        // cannot read lists none, and that is "not now", never "gone".
        if (!self.store_healthy) return .not_ready;
        const provider = findProviderView(self.registry.views(), target.source_id) orelse return .source_changed;
        if (!provider.enabled) return .source_changed;
        if (bound) |generation| if (provider.source_generation != generation) return .source_changed;
        // A missing credential keeps its generation until a new key brings a
        // new one, so it is not yet an answer about this model.
        if (provider.credential_status != .ready) return .not_ready;
        if (provider.state != .ready) return .missing;
        const model = for (provider.models) |model| {
            if (std.mem.eql(u8, model.id, target.model_id)) break model;
        } else return .missing;
        if (!model.ready) return .missing;
        return .{ .present = .{
            .target = .{
                .source_id = provider.id,
                .model_id = target.model_id,
                .protocol = provider.protocol,
                .base_url = provider.normalized_base_url,
                .declared = .fromMetadata(model.metadata),
                .source_generation = provider.source_generation,
            },
            .catalog_generation = provider.catalog_generation,
        } };
    }

    fn lookupMetask(self: *Runtime, model_id: []const u8, bound: ?u64) Lookup {
        const catalog = if (self.metask.catalog) |*value| value else return .not_ready;
        // Content always comes with its account's source identity.
        const source = self.metask_source orelse return .not_ready;
        if (bound) |generation| if (source.generation != generation) return .source_changed;
        const protocol = catalog.modelProtocol(model_id) orelse return .missing;
        // Metask declares only routes it has an endpoint for.
        const base_url = contract.metaskEndpoint(protocol) orelse return .missing;
        return .{ .present = .{
            .target = .{
                .source_id = contract.metask_source_id,
                .model_id = model_id,
                .protocol = protocol,
                .base_url = base_url,
                .declared = catalog.modelFacts(model_id),
                .source_generation = source.generation,
            },
            .catalog_generation = self.metask.generation,
        } };
    }

    /// The one exact judgement: this model, at exactly these generations.
    pub fn exact(self: *Runtime, target: contract.ModelRef, source_generation: u64, catalog_generation: u64) ?Present {
        if (source_generation == 0 or catalog_generation == 0) return null;
        return switch (self.lookup(target, .{ .bound = source_generation })) {
            .present => |found| if (found.catalog_generation == catalog_generation) found else null,
            .source_changed, .not_ready, .missing => null,
        };
    }

    /// `exact`, and on the bound wire dialect too.
    pub fn exactRoute(self: *Runtime, target: contract.ModelRef, route: contract.Route, catalog_generation: u64) ?Present {
        const found = self.exact(target, route.source_generation, catalog_generation) orelse return null;
        return if (found.target.protocol == route.protocol) found else null;
    }

    /// Where Models reads the Metask credential of the moment when it
    /// resolves.
    pub fn setMetaskCredentials(self: *Runtime, credentials: ?ports.MetaskCredentials) void {
        self.metask_credentials = credentials;
    }

    /// What the Metask source can do now, for the account it follows: the
    /// one Models answer every Metask admission reads.
    pub fn metaskCatalog(self: *const Runtime) contract.MetaskCatalogAvailability {
        if (self.metask.principal.len == 0) return .absent;
        if (self.metask.catalog != null) return .ready;
        return switch (self.metask.load) {
            .none => .absent,
            .loading => .loading,
            .failed => .failed,
        };
    }

    fn metaskCatalogState(self: *const Runtime) contract.CatalogState {
        return switch (self.metaskCatalog()) {
            .absent => .needs_authentication,
            .ready => .ready,
            .loading => .loading,
            .failed => .failed,
        };
    }

    fn metaskError(self: *const Runtime) contract.ModelsError {
        if (self.metask.principal.len == 0) return if (self.metask.signed_out) .authorization_unavailable else .none;
        if (self.metask.catalog != null) {
            const public_catalog = self.metask_public_catalog orelse return .none;
            return if (public_catalog.model_count == 0) .no_models else .none;
        }
        return switch (self.metask.load) {
            .failed => |failed| failed.code,
            .none, .loading => .none,
        };
    }

    /// Lit while a load runs, its retry included, or while the person's own
    /// request does; a request in the background never lights it. A failed
    /// load is idle: the person asking turns it back into a load first.
    fn metaskOperation(self: *const Runtime) contract.ModelsOperation {
        if (self.metask.catalog == null) return switch (self.metask.load) {
            .loading => .refreshing_catalog,
            .none, .failed => .idle,
        };
        const request = self.metask.request orelse return .idle;
        return if (request.user) .refreshing_catalog else .idle;
    }

    /// What a request's outcome can change that anyone sees.
    const MetaskFacts = struct {
        state: contract.CatalogState,
        error_code: contract.ModelsError,
        operation: contract.ModelsOperation,
        generation: u64,
    };

    fn metaskFacts(self: *const Runtime) MetaskFacts {
        return .{
            .state = self.metaskCatalogState(),
            .error_code = self.metaskError(),
            .operation = self.metaskOperation(),
            .generation = self.metask.generation,
        };
    }

    fn metaskChanged(self: *const Runtime, before: MetaskFacts) bool {
        return !std.meta.eql(before, self.metaskFacts());
    }

    fn sourceChanged(self: *Runtime, dropped_models: usize, dropped_request: bool) void {
        if (self.log_sink) |sink| sink.record(.info, .@"models.source_changed", .{
            .changed = true,
            .dropped = dropped_request or dropped_models != 0,
            .dropped_models = dropped_models,
        });
    }

    fn metaskModelCount(self: *const Runtime) usize {
        return if (self.metask.catalog) |*catalog| catalog.models.items.len else 0;
    }

    /// Follows the account an Account publication leaves. The content
    /// belongs to the account: another one, or none, empties it; a new
    /// credential for the same one changes nothing, except that a load
    /// waiting for a credential, or one that failed on another, may now try.
    pub fn followMetaskPrincipal(self: *Runtime, principal_ref: ?[]const u8, generation: u64) contract.MetaskFollow {
        self.assertMainThread();
        const principal = principal_ref orelse {
            if (self.metask.principal.len == 0) {
                // Signed out only after an account: at a cold start without
                // one nothing was lost.
                const changed = !self.metask.signed_out and self.metask.followed_generation != 0;
                if (changed) {
                    self.metask.signed_out = true;
                    self.sourceChanged(0, false);
                }
                self.metask.followed_generation = 0;
                return .{ .changed = changed, .dropped = false };
            }
            const dropped = self.metask.request != null;
            self.sourceChanged(self.metaskModelCount(), dropped);
            self.clearMetask(true);
            return .{ .changed = true, .dropped = dropped };
        };
        if (std.mem.eql(u8, principal, self.metask.principal.view())) {
            self.metask.followed_generation = generation;
            if (self.metask.request == null) {
                const retry = switch (self.metask.next) {
                    .credential => true,
                    else => if (self.metask.catalog == null) switch (self.metask.load) {
                        .failed => |failed| failed.generation != generation,
                        .none, .loading => false,
                    } else false,
                };
                if (retry) self.metask.next = .{ .soon = 0 };
            }
            return .{ .changed = false, .dropped = false };
        }
        const dropped = self.metask.request != null;
        self.sourceChanged(self.metaskModelCount(), dropped);
        self.clearMetask(false);
        self.metask.followed_generation = generation;
        // Account validated the account it gives; one Models could not hold
        // is no account here.
        if (!self.metask.principal.set(principal) or principal.len == 0) {
            self.metask.principal = .{};
            return .{ .changed = true, .dropped = dropped };
        }
        self.metask.load = .{ .loading = .{} };
        self.metask.next = .{ .soon = 0 };
        return .{ .changed = true, .dropped = dropped };
    }

    pub fn setMetaskCatalogActive(self: *Runtime, active: bool) void {
        self.assertMainThread();
        self.metask.active = active;
    }

    /// When the next catalog request is due; null when none is asked for
    /// now. The beat waits in the background; a load still comes due there,
    /// so its wait can end. models.json has no say in either.
    pub fn metaskCatalogNext(self: *const Runtime) ?u64 {
        if (self.metask.principal.len == 0 or self.metask.request != null) return null;
        return switch (self.metask.next) {
            .none, .credential => null,
            .soon => |at| at,
            .beat => |at| if (self.metask.active) at else null,
        };
    }

    pub fn metaskCatalogDue(self: *const Runtime, now_ms: u64) bool {
        const at = self.metaskCatalogNext() orelse return false;
        return now_ms >= at;
    }

    /// Starts the one catalog request, when Models finds it due or the
    /// person asks. Without content it is the load someone waits for; with
    /// content nobody sees it unless the person asked.
    pub fn beginMetaskCatalogRequest(self: *Runtime, kind: contract.CatalogRequestKind, credential: contract.CatalogCredential, now_ms: u64) contract.CatalogRequestStart {
        self.assertMainThread();
        if (self.metask.principal.len == 0) return .{ .outcome = .{ .rejected = .authorization_unavailable }, .changed = false };
        if (self.metask.request != null) return .{ .outcome = .{ .rejected = .operation_in_progress }, .changed = false };
        if (kind == .due and !self.metaskCatalogDue(now_ms)) return .{ .outcome = .skipped, .changed = false };
        const before = self.metaskFacts();
        const ready = switch (credential) {
            .ready => |value| if (std.mem.eql(u8, value.principal_ref, self.metask.principal.view())) value else null,
            .unavailable => null,
            .exhausted => {
                if (kind == .user and self.metask.catalog == null) self.metask.load = .{ .loading = .{} };
                // Nothing to do with the credential: the one of the moment
                // is as good as tried, so only another one, or the beat,
                // asks again.
                const failed: contract.CatalogFailure = .{ .code = .local_resource_exhausted, .retryable = false };
                self.settleMetaskFailure(self.metask.catalog == null and self.metask.load == .loading, self.metask.followed_generation, false, failed, now_ms);
                self.logCatalog(null, kind == .user, failed, .{});
                return .{ .outcome = .{ .rejected = .local_resource_exhausted }, .changed = self.metaskChanged(before) };
            },
        } orelse {
            // Someone may wait for a load; a refresh just skips this beat.
            self.metask.next = if (self.metask.catalog == null) .credential else .{ .beat = now_ms +| metask_provider.refresh_interval_ms };
            return .{ .outcome = .{ .rejected = .authorization_unavailable }, .changed = false };
        };
        if (self.metask.catalog == null and kind == .user) self.metask.load = .{ .loading = .{} };
        const id = self.metask.next_request_id;
        self.metask.next_request_id +%= 1;
        if (self.metask.next_request_id == 0) self.metask.next_request_id = 1;
        self.metask.request = .{
            .id = id,
            .generation = ready.generation,
            .followed = self.metask.followed_generation,
            .visible = self.metask.catalog == null and self.metask.load == .loading,
            .user = kind == .user,
        };
        self.metask.next = .none;
        return .{ .outcome = .{ .started = id }, .changed = self.metaskChanged(before) };
    }

    /// The person asked while a request is underway: it becomes theirs, and
    /// one in the background after a failed load becomes the load they see.
    pub fn joinMetaskCatalogRequest(self: *Runtime) bool {
        self.assertMainThread();
        if (self.metask.request == null) return false;
        const before = self.metaskFacts();
        self.metask.request.?.user = true;
        if (self.metask.catalog == null and self.metask.load == .failed) {
            self.metask.load = .{ .loading = .{} };
            self.metask.request.?.visible = true;
        }
        return self.metaskChanged(before);
    }

    pub fn completeMetaskCatalogRequest(self: *Runtime, id: u64, completion_port: *ports.OwnedCatalogCompletion, now_ms: u64) bool {
        self.assertMainThread();
        const completion = metask_provider.fromOwnedPort(completion_port) orelse {
            completion_port.deinit();
            return self.failMetaskCatalogRequest(id, .{ .code = .catalog_invalid, .retryable = false }, now_ms);
        };
        defer completion_port.deinit();
        const request = self.metask.request orelse return false;
        if (request.id != id) return false;
        const before = self.metaskFacts();
        self.metask.request = null;
        const session = &completion.session;
        const http = session.http;
        const failure: ?contract.ModelsError = failure: {
            if (!std.mem.eql(u8, session.ownerAccountId(), self.metask.principal.view())) break :failure .catalog_invalid;
            if (self.metask.catalog) |*catalog| if (catalog.sameContent(session)) break :failure null;
            const public_catalog = self.metask_public_catalog orelse break :failure .persistence_unavailable;
            const generation = self.freshGeneration(self.metask.generation) catch break :failure .local_resource_exhausted;
            if (self.log_sink != null) {
                const dropped = if (self.metask.catalog) |*catalog| catalog.droppedModels(session) else 0;
                self.sourceChanged(dropped, false);
            }
            if (self.metask.catalog) |*catalog| catalog.deinit();
            self.metask.catalog = session.take();
            public_catalog.replaceFromSession(&self.metask.catalog.?);
            self.metask.generation = generation;
            self.metask.load = .none;
            break :failure null;
        };
        if (failure) |code| {
            const failed: contract.CatalogFailure = .{ .code = code, .retryable = false, .http = http };
            self.settleMetaskFailure(request.visible, request.generation, request.followed != self.metask.followed_generation, failed, now_ms);
            self.logCatalog(request.id, request.user, failed, http);
        } else {
            self.followContentSource();
            self.persistMetaskSource();
            self.logCatalog(request.id, request.user, null, http);
            self.metask.next = .{ .beat = now_ms +| metask_provider.refresh_interval_ms };
        }
        return self.metaskChanged(before);
    }

    pub fn failMetaskCatalogRequest(self: *Runtime, id: u64, failure: contract.CatalogFailure, now_ms: u64) bool {
        self.assertMainThread();
        const request = self.metask.request orelse return false;
        if (request.id != id) return false;
        const before = self.metaskFacts();
        self.metask.request = null;
        self.settleMetaskFailure(request.visible, request.generation, request.followed != self.metask.followed_generation, failure, now_ms);
        self.logCatalog(id, request.user, failure, failure.http);
        return self.metaskChanged(before);
    }

    fn metaskFailureOrigin(failure: contract.CatalogFailure) log.Origin {
        return switch (failure.cause orelse return .internal) {
            error.Unauthorized, error.Forbidden, error.RateLimited, error.ServiceUnavailable, error.ProtocolInvalid, error.CatalogTooLarge, error.CatalogFieldTooLarge => .external_service,
            error.DeadlineExceeded => .environment,
            error.Cancelled => .user,
            error.SourceCandidateInvalid, error.ModelNotFound, error.OutOfMemory => .internal,
        };
    }

    /// What the model menu asked could not be learned. The menu says only
    /// that; this says why. Account records a refused token itself.
    pub fn recordMenuReadFailure(self: *const Runtime, fact: contract.MenuFact, failure: contract.CatalogFailure) void {
        if (failure.cause) |cause| switch (cause) {
            error.Unauthorized, error.Cancelled => return,
            else => {},
        };
        const sink = self.log_sink orelse return;
        sink.record(.warn, .@"models.operation_failed", .{
            .operation = @as(Operation, switch (fact) {
                .load => .read_load,
                .ratio => .read_ratios,
            }),
            .@"error" = failure.cause,
            .origin = metaskFailureOrigin(failure),
            .http_request = failure.http.http_request,
            .http_status = failure.http.http_status,
            .request_id = failure.http.request_id,
        });
    }

    fn logCatalog(self: *Runtime, id: ?u64, user: bool, failed: ?contract.CatalogFailure, http: contract.CatalogHttp) void {
        const sink = self.log_sink orelse return;
        // A new periodic refresh is independent of this load's scheduled retry.
        const retry = failed != null and self.metask.next == .soon;
        const cause = if (failed) |f| f.cause else null;
        const origin: ?log.Origin = if (failed) |f| metaskFailureOrigin(f) else null;
        const cancelled = if (cause) |err| err == error.Cancelled else false;
        const level: log.Level = if (failed == null or cancelled) .info else if (retry) .warn else .@"error";
        sink.record(level, .@"models.catalog_refreshed", .{
            .catalog_request_seq = id,
            .kind = @as(contract.CatalogRequestKind, if (user) .user else .due),
            .outcome = @as(enum { succeeded, failed, cancelled }, if (cancelled) .cancelled else if (failed != null) .failed else .succeeded),
            .@"error" = cause,
            .error_code = if (failed) |f| f.code else contract.ModelsError.none,
            .origin = origin,
            .retryable = retry,
            .model_count = self.metaskModelCount(),
            .http_request = http.http_request,
            .http_status = http.http_status,
            .request_id = http.request_id,
        });
    }

    /// A load gets one more try a moment later when that may help; then it
    /// ends as failed and the beat takes over, unless Account gave another
    /// credential while this one was underway: that one is tried at once.
    /// A failure out of sight changes nothing anyone sees.
    fn settleMetaskFailure(self: *Runtime, visible: bool, generation: u64, superseded: bool, failure: contract.CatalogFailure, now_ms: u64) void {
        if (visible and self.metask.load == .loading) {
            if (failure.retryable and self.metask.load.loading.failures == 0) {
                self.metask.load.loading.failures = 1;
                self.metask.next = .{ .soon = now_ms +| metask_provider.retry_delay_ms };
                return;
            }
            self.metask.load = .{ .failed = .{ .code = if (failure.code == .none) .catalog_invalid else failure.code, .generation = generation } };
        } else if (self.metask.catalog == null) switch (self.metask.load) {
            .failed => |*failed| failed.generation = generation,
            .none, .loading => {},
        };
        const again = superseded and self.metask.catalog == null and self.metask.load == .failed;
        self.metask.next = if (again) .{ .soon = 0 } else .{ .beat = now_ms +| metask_provider.refresh_interval_ms };
    }

    /// The content in hand belongs to the account followed, so its source is
    /// that account's: derived from the principal, kept as it is for the
    /// same account, an older version's generation included.
    fn followContentSource(self: *Runtime) void {
        const principal_ref = self.metask.principal.view();
        if (self.metask_source) |*source| if (std.mem.eql(u8, source.principal.view(), principal_ref)) return;
        self.metask_source = MetaskSource.of(principal_ref, registry_impl.metaskSourceGeneration(principal_ref));
    }

    /// Writes the record of the Metask source when models.json lags behind
    /// memory and can be written. Whatever happens only leaves the record
    /// owed: the next catalog that lands, or an adoption, writes it again.
    /// An older version's generation in the record is the only trace of the
    /// bindings Schedule has yet to move off it, whichever account memory
    /// follows now: only the adoption that moves them rewrites it.
    fn persistMetaskSource(self: *Runtime) void {
        if (self.registry.metaskSource()) |record|
            if (record.source_generation != registry_impl.metaskSourceGeneration(record.principal_ref)) return;
        self.writeMetaskRecord();
    }

    fn writeMetaskRecord(self: *Runtime) void {
        const source = if (self.metask_source) |*value| value else return;
        if (!self.store_healthy or source.recorded(self.registry.metaskSource())) return;
        var candidate = self.registry.clone() catch return;
        defer candidate.deinit();
        candidate.configureMetaskSource(source.principal.view(), source.generation) catch return;
        _ = self.commitCandidate(&candidate, false, .bookkeeping, null);
    }

    pub const VisionTarget = struct {
        target: contract.Target,
        can_disable_reasoning: bool,
    };

    pub fn visionTarget(self: *Runtime, primary: contract.Target) ?VisionTarget {
        self.assertMainThread();
        const source = contract.providerSourceId(primary.provider_id) orelse return null;
        if (std.mem.eql(u8, source, contract.metask_source_id)) {
            const catalog = if (self.metask.catalog) |*value| value else return null;
            const model = catalog.selectVisionModel() orelse return null;
            const protocol = catalog.modelProtocol(model) orelse return null;
            return .{
                .target = .{ .provider_id = primary.provider_id, .model = model, .protocol = protocol, .base_url = contract.metaskEndpoint(protocol) orelse return null },
                .can_disable_reasoning = catalog.modelFacts(model).can_disable_reasoning,
            };
        }
        const provider = findProviderView(self.registry.views(), source) orelse return null;
        if (!provider.enabled or provider.protocol != primary.protocol or !std.mem.eql(u8, provider.normalized_base_url, primary.base_url)) return null;
        for (provider.models) |model| if (model.metadata.capabilities.image_input == true)
            return .{
                .target = .{ .provider_id = primary.provider_id, .model = model.id, .protocol = primary.protocol, .base_url = primary.base_url },
                .can_disable_reasoning = false,
            };
        return null;
    }

    /// Resolve the preferred model or the first eligible catalog entry with
    /// the credential of this moment. No user selection is persisted.
    pub fn prepareMediaCandidate(self: *Runtime, kind: contract.MediaKind) contract.MediaPreparation {
        self.assertMainThread();
        const catalog = if (self.metask.catalog) |*value| value else return .{ .rejected = .catalog_unavailable };
        var storage: MetaskCredentialStorage = .{};
        defer storage.zero();
        const credential = (self.readMetaskCredential(&storage) catch return .{ .rejected = .local_resource_exhausted }) orelse
            return .{ .rejected = .authorization_unavailable };
        const selected = switch (kind) {
            .image => catalog.selectImageModel(contract.metask_default_image_model),
            .video => catalog.selectVideoModel(contract.metask_default_video_model),
        };
        var candidate = contract.OwnedMediaCandidate.copy(
            self.allocator,
            kind,
            selected orelse return .{ .rejected = .model_not_found },
            credential.token,
            self.metask.generation,
        ) catch |err| return .{ .rejected = if (err == error.OutOfMemory) .local_resource_exhausted else .invalid_provider };
        candidate.credential_generation = credential.generation;
        return .{ .ready = candidate };
    }

    pub const MetaskAdoption = struct { stored: u64, derived: u64 };

    /// The generation an older version drew for the account models.json
    /// records. The record decides, whatever account memory follows now:
    /// bindings on that value exist whether or not its account is back.
    pub fn pendingMetaskAdoption(self: *const Runtime) ?MetaskAdoption {
        self.assertMainThread();
        if (!self.store_healthy) return null;
        const source = self.registry.metaskSource() orelse return null;
        const derived = registry_impl.metaskSourceGeneration(source.principal_ref);
        return if (source.source_generation == derived) null else .{ .stored = source.source_generation, .derived = derived };
    }

    /// Called once Schedule moved the bindings that named the stored value.
    /// Memory follows when it names that account or none; a record that
    /// cannot be written stays owed, and the next start finds it again.
    pub fn adoptMetaskGeneration(self: *Runtime, adoption: MetaskAdoption) void {
        self.assertMainThread();
        const record = self.registry.metaskSource() orelse return;
        if (record.source_generation != adoption.stored) return;
        const same_account = if (self.metask_source) |*source| std.mem.eql(u8, source.principal.view(), record.principal_ref) else true;
        if (same_account) self.metask_source = MetaskSource.of(record.principal_ref, adoption.derived);
        self.writeMetaskRecord();
    }

    /// What a Run on this model asks AgentCore for: the effort remembered for
    /// it while the current catalog offers it, else none.
    pub fn reasoningEffortToApply(self: *const Runtime, target: contract.ModelRef) ?contract.ReasoningEffort {
        self.assertMainThread();
        if (!std.mem.eql(u8, target.source_id, contract.metask_source_id)) return null;
        const public_catalog = self.metask_public_catalog orelse return null;
        return public_catalog.reasoningChoices(target.model_id).toApply(
            contract.rememberedReasoningEffort(self.reasoning_efforts.items, target.model_id),
        );
    }

    /// Remembers the effort a Metask model is chosen at, for every Task's
    /// later Runs on it. The current catalog must offer it. Each write keeps
    /// only the models that catalog still lists; one that fails leaves what
    /// was remembered.
    pub fn setReasoningEffort(self: *Runtime, target: contract.ModelRef, effort: contract.ReasoningEffort) contract.ReasoningEffortResult {
        self.assertMainThread();
        if (!std.mem.eql(u8, target.source_id, contract.metask_source_id)) return .unavailable;
        const public_catalog = self.metask_public_catalog orelse return .unavailable;
        if (!public_catalog.reasoningChoices(target.model_id).offers(effort)) return .unavailable;
        if (contract.rememberedReasoningEffort(self.reasoning_efforts.items, target.model_id) == effort) return .accepted;
        var next = self.nextReasoningEfforts(public_catalog, target.model_id, effort) catch |err| {
            self.recordFailure(.set_reasoning_effort, .encode, err, contract.ReasoningEffortResult.persistence_failed);
            return .persistence_failed;
        };
        const saved = saved: {
            // A store that could not be opened at start was not written to.
            const store = if (self.efforts_store) |*value| value else break :saved false;
            const bytes = encodeReasoningEfforts(self.allocator, next.items) catch |err| {
                self.recordFailure(.set_reasoning_effort, .encode, err, contract.ReasoningEffortResult.persistence_failed);
                break :saved false;
            };
            defer self.allocator.free(bytes);
            store.commitWithCause(bytes) catch |err| {
                self.recordFailure(.set_reasoning_effort, .commit, err, contract.ReasoningEffortResult.persistence_failed);
                break :saved false;
            };
            break :saved true;
        };
        if (!saved) {
            freeReasoningEfforts(self.allocator, &next);
            return .persistence_failed;
        }
        freeReasoningEfforts(self.allocator, &self.reasoning_efforts);
        self.reasoning_efforts = next;
        return .accepted;
    }

    fn nextReasoningEfforts(
        self: *const Runtime,
        public_catalog: *const metask_provider.PublicCatalog,
        model_id: []const u8,
        effort: contract.ReasoningEffort,
    ) std.mem.Allocator.Error!std.ArrayList(contract.RememberedReasoningEffort) {
        var next: std.ArrayList(contract.RememberedReasoningEffort) = .empty;
        errdefer freeReasoningEfforts(self.allocator, &next);
        for (self.reasoning_efforts.items) |entry| {
            if (std.mem.eql(u8, entry.model_id, model_id) or !public_catalog.hasModel(entry.model_id)) continue;
            try appendReasoningEffort(self.allocator, &next, entry.model_id, entry.effort);
        }
        try appendReasoningEffort(self.allocator, &next, model_id, effort);
        return next;
    }

    fn restoreReasoningEfforts(self: *Runtime, absolute_directory: []const u8) void {
        freeReasoningEfforts(self.allocator, &self.reasoning_efforts);
        var store = registry_impl.FileStore.initNamed(self.io, absolute_directory, reasoning_efforts_file_name) catch return;
        // Whatever cannot be read is an empty table; the next choice replaces it.
        if (store.loadAlloc(self.allocator) catch null) |bytes| {
            defer self.allocator.free(bytes);
            self.reasoning_efforts = decodeReasoningEfforts(self.allocator, bytes) catch .empty;
        }
        self.efforts_store = store;
    }

    /// Best-effort memory of a confirmed interactive consumer choice. This
    /// writes metadata only, without resolving credentials or execution. A
    /// write that fails changes nothing confirmed and is not reported.
    pub fn rememberPreference(self: *Runtime, target: contract.ModelRef) contract.CommandResult {
        const result = self.commitPreference(target);
        self.preference_unconfirmed = !result.accepted;
        return result;
    }

    fn commitPreference(self: *Runtime, target: contract.ModelRef) contract.CommandResult {
        self.assertMainThread();
        if (!self.store_healthy) return .rejected(.persistence_unavailable);
        const display_name = self.preferenceDisplayName(target);
        if (self.registry.defaultSelection()) |current| {
            // After an unconfirmed write, retained memory is not evidence of
            // the canonical preference: the same choice is written again.
            if (!self.preference_unconfirmed and
                std.mem.eql(u8, current.source_id, target.source_id) and
                std.mem.eql(u8, current.model_id, target.model_id) and
                std.mem.eql(u8, self.registry.default_display_name, display_name))
                return .acceptedResult();
        }
        var candidate = self.registry.clone() catch return .rejected(.local_resource_exhausted);
        defer candidate.deinit();
        const revision = self.freshGeneration(candidate.selection_revision) catch return .rejected(.local_resource_exhausted);
        candidate.rememberPreference(target, display_name, revision) catch |err| return .rejected(mapRegistryError(err));
        const encoded = registry_impl.encodeAlloc(self.allocator, &candidate) catch |err| return .rejected(mapRegistryError(err));
        defer self.allocator.free(encoded);
        const store = if (self.store) |*value| value else return .rejected(.persistence_unavailable);
        return self.finishPreferenceCommit(&candidate, std.meta.activeTag(commitCanonical(self.allocator, store, encoded)));
    }

    fn preferenceDisplayName(self: *Runtime, target: contract.ModelRef) []const u8 {
        if (!std.mem.eql(u8, target.source_id, contract.metask_source_id)) return "";
        const catalog = if (self.metask.catalog) |*value| value else return "";
        return catalog.preferenceDisplayName(target.model_id);
    }

    fn finishPreferenceCommit(self: *Runtime, candidate: *registry_impl.Registry, outcome: CanonicalCommitOutcome) contract.CommandResult {
        // Both possible canonical images have identical provider authority.
        // Reject an unconfirmed preference without revoking unrelated execution.
        if (outcome != .committed) return .rejected(.persistence_unavailable);
        self.registry.replace(candidate);
        return .acceptedResult();
    }

    pub fn submitCommand(self: *Runtime, command: contract.CustomProviderCommand) contract.CommandResult {
        self.assertMainThread();
        contract.validateCustomProviderCommand(command) catch
            return .rejected(.invalid_provider);
        if (!self.store_healthy) return .rejected(.persistence_unavailable);
        const operation: Operation = switch (command) {
            .create => .create_provider,
            .update => .update_provider,
            .remove => .remove_provider,
            .test_model => .test_model,
            .add_custom_model => .add_model,
            .replace_custom_model => .replace_model,
            .remove_custom_model => .remove_model,
        };
        var candidate = self.registry.clone() catch |err| return .rejected(mapRegistryError(err));
        defer candidate.deinit();
        switch (command) {
            .create => |value| {
                if (value.spec.builtin_provider_id != null)
                    return .rejected(.invalid_provider);
                const provider_revision = self.freshGeneration(0) catch |err|
                    return self.refuse(operation, .entropy, err, .local_resource_exhausted);
                const source_generation = self.freshGeneration(provider_revision) catch |err|
                    return self.refuse(operation, .entropy, err, .local_resource_exhausted);
                const catalog_generation = self.freshGeneration(source_generation) catch |err|
                    return self.refuse(operation, .entropy, err, .local_resource_exhausted);
                candidate.create(value, provider_revision, source_generation, catalog_generation) catch |err|
                    return .rejected(mapRegistryError(err));
            },
            .update => |value| {
                const current = findProviderView(candidate.views(), value.selection.source_id) orelse
                    return .rejected(.provider_not_found);
                if (current.builtin_provider_id != null or
                    value.spec.builtin_provider_id != null)
                    return .rejected(.invalid_provider);
                const authority_changed = current.protocol != value.spec.protocol or
                    !std.mem.eql(u8, current.normalized_base_url, value.spec.normalized_base_url);
                const provider_revision = self.freshGeneration(current.provider_revision) catch |err|
                    return self.refuse(operation, .entropy, err, .local_resource_exhausted);
                const source_generation = if (authority_changed)
                    self.freshGeneration(candidate.sourceGenerationForProvider(current.id) orelse
                        return .rejected(.provider_not_found)) catch |err|
                        return self.refuse(operation, .entropy, err, .local_resource_exhausted)
                else
                    null;
                candidate.update(value, provider_revision, source_generation) catch |err|
                    return .rejected(mapRegistryError(err));
            },
            .remove => |value| {
                candidate.remove(value) catch |err|
                    return .rejected(mapRegistryError(err));
            },
            .test_model => |value| candidate.markTesting(value) catch |err|
                return .rejected(mapRegistryError(err)),
            .add_custom_model => |value| {
                const current = findProviderView(candidate.views(), value.source_id) orelse
                    return .rejected(.provider_not_found);
                const provider_revision = self.freshGeneration(current.provider_revision) catch |err|
                    return self.refuse(operation, .entropy, err, .local_resource_exhausted);
                const catalog_generation = self.freshGeneration(current.catalog_generation) catch |err|
                    return self.refuse(operation, .entropy, err, .local_resource_exhausted);
                candidate.addCustomModel(value, provider_revision, catalog_generation) catch |err|
                    return .rejected(mapRegistryError(err));
            },
            .replace_custom_model => |value| {
                const current = findProviderView(candidate.views(), value.selection.source_id) orelse
                    return .rejected(.provider_not_found);
                const provider_revision = self.freshGeneration(current.provider_revision) catch |err|
                    return self.refuse(operation, .entropy, err, .local_resource_exhausted);
                const catalog_generation = self.freshGeneration(current.catalog_generation) catch |err|
                    return self.refuse(operation, .entropy, err, .local_resource_exhausted);
                candidate.replaceCustomModel(
                    value,
                    provider_revision,
                    catalog_generation,
                ) catch |err| return .rejected(mapRegistryError(err));
            },
            .remove_custom_model => |value| {
                const current = findProviderView(candidate.views(), value.selection.source_id) orelse
                    return .rejected(.provider_not_found);
                const provider_revision = self.freshGeneration(current.provider_revision) catch |err|
                    return self.refuse(operation, .entropy, err, .local_resource_exhausted);
                const catalog_generation = self.freshGeneration(current.catalog_generation) catch |err|
                    return self.refuse(operation, .entropy, err, .local_resource_exhausted);
                candidate.removeCustomModel(
                    value,
                    provider_revision,
                    catalog_generation,
                ) catch |err| return .rejected(mapRegistryError(err));
            },
        }
        var result = self.commitCandidate(&candidate, true, .authority, operation);
        // Only a provider's update or removal can change a source's identity.
        if (result.accepted) result.authority_changed = switch (command) {
            .update => |value| value.selection.source_id,
            .remove => |value| value.source_id,
            else => null,
        };
        return result;
    }

    pub fn completeTest(
        self: *Runtime,
        command: contract.CustomModelTestCommand,
        result: contract.CustomModelTestResult,
    ) contract.CommandResult {
        self.assertMainThread();
        if (!self.store_healthy) return .rejected(.persistence_unavailable);
        var candidate = self.registry.clone() catch |err| return .rejected(mapRegistryError(err));
        defer candidate.deinit();
        candidate.completeTest(command, result == .connected) catch |err|
            return .rejected(mapRegistryError(err));
        const committed = self.commitCandidate(&candidate, true, .authority, .complete_test);
        // Only a result the model now shows is recorded; a stale one changed
        // nothing.
        if (committed.accepted) switch (result) {
            .connected => {},
            .failed => |failure| self.recordTestFailed(failure),
        };
        return committed;
    }

    const TestStage = enum { probe, start };

    /// A custom model's test that failed, once, with what the Provider
    /// answered or where it failed. The person sees only that it failed. A
    /// probe cancelled while closing is no verdict and is not recorded.
    fn recordTestFailed(self: *const Runtime, failure: contract.CustomModelTestFailure) void {
        const origin: log.Origin = switch (failure.reason) {
            .cancelled => return,
            // The key, the address and the model are what the person entered.
            .provider_rejected => if (failure.category) |category| switch (category) {
                .unauthorized, .forbidden, .invalid_request, .not_found => log.Origin.user,
                .rate_limited, .provider_failure => .external_service,
                .other => .unknown,
            } else .external_service,
            .invalid_result => .external_service,
            .timed_out => .unknown,
            .run_failed => if (failure.transport != null) log.Origin.environment else .internal,
            .invalid_input, .not_started => .internal,
        };
        const sink = self.log_sink orelse return;
        sink.record(.warn, .@"models.operation_failed", .{
            .operation = Operation.test_model,
            .stage = if (failure.reason == .not_started) TestStage.start else TestStage.probe,
            .reason = failure.reason,
            .http_status = failure.http_status,
            .category = failure.category,
            .transport = failure.transport,
            .@"error" = failure.err,
            .origin = origin,
        });
    }

    /// A test that could not start because its key could not be read or its
    /// request could not be configured.
    pub fn recordTestStartRefused(self: *const Runtime, err: anyerror) void {
        const origin: log.Origin = switch (err) {
            // The vault holds no key for a Provider that says it has one,
            // which resolveModel takes for a missing credential, or the
            // model now serves another dialect: state, not a failure.
            error.CredentialNotFound, error.ProtocolChanged => return,
            // A key stored empty or unusable as a header, a request that
            // cannot be configured, or no memory.
            error.InvalidProvider, error.InvalidExecutionConfig, error.OutOfMemory => .internal,
            error.CredentialStoreUnavailable => .environment,
            // Every other refusal is the credential vault's own.
            else => log.storageFailureOrigin(err),
        };
        const sink = self.log_sink orelse return;
        sink.record(.warn, .@"models.operation_failed", .{
            .operation = Operation.test_model,
            .stage = TestStage.start,
            .reason = contract.ManagementError.test_unavailable,
            .@"error" = err,
            .origin = origin,
        });
    }

    /// Recovers the Models canonical store without destroying a valid current
    /// schema. Anything else is replaced with the current empty schema after
    /// the person explicitly asked, its bytes set aside first.
    pub fn resetStore(self: *Runtime) contract.CommandResult {
        self.assertMainThread();
        if (self.store == null or self.store_healthy)
            return .rejected(.persistence_unavailable);
        const store = if (self.store) |*value| value else return .rejected(.persistence_unavailable);
        const bytes_optional = store.loadAllocWithCause(self.allocator) catch |err| return switch (err) {
            // Too large to read here: set aside as it is, unread.
            error.TooLarge => self.installEmpty(store, .too_large),
            error.OutOfMemory => self.refuse(.reset_store, .load, err, .local_resource_exhausted),
            else => self.refuse(.reset_store, .load, err, .persistence_unavailable),
        };
        if (bytes_optional) |bytes| {
            defer self.allocator.free(bytes);
            // An empty file names no key and holds nothing to keep.
            if (bytes.len == 0) return self.installEmpty(store, .missing);
            var restored = registry_impl.decode(self.allocator, bytes) catch |err| {
                if (err == error.OutOfMemory) return .rejected(.local_resource_exhausted);
                if (registry_impl.isRetiredCanonical(self.allocator, bytes)) return self.installEmpty(store, .{ .retired = bytes });
                return self.installEmpty(store, .{ .unreadable = bytes });
            };
            defer restored.deinit();
            if (restored.reconcileInterruptedTests()) {
                const reconciled = registry_impl.encodeAlloc(self.allocator, &restored) catch |err|
                    return self.refuse(.reset_store, .encode, err, mapRegistryError(err));
                defer self.allocator.free(reconciled);
                if (commitCanonical(self.allocator, store, reconciled).failure()) |err|
                    return self.refuse(.reset_store, .commit, err, .persistence_unavailable);
            }
            self.registry.replace(&restored);
            self.setStoreHealthy(true, .unknown);
            // The catalog never depended on this file. Its record is not
            // written back yet: an older version's generation in it is for
            // the adoption that follows a reset to find.
            if (self.metask_source == null) self.metask_source = MetaskSource.fromRecord(self.registry.metaskSource());
            self.reset_notice = .none;
            self.drainCredentialCleanup();
            return .acceptedResult();
        }
        return self.installEmpty(store, .missing);
    }

    /// What an empty store replaces, and so what is kept and cleaned.
    const EmptySource = union(enum) {
        /// No file, or an empty one: nothing to keep.
        missing,
        /// A retired schema, cut over without anyone asking: set aside, its
        /// keys kept.
        retired: []const u8,
        /// A file this version cannot decode, discarded at the person's
        /// word: set aside, its keys kept and reported.
        unreadable: []const u8,
        /// A file too large to read here: set aside unread, reported.
        too_large,
    };

    fn installEmpty(self: *Runtime, store: *registry_impl.FileStore, source: EmptySource) contract.CommandResult {
        self.replaceWithEmpty(store, source) catch |err| return self.refuse(.reset_store, .replace, err, switch (err) {
            error.OutOfMemory, error.Capacity, error.InvalidProvider, error.GenerationMismatch, error.ProviderNotFound, error.ModelNotFound, error.InvalidData => mapRegistryError(err),
            else => .persistence_unavailable,
        });
        return .acceptedResult();
    }

    fn replaceWithEmpty(self: *Runtime, store: *registry_impl.FileStore, source: EmptySource) !void {
        // A file set aside keeps every key it names, and so do the providers
        // memory read from it: whoever repairs the copy finds them still in
        // the credential store. Only deletions already owed go ahead.
        var candidate = switch (source) {
            .missing => try self.registry.resetCandidate(),
            .retired, .unreadable, .too_large => try self.registry.pendingDeletionsCandidate(),
        };
        defer candidate.deinit();
        const retained = switch (source) {
            .missing, .retired => false,
            .unreadable, .too_large => true,
        };
        // The empty store records the Metask source memory holds: the
        // catalog in hand stays, and so does its account's identity.
        // Whatever can fail without writing is done before the original
        // is set aside.
        if (self.metask_source) |*metask|
            try candidate.configureMetaskSource(metask.principal.view(), metask.generation);
        const encoded = try registry_impl.encodeAlloc(self.allocator, &candidate);
        defer self.allocator.free(encoded);
        var aside_name: [80]u8 = undefined;
        var aside: ?[]const u8 = null;
        switch (source) {
            .missing => {},
            .retired, .unreadable => |bytes| try store.quarantine(bytes),
            .too_large => aside = try store.quarantineFile(&aside_name),
        }
        if (commitCanonical(self.allocator, store, encoded).failure()) |err| {
            // A file set aside unread goes back, so the next reset or start
            // finds it as it was; a copy left the original in place.
            if (aside) |name| store.restoreQuarantined(name);
            return err;
        }
        self.registry.replace(&candidate);
        self.setStoreHealthy(true, .unknown);
        self.reset_notice = if (retained) .credentials_retained else .none;
        self.drainCredentialCleanup();
    }

    pub fn createWithCredential(
        self: *Runtime,
        secret: []const u8,
        spec: contract.CustomProviderSpec,
    ) contract.CommandResult {
        if (spec.builtin_provider_id != null)
            return .rejected(.invalid_provider);
        return self.createWithResolvedCredential(secret, spec);
    }

    pub fn createBuiltinWithCredential(
        self: *Runtime,
        secret: []const u8,
        provider_id: contract.BuiltinProviderId,
        base_url: []const u8,
        initial_model: ?contract.CustomModelInput,
    ) contract.CommandResult {
        const definition = builtin_providers.find(provider_id);
        const endpoint = contract.completionEndpointFromBaseUrlAlloc(
            self.allocator,
            definition.protocol,
            base_url,
        ) catch return .rejected(.invalid_provider);
        defer self.allocator.free(endpoint);
        var spec = definition.spec(endpoint);
        spec.initial_model = initial_model;
        return self.createWithResolvedCredential(secret, spec);
    }

    pub fn updateBuiltinBaseUrl(
        self: *Runtime,
        selection: contract.CustomProviderSelectionCommand,
        base_url: []const u8,
    ) contract.CommandResult {
        self.assertMainThread();
        if (!self.store_healthy) return .rejected(.persistence_unavailable);
        var candidate = self.registry.clone() catch |err|
            return .rejected(mapRegistryError(err));
        defer candidate.deinit();
        const current = findProviderView(candidate.views(), selection.source_id) orelse
            return .rejected(.provider_not_found);
        if (current.provider_revision != selection.expected_provider_revision)
            return .rejected(.generation_mismatch);
        const builtin_provider_id = current.builtin_provider_id orelse
            return .rejected(.invalid_provider);
        const definition = builtin_providers.find(builtin_provider_id);
        const endpoint = contract.completionEndpointFromBaseUrlAlloc(
            self.allocator,
            definition.protocol,
            base_url,
        ) catch return .rejected(.invalid_provider);
        defer self.allocator.free(endpoint);
        if (std.mem.eql(u8, current.normalized_base_url, endpoint))
            return .acceptedResult();
        const provider_revision = self.freshGeneration(current.provider_revision) catch |err|
            return self.refuse(.update_base_url, .entropy, err, .local_resource_exhausted);
        const source_generation = self.freshGeneration(
            candidate.sourceGenerationForProvider(current.id) orelse
                return .rejected(.provider_not_found),
        ) catch |err| return self.refuse(.update_base_url, .entropy, err, .local_resource_exhausted);
        candidate.update(.{
            .selection = selection,
            .spec = definition.spec(endpoint),
        }, provider_revision, source_generation) catch |err|
            return .rejected(mapRegistryError(err));
        return self.commitCandidate(&candidate, true, .authority, .update_base_url);
    }

    fn createWithResolvedCredential(
        self: *Runtime,
        secret: []const u8,
        spec: contract.CustomProviderSpec,
    ) contract.CommandResult {
        self.assertMainThread();
        if (!self.store_healthy) return .rejected(.persistence_unavailable);
        contract.validateCustomProviderSpec(spec) catch return .rejected(.invalid_provider);
        if (secret.len == 0 or secret.len > contract.Limits.credential_bytes or !http_contract.validHeaderValue(secret))
            return .rejected(.invalid_provider);
        const vault = self.credential_vault orelse return .rejected(.capture_unavailable);
        var slot_storage: [ports.credential_slot_bytes]u8 = undefined;
        const operation: Operation = .create_provider;
        const slot_id = vault.generateSlot(&slot_storage) catch |err|
            return self.refuse(operation, .credential, err, .credential_write_failed);

        var reserved = self.registry.clone() catch |err| return .rejected(mapRegistryError(err));
        defer reserved.deinit();
        reserved.reserveCredentialDeletion(slot_id) catch |err| return .rejected(mapRegistryError(err));
        const reserve_result = self.commitCandidate(&reserved, false, .bookkeeping, operation);
        if (!reserve_result.accepted) return reserve_result;

        vault.store(slot_id, secret) catch |err| {
            self.drainCredentialCleanup();
            return self.refuse(operation, .credential, err, .credential_write_failed);
        };
        var committed = self.registry.clone() catch |err| {
            self.drainCredentialCleanup();
            return .rejected(mapRegistryError(err));
        };
        defer committed.deinit();
        const provider_revision = self.freshGeneration(0) catch |err| {
            self.drainCredentialCleanup();
            return self.refuse(operation, .entropy, err, .local_resource_exhausted);
        };
        const source_generation = self.freshGeneration(provider_revision) catch |err| {
            self.drainCredentialCleanup();
            return self.refuse(operation, .entropy, err, .local_resource_exhausted);
        };
        const catalog_generation = self.freshGeneration(source_generation) catch |err| {
            self.drainCredentialCleanup();
            return self.refuse(operation, .entropy, err, .local_resource_exhausted);
        };
        committed.create(.{
            .provider_id = slot_id,
            .spec = spec,
            .credential_slot = .{ .id = slot_id },
        }, provider_revision, source_generation, catalog_generation) catch |err| {
            self.drainCredentialCleanup();
            return .rejected(mapRegistryError(err));
        };
        committed.completeCredentialDeletion(slot_id) catch |err| {
            self.drainCredentialCleanup();
            return self.refuse(operation, .registry, err, .invalid_provider);
        };
        var result = self.commitCandidate(&committed, true, .authority, operation);
        if (!result.accepted) {
            if (self.store_healthy) self.drainCredentialCleanup();
            return result;
        }
        // The new source as committed: the view publishes the same values.
        result.created = .of(findProviderView(self.registry.views(), slot_id).?);
        return result;
    }

    /// Replaces a credential using a fail-closed two-commit transaction:
    /// first revoke durable readiness, then write the Host secret, and only
    /// then publish a fresh source authority. A partial failure therefore
    /// leaves a repairable non-runnable provider, never stale readiness.
    pub fn replaceCredential(
        self: *Runtime,
        secret: []const u8,
        selection: contract.CustomProviderSelectionCommand,
    ) contract.CommandResult {
        self.assertMainThread();
        if (!self.store_healthy) return .rejected(.persistence_unavailable);
        if (secret.len == 0 or secret.len > contract.Limits.credential_bytes or !http_contract.validHeaderValue(secret))
            return .rejected(.invalid_provider);
        const vault = self.credential_vault orelse return .rejected(.capture_unavailable);

        var revoked = self.registry.clone() catch
            return .rejected(.local_resource_exhausted);
        defer revoked.deinit();
        revoked.markCredentialMissing(selection) catch |err|
            return .rejected(mapRegistryError(err));
        const revoke_result = self.commitCandidate(&revoked, false, .authority, .replace_credential);
        if (!revoke_result.accepted) return revoke_result;

        vault.store(selection.source_id, secret) catch |err|
            return self.refuse(.replace_credential, .credential, err, .credential_write_failed);

        const current = findProviderView(self.registry.views(), selection.source_id) orelse
            return .rejected(.provider_not_found);
        var restored = self.registry.clone() catch
            return .rejected(.local_resource_exhausted);
        defer restored.deinit();
        const provider_revision = self.freshGeneration(current.provider_revision) catch |err|
            return self.refuse(.replace_credential, .entropy, err, .local_resource_exhausted);
        const source_generation = self.freshGeneration(current.source_generation) catch |err|
            return self.refuse(.replace_credential, .entropy, err, .local_resource_exhausted);
        restored.restoreCredential(selection, provider_revision, source_generation) catch |err|
            return .rejected(mapRegistryError(err));
        return self.commitCandidate(&restored, true, .authority, .replace_credential);
    }

    pub fn nextGeneration(self: *Runtime, current_generation: u64) !u64 {
        return self.freshGeneration(current_generation);
    }

    fn freshGeneration(self: *Runtime, current_generation: u64) !u64 {
        self.assertMainThread();
        while (true) {
            var bytes: [@sizeOf(u64)]u8 = undefined;
            try std.Io.randomSecure(self.io, &bytes);
            const generation = std.mem.readInt(u64, &bytes, .big);
            if (generation != 0 and generation != current_generation) return generation;
        }
    }

    /// Empties the Metask catalog and forgets the account; front or back stays.
    fn clearMetask(self: *Runtime, signed_out: bool) void {
        self.dropMetaskContent();
        self.metask.principal = .{};
        self.metask.followed_generation = 0;
        self.metask.signed_out = signed_out;
        self.metask.load = .none;
        self.metask.request = null;
        self.metask.next = .none;
    }

    fn dropMetaskContent(self: *Runtime) void {
        if (self.metask.catalog) |*catalog| catalog.deinit();
        self.metask.catalog = null;
        self.metask.generation = 0;
        if (self.metask_public_catalog) |public_catalog| public_catalog.clear();
    }

    pub fn resolveProbeCandidate(
        self: *Runtime,
        command: contract.CustomModelTestCommand,
    ) !contract.OwnedSourceCandidate {
        self.assertMainThread();
        // The Provider, its generations, whether it is enabled and its key
        // ready, and its model are the state the person sees: a test they
        // refuse is no failure.
        const binding = try self.registry.probeBinding(command);
        return self.resolveBindingCandidate(binding) catch |err| {
            self.recordTestStartRefused(err);
            return err;
        };
    }

    /// Produces a complete owned execution candidate for an explicit model.
    /// A stale/unavailable target never falls back to the global selection.
    pub fn resolveModel(
        self: *Runtime,
        target: contract.ModelRef,
        expected_source_generation: u64,
        expected_catalog_generation: u64,
    ) ResolveError!?contract.OwnedSourceCandidate {
        const facts = (self.exact(target, expected_source_generation, expected_catalog_generation) orelse return null).target;
        if (std.mem.eql(u8, target.source_id, contract.metask_source_id)) {
            var storage: MetaskCredentialStorage = .{};
            defer storage.zero();
            const credential = (try self.readMetaskCredential(&storage)) orelse return null;
            const catalog = if (self.metask.catalog) |*value| value else return null;
            var candidate = catalog.prepareSourceCandidate(target.model_id, expected_source_generation, credential.token) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.InvalidProvider,
            };
            // The token and its Account generation were taken together.
            candidate.credential_generation = credential.generation;
            return candidate;
        }
        const provider = findProviderView(self.registry.views(), target.source_id) orelse return null;
        const binding: ModelBinding = .{
            .provider_id = provider.id,
            .model_id = target.model_id,
            .protocol = facts.protocol,
            .normalized_base_url = provider.normalized_base_url,
            .provider_revision = provider.provider_revision,
            .source_generation = provider.source_generation,
        };
        return self.resolveBindingCandidate(binding) catch |err| switch (err) {
            error.CredentialNotFound => {
                self.markCredentialMissing(binding);
                return null;
            },
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidProvider => error.InvalidProvider,
            // Every other refusal is the credential vault's own: its store
            // cannot be read now.
            else => error.CredentialStoreUnavailable,
        };
    }

    /// `resolveModel` for a binding's route: the candidate for a model that
    /// now serves another wire dialect is `error.ProtocolChanged`.
    pub fn resolveRoute(
        self: *Runtime,
        target: contract.ModelRef,
        route: contract.Route,
        expected_catalog_generation: u64,
    ) ResolveError!?contract.OwnedSourceCandidate {
        var candidate = (try self.resolveModel(target, route.source_generation, expected_catalog_generation)) orelse return null;
        if (candidate.input().target.protocol != route.protocol) {
            candidate.deinit();
            return error.ProtocolChanged;
        }
        return candidate;
    }

    fn resolveBindingCandidate(
        self: *Runtime,
        binding: registry_impl.Registry.ModelBinding,
    ) !contract.OwnedSourceCandidate {
        const vault = self.credential_vault orelse return error.CredentialStoreUnavailable;
        var secret_storage: [contract.Limits.credential_bytes]u8 = undefined;
        defer std.crypto.secureZero(u8, &secret_storage);
        const stored = (try vault.get(binding.provider_id, &secret_storage)) orelse
            return error.CredentialNotFound;
        const secret = std.mem.trim(u8, stored, " \t");
        if (secret.len == 0 or !http_contract.validHeaderValue(secret)) return error.InvalidProvider;
        var declarations: [contract.max_model_declarations]contract.ModelDeclaration = undefined;
        var owned_declarations = try contract.OwnedModelDeclarations.copy(self.allocator, self.registry.modelDeclarations(binding.provider_id, &declarations));
        errdefer owned_declarations.deinit();
        var model_id: ?[]u8 = try self.allocator.dupe(u8, binding.model_id);
        errdefer if (model_id) |bytes| self.allocator.free(bytes);
        var normalized_base_url: ?[]u8 = try self.allocator.dupe(u8, binding.normalized_base_url);
        errdefer if (normalized_base_url) |bytes| self.allocator.free(bytes);
        const credential = try self.allocator.dupe(u8, secret);
        const transferred_model = model_id.?;
        const transferred_url = normalized_base_url.?;
        model_id = null;
        normalized_base_url = null;
        var result = try contract.OwnedSourceCandidate.initOwned(
            self.allocator,
            .custom_provider,
            binding.protocol,
            transferred_model,
            transferred_url,
            binding.source_generation,
            credential,
            binding.provider_id,
        );
        result.model_declarations = owned_declarations.take();
        return result;
    }

    /// `operation` names the change a person asked for, whose failure this
    /// records; bookkeeping no one asked for passes null.
    fn commitCandidate(
        self: *Runtime,
        candidate: *registry_impl.Registry,
        drain_cleanup: bool,
        class: CommitClass,
        operation: ?Operation,
    ) contract.CommandResult {
        const encoded = registry_impl.encodeAlloc(self.allocator, candidate) catch |err|
            return self.refuse(operation, .encode, err, mapRegistryError(err));
        defer self.allocator.free(encoded);
        const store = if (self.store) |*value| value else return .rejected(.persistence_unavailable);
        switch (commitCanonical(self.allocator, store, encoded)) {
            .committed => {},
            .not_committed => |err| return self.refuse(operation, .commit, err, .persistence_unavailable),
            .unresolved => |err| {
                if (class == .authority) self.setStoreHealthy(false, log.storageFailureOrigin(err));
                return self.refuse(operation, .commit, err, .persistence_unavailable);
            },
        }
        self.registry.replace(candidate);
        if (drain_cleanup) self.drainCredentialCleanup();
        return .acceptedResult();
    }

    /// Answers a change that failed with `code`, and records it once.
    fn refuse(self: *const Runtime, operation: ?Operation, stage: FailureStage, err: anyerror, code: contract.ManagementError) contract.CommandResult {
        self.recordFailure(operation, stage, err, code);
        return .rejected(code);
    }

    /// One record of a change a person asked for that failed: where, the
    /// answer they got, and the error behind it.
    fn recordFailure(self: *const Runtime, operation: ?Operation, stage: FailureStage, err: anyerror, reason: anytype) void {
        const known = operation orelse return;
        const sink = self.log_sink orelse return;
        sink.record(.@"error", .@"models.operation_failed", .{
            .operation = known,
            .stage = stage,
            .reason = reason,
            .@"error" = err,
            .origin = switch (stage) {
                // The bytes MetaWork builds and its own registry are its own.
                .encode, .registry => log.Origin.internal,
                .entropy, .credential, .commit, .load, .replace => if (err == error.OutOfMemory) log.Origin.internal else log.storageFailureOrigin(err),
            },
        });
    }

    fn setStoreHealthy(self: *Runtime, healthy: bool, origin: log.Origin) void {
        const from: contract.PersistenceHealth = if (self.store_healthy) .ready else .recovery_required;
        const to: contract.PersistenceHealth = if (healthy) .ready else .recovery_required;
        log.storageHealthChanged(self.log_sink, .models, from, to, origin);
        self.store_healthy = healthy;
    }

    fn restore(self: *Runtime, absolute_directory: []const u8) void {
        // Only what this start reads is known: a file it cannot read or
        // decode lists no provider, whatever an earlier start had.
        var empty = registry_impl.Registry.init(self.allocator);
        self.registry.replace(&empty);
        empty.deinit();
        self.metask_source = null;
        self.reset_notice = .none;
        self.store = registry_impl.FileStore.init(self.io, absolute_directory) catch |err| {
            log.storageOpenFailed(self.log_sink, .models, err);
            return;
        };
        self.store_healthy = true;
        defer if (self.store_healthy) log.storageOpened(self.log_sink, .models, registry_impl.schema_version, 0);
        const bytes_optional = self.store.?.loadAllocWithCause(self.allocator) catch |err| {
            log.storageOpenFailed(self.log_sink, .models, err);
            self.store_healthy = false;
            return;
        };
        const bytes = bytes_optional orelse {
            self.initializeEmptyStore();
            return;
        };
        defer self.allocator.free(bytes);
        var restored = registry_impl.decode(self.allocator, bytes) catch |err| {
            const schema = registry_impl.canonicalSchema(self.allocator, bytes) orelse 0;
            if (schema == 1 or schema == 2) {
                self.replaceWithEmpty(&self.store.?, .{ .retired = bytes }) catch |cause| {
                    self.store_healthy = false;
                    log.storageOpenFailed(self.log_sink, .models, cause);
                };
                return;
            }
            self.store_healthy = false;
            log.storageOpenFailed(self.log_sink, .models, if (schema > registry_impl.schema_version) error.VersionUnknown else err);
            return;
        };
        self.installRestored(&restored);
    }

    fn installRestored(self: *Runtime, restored: *registry_impl.Registry) void {
        if (restored.reconcileInterruptedTests()) {
            const reconciled = registry_impl.encodeAlloc(self.allocator, restored) catch |err| {
                log.storageOpenFailed(self.log_sink, .models, err);
                self.store_healthy = false;
                self.registry.replace(restored);
                restored.deinit();
                return;
            };
            defer self.allocator.free(reconciled);
            if (commitCanonical(self.allocator, &self.store.?, reconciled).failure()) |err| {
                log.storageOpenFailed(self.log_sink, .models, err);
                self.store_healthy = false;
            }
        }
        self.registry.replace(restored);
        restored.deinit();
        self.metask_source = MetaskSource.fromRecord(self.registry.metaskSource());
        self.drainCredentialCleanup();
    }

    fn initializeEmptyStore(self: *Runtime) void {
        var empty = registry_impl.Registry.init(self.allocator);
        defer empty.deinit();
        const encoded = registry_impl.encodeAlloc(self.allocator, &empty) catch |err| {
            log.storageOpenFailed(self.log_sink, .models, err);
            self.store_healthy = false;
            return;
        };
        defer self.allocator.free(encoded);
        if (commitCanonical(self.allocator, &self.store.?, encoded).failure()) |err| {
            log.storageOpenFailed(self.log_sink, .models, err);
            self.store_healthy = false;
            return;
        }
        self.registry.replace(&empty);
    }

    /// Records a key the store no longer has. When that cannot be recorded
    /// nothing else is withdrawn: the resolution that found it already
    /// failed, and the next one finds it again. Only an outcome nobody can
    /// confirm leaves the Custom part untrusted.
    fn markCredentialMissing(self: *Runtime, binding: registry_impl.Registry.ModelBinding) void {
        var candidate = self.registry.clone() catch return;
        defer candidate.deinit();
        candidate.markCredentialMissing(.{
            .source_id = binding.provider_id,
            .expected_provider_revision = binding.provider_revision,
        }) catch return;
        _ = self.commitCandidate(&candidate, false, .authority, null);
    }

    fn drainCredentialCleanup(self: *Runtime) void {
        if (!self.store_healthy) return;
        const vault = self.credential_vault orelse return;
        var snapshot: std.ArrayList([]u8) = .empty;
        defer {
            for (snapshot.items) |provider_id| self.allocator.free(provider_id);
            snapshot.deinit(self.allocator);
        }
        snapshot.ensureTotalCapacity(
            self.allocator,
            self.registry.credentialDeletions().len,
        ) catch return;
        for (self.registry.credentialDeletions()) |provider_id| {
            const owned = self.allocator.dupe(u8, provider_id) catch return;
            snapshot.appendAssumeCapacity(owned);
        }
        for (snapshot.items) |provider_id| {
            vault.delete(provider_id) catch continue;
            var candidate = self.registry.clone() catch continue;
            defer candidate.deinit();
            candidate.completeCredentialDeletion(provider_id) catch continue;
            // Either file asks to delete a key that is gone already: a
            // tombstone that stays in memory is only tried once more.
            _ = self.commitCandidate(&candidate, false, .bookkeeping, null);
        }
    }

    /// The Metask credential of this moment, for the account whose catalog
    /// Models holds. Null when none may be used now or it is another account's.
    fn readMetaskCredential(self: *const Runtime, storage: *MetaskCredentialStorage) std.mem.Allocator.Error!?ports.MetaskCredential {
        const source = self.metask_credentials orelse return null;
        const credential = (try source.read(&storage.account, &storage.token)) orelse return null;
        if (credential.generation == 0 or credential.token.len == 0 or
            !std.mem.eql(u8, credential.account, self.metask.principal.view())) return null;
        return credential;
    }

    fn assertMainThread(self: *const Runtime) void {
        std.debug.assert(std.Thread.getCurrentId() == self.main_thread_id);
    }
};

test "Task model menu availability agrees with the Renderer fixture" {
    const Case = struct {
        persistenceHealth: contract.PersistenceHealth,
        customState: contract.CustomProviderState,
        customEnabled: bool,
        metaskCatalog: contract.CatalogState,
        menuSources: []const []const u8,
        availability: []const u8,
    };
    const fixture = @import("product_models_contract_fixture").task_model_menu;
    const cases = try std.json.parseFromSlice([]const Case, std.testing.allocator, fixture, .{});
    defer cases.deinit();
    for (cases.value) |entry| {
        const providers = [_]contract.ProviderView{.{
            .id = contract.metask_source_id,
            .display_name = "Metask",
            .recommended = true,
            .catalog_state = entry.metaskCatalog,
            .models = &.{.{ .id = "model", .display_name = "Model" }},
            .source_generation = 1,
            .catalog_generation = 1,
        }};
        const custom = [_]contract.CustomProviderView{.{
            .id = "other",
            .display_name = "Other",
            .protocol = .openai_responses,
            .normalized_base_url = "https://example.com/v1/responses",
            .state = entry.customState,
            .credential_status = .ready,
            .enabled = entry.customEnabled,
            .models = &.{.{
                .id = "model",
                .test_status = if (entry.customState == .ready) .connected else .untested,
                .ready = entry.customState == .ready,
            }},
            .provider_revision = 1,
            .source_generation = 1,
            .catalog_generation = 1,
        }};
        const models: contract.ModelsView = .{
            .availability = .ready,
            .persistence_health = entry.persistenceHealth,
            .providers = &providers,
            .custom_providers = &custom,
        };
        try std.testing.expectEqualStrings(entry.availability, @tagName(Runtime.selectionCatalogAvailability(models)));
    }
}

fn mapRegistryError(err: anyerror) contract.ManagementError {
    return switch (err) {
        error.ProviderNotFound => .provider_not_found,
        error.GenerationMismatch => .generation_mismatch,
        error.ModelNotFound => .model_not_found,
        error.Capacity => .capacity,
        error.OutOfMemory => .local_resource_exhausted,
        else => .invalid_provider,
    };
}

fn findProviderView(
    views: []const contract.CustomProviderView,
    provider_id: []const u8,
) ?contract.CustomProviderView {
    for (views) |view|
        if (std.mem.eql(u8, view.id, provider_id)) return view;
    return null;
}

const CanonicalCommitTestStore = struct {
    const Mode = enum {
        committed,
        write_failed,
        unknown_match,
        unknown_different,
        unknown_missing,
        unknown_read_failed,
    };

    mode: Mode,
    target: []const u8 = &.{},
    read_count: usize = 0,

    fn commitWithCause(self: *@This(), bytes: []const u8) registry_impl.FileStoreError!void {
        self.target = bytes;
        return switch (self.mode) {
            .committed => {},
            .write_failed => error.WriteFailed,
            .unknown_match,
            .unknown_different,
            .unknown_missing,
            .unknown_read_failed,
            => error.PersistenceOutcomeUnknown,
        };
    }

    fn loadAllocWithCause(
        self: *@This(),
        allocator: std.mem.Allocator,
    ) (registry_impl.FileStoreError || std.mem.Allocator.Error)!?[]u8 {
        self.read_count += 1;
        return switch (self.mode) {
            .unknown_match => try allocator.dupe(u8, self.target),
            .unknown_different => try allocator.dupe(u8, "different-canonical"),
            .unknown_missing => null,
            .unknown_read_failed => error.ReadFailed,
            .committed, .write_failed => unreachable,
        };
    }
};

test "canonical commit resolves only an exact outcome-unknown readback" {
    const cases = [_]struct {
        mode: CanonicalCommitTestStore.Mode,
        expected: CanonicalCommitOutcome,
        expected_reads: usize,
    }{
        .{ .mode = .committed, .expected = .committed, .expected_reads = 0 },
        .{ .mode = .write_failed, .expected = .not_committed, .expected_reads = 0 },
        .{ .mode = .unknown_match, .expected = .committed, .expected_reads = 1 },
        .{ .mode = .unknown_different, .expected = .unresolved, .expected_reads = 1 },
        .{ .mode = .unknown_missing, .expected = .unresolved, .expected_reads = 1 },
        .{ .mode = .unknown_read_failed, .expected = .unresolved, .expected_reads = 1 },
    };
    for (cases) |case| {
        var store: CanonicalCommitTestStore = .{ .mode = case.mode };
        try std.testing.expectEqual(
            case.expected,
            std.meta.activeTag(commitCanonical(std.testing.allocator, &store, "candidate-canonical")),
        );
        try std.testing.expectEqual(case.expected_reads, store.read_count);
    }
}

test "unconfirmed preference commits reject memory without revoking unchanged source authority" {
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    defer runtime.deinit();
    try TestSupport.installMetaskDefault(&runtime, "principal", "synthetic-key", &.{.{ .id = "model-1", .display_name = "One" }}, "model-1", 1, 2, 3, 4);
    for ([_]CanonicalCommitOutcome{ .not_committed, .unresolved }) |outcome| {
        var candidate = try runtime.registry.clone();
        defer candidate.deinit();
        try candidate.rememberPreference(.{ .source_id = "metask", .model_id = "model-2" }, "Two", 5);
        try std.testing.expect(!runtime.finishPreferenceCommit(&candidate, outcome).accepted);
        try std.testing.expectEqualStrings("model-1", runtime.view().default_selection.?.model_id);
        try std.testing.expectEqual(@as(u64, 3), runtime.view().selection_revision);
        try std.testing.expectEqual(contract.PersistenceHealth.ready, runtime.view().persistence_health);
        try std.testing.expect(runtime.exact(.{ .source_id = "metask", .model_id = "model-1" }, 1, 4) != null);
    }
}

test "choosing the retained preference after an unknown commit confirms the canonical value" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    defer runtime.deinit();
    runtime.store = try registry_impl.FileStore.init(std.testing.io, root);
    try TestSupport.installMetaskDefault(&runtime, "principal", "synthetic-key", &.{
        .{ .id = "model-1", .display_name = "One" },
        .{ .id = "model-2", .display_name = "Two" },
    }, "model-1", 1, 2, 3, 4);

    var candidate = try runtime.registry.clone();
    defer candidate.deinit();
    try candidate.rememberPreference(.{ .source_id = "metask", .model_id = "model-2" }, "Two", 5);
    const encoded = try registry_impl.encodeAlloc(std.testing.allocator, &candidate);
    defer std.testing.allocator.free(encoded);
    try runtime.store.?.commit(encoded);
    // Model an installed candidate whose durability/readback could not be
    // confirmed, marked as rememberPreference marks it.
    const unknown = runtime.finishPreferenceCommit(&candidate, .unresolved);
    runtime.preference_unconfirmed = !unknown.accepted;
    try std.testing.expectEqualStrings("model-1", runtime.view().default_selection.?.model_id);
    try std.testing.expectEqual(contract.ModelsError.none, runtime.view().error_code);

    try std.testing.expect(runtime.rememberPreference(.{ .source_id = "metask", .model_id = "model-1" }).accepted);
    const saved = (try runtime.store.?.loadAlloc(std.testing.allocator)).?;
    defer std.testing.allocator.free(saved);
    var restored = try registry_impl.decode(std.testing.allocator, saved);
    defer restored.deinit();
    try std.testing.expectEqualStrings("model-1", restored.defaultSelection().?.model_id);
    try std.testing.expectEqualStrings("One", restored.default_display_name);
    try std.testing.expectEqualStrings("One", runtime.view().default_selection_display_name.?);
    try std.testing.expectEqual(contract.ModelsError.none, runtime.view().error_code);
    try std.testing.expect(runtime.exact(.{ .source_id = "metask", .model_id = "model-1" }, 1, 4) != null);
}

const TestVault = struct {
    const slot = "custom-provider-00000000000000000000000000000001";

    secret: [contract.Limits.credential_bytes]u8 = undefined,
    secret_len: usize = 0,
    present: bool = false,
    fail_store: bool = false,
    expected_secret_ptr: ?[*]const u8 = null,
    observed_direct_borrow: bool = false,

    fn port(self: *TestVault) ports.CredentialVault {
        return .{
            .context = self,
            .generate_slot_fn = generate,
            .store_fn = store,
            .get_fn = get,
            .delete_fn = delete,
        };
    }

    fn generate(_: *anyopaque, output: *[ports.credential_slot_bytes]u8) anyerror!void {
        @memcpy(output, slot);
    }

    fn store(context: *anyopaque, _: []const u8, secret: []const u8) anyerror!void {
        const self: *TestVault = @ptrCast(@alignCast(context));
        self.observed_direct_borrow = if (self.expected_secret_ptr) |expected|
            secret.ptr == expected
        else
            false;
        if (self.fail_store) return error.WriteFailed;
        if (secret.len > self.secret.len) return error.WriteFailed;
        @memcpy(self.secret[0..secret.len], secret);
        self.secret_len = secret.len;
        self.present = true;
    }

    fn get(context: *anyopaque, _: []const u8, output: []u8) anyerror!?[]const u8 {
        const self: *TestVault = @ptrCast(@alignCast(context));
        if (!self.present) return null;
        if (self.secret_len > output.len) return error.ReadFailed;
        @memcpy(output[0..self.secret_len], self.secret[0..self.secret_len]);
        return output[0..self.secret_len];
    }

    fn delete(context: *anyopaque, _: []const u8) anyerror!void {
        const self: *TestVault = @ptrCast(@alignCast(context));
        std.crypto.secureZero(u8, self.secret[0..self.secret_len]);
        self.secret_len = 0;
        self.present = false;
    }
};

const CleanupTestVault = struct {
    fail_id: []const u8 = &.{},
    calls: [8][contract.Limits.instance_id_bytes]u8 = undefined,
    call_lengths: [8]usize = @splat(0),
    call_count: usize = 0,

    fn port(self: *@This()) ports.CredentialVault {
        return .{
            .context = self,
            .generate_slot_fn = generate,
            .store_fn = store,
            .get_fn = get,
            .delete_fn = delete,
        };
    }

    fn generate(_: *anyopaque, _: *[ports.credential_slot_bytes]u8) anyerror!void {
        return error.Unavailable;
    }

    fn store(_: *anyopaque, _: []const u8, _: []const u8) anyerror!void {
        return error.Unavailable;
    }

    fn get(_: *anyopaque, _: []const u8, _: []u8) anyerror!?[]const u8 {
        return null;
    }

    fn delete(context: *anyopaque, provider_id: []const u8) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(context));
        const index = self.call_count;
        if (index >= self.calls.len or provider_id.len > self.calls[index].len)
            return error.Unavailable;
        @memcpy(self.calls[index][0..provider_id.len], provider_id);
        self.call_lengths[index] = provider_id.len;
        self.call_count += 1;
        if (std.mem.eql(u8, provider_id, self.fail_id)) return error.DeleteFailed;
    }

    fn call(self: *const @This(), index: usize) []const u8 {
        return self.calls[index][0..self.call_lengths[index]];
    }
};

test "credential cleanup skips failed tombstones and completes later IDs" {
    const cleanup_a = "custom-provider-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const cleanup_b = "custom-provider-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const cleanup_c = "custom-provider-cccccccccccccccccccccccccccccccc";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory_len = try tmp.dir.realPath(std.testing.io, &directory_storage);
    var vault: CleanupTestVault = .{ .fail_id = cleanup_a };
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    try runtime.start(directory_storage[0..directory_len], vault.port());
    defer {
        runtime.stop();
        runtime.deinit();
    }

    var candidate = try runtime.registry.clone();
    defer candidate.deinit();
    try candidate.reserveCredentialDeletion(cleanup_a);
    try candidate.reserveCredentialDeletion(cleanup_b);
    try candidate.reserveCredentialDeletion(cleanup_c);
    try std.testing.expect(runtime.commitCandidate(&candidate, false, .bookkeeping, null).accepted);

    runtime.drainCredentialCleanup();
    try std.testing.expectEqual(@as(usize, 3), vault.call_count);
    try std.testing.expectEqualStrings(cleanup_a, vault.call(0));
    try std.testing.expectEqualStrings(cleanup_b, vault.call(1));
    try std.testing.expectEqualStrings(cleanup_c, vault.call(2));
    try std.testing.expectEqual(@as(usize, 1), runtime.registry.credentialDeletions().len);
    try std.testing.expectEqualStrings(cleanup_a, runtime.registry.credentialDeletions()[0]);

    vault.fail_id = &.{};
    runtime.drainCredentialCleanup();
    try std.testing.expectEqual(@as(usize, 4), vault.call_count);
    try std.testing.expectEqualStrings(cleanup_a, vault.call(3));
    try std.testing.expectEqual(@as(usize, 0), runtime.registry.credentialDeletions().len);
}

fn createTestProviderWithModel(
    runtime: *Runtime,
    secret: []const u8,
    spec: contract.CustomProviderSpec,
    model: contract.CustomModelInput,
) !void {
    try std.testing.expect(runtime.createWithCredential(secret, spec).accepted);
    const providers = runtime.views();
    const provider = providers[providers.len - 1];
    try std.testing.expect(runtime.submitCommand(.{ .add_custom_model = .{
        .source_id = provider.id,
        .expected_provider_revision = provider.provider_revision,
        .expected_catalog_generation = provider.catalog_generation,
        .model = model,
    } }).accepted);
}

test "Models Runtime creates a connection and its first model in the same durable candidate" {
    for ([_]bool{ false, true }) |builtin_recipe| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var directory_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const directory_len = try tmp.dir.realPath(std.testing.io, &directory_storage);
        const directory = directory_storage[0..directory_len];
        var vault: TestVault = .{};
        {
            var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
            try runtime.start(directory, vault.port());
            defer {
                runtime.stop();
                runtime.deinit();
            }
            const invalid = runtime.createWithCredential("secret", .{
                .display_name = "Custom",
                .protocol = .openai_responses,
                .normalized_base_url = "https://example.com/responses",
                .initial_model = .{ .id = "" },
            });
            try std.testing.expect(!invalid.accepted);
            try std.testing.expect(!vault.present);
            try std.testing.expectEqual(@as(usize, 0), runtime.views().len);
            const result = if (builtin_recipe)
                runtime.createBuiltinWithCredential("secret", .deepseek, "https://api.deepseek.com", .{ .id = "deepseek-flash" })
            else
                runtime.createWithCredential("secret", .{
                    .display_name = "Custom",
                    .protocol = .openai_responses,
                    .normalized_base_url = "https://example.com/responses",
                    .initial_model = .{ .id = "deepseek-flash" },
                });
            try std.testing.expect(result.accepted);
            const source = runtime.views()[0];
            try std.testing.expectEqual(@as(usize, 1), source.models.len);
            try std.testing.expectEqualStrings("deepseek-flash", source.models[0].id);
            try std.testing.expect(!source.models[0].ready);
            try std.testing.expectEqual(contract.CustomModelTestStatus.untested, source.models[0].test_status);
            try std.testing.expect(runtime.view().default_selection == null);
            const persisted = (try runtime.store.?.loadAlloc(std.testing.allocator)).?;
            defer std.testing.allocator.free(persisted);
            try std.testing.expect(std.mem.indexOf(u8, persisted, "secret") == null);
        }
        var restored = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
        try restored.start(directory, vault.port());
        defer {
            restored.stop();
            restored.deinit();
        }
        try std.testing.expectEqual(@as(usize, 1), restored.views()[0].models.len);
        try std.testing.expectEqualStrings("deepseek-flash", restored.views()[0].models[0].id);
        try std.testing.expect(!restored.views()[0].models[0].ready);
        const saved = restored.views()[0];
        try std.testing.expect(restored.submitCommand(.{ .remove_custom_model = .{
            .selection = .{ .source_id = saved.id, .model_id = "deepseek-flash" },
            .expected_provider_revision = saved.provider_revision,
            .expected_catalog_generation = saved.catalog_generation,
        } }).accepted);
        try std.testing.expectEqual(@as(usize, 0), restored.views().len);
        try std.testing.expectEqual(@as(usize, 0), restored.registry.credentialDeletions().len);
        try std.testing.expect(!vault.present);
    }
}

test "a create names the source it committed, and a refused one names none" {
    for ([_]bool{ false, true }) |builtin_recipe| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var directory_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const directory_len = try tmp.dir.realPath(std.testing.io, &directory_storage);
        var vault: TestVault = .{};
        var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
        try runtime.start(directory_storage[0..directory_len], vault.port());
        defer {
            runtime.stop();
            runtime.deinit();
        }
        const spec: contract.CustomProviderSpec = .{
            .display_name = "Custom",
            .protocol = .openai_responses,
            .normalized_base_url = "https://example.com/responses",
            .initial_model = .{ .id = "model-a" },
        };
        const Create = struct {
            fn run(owner: *Runtime, recipe: bool, secret: []const u8, value: contract.CustomProviderSpec) contract.CommandResult {
                return if (recipe)
                    owner.createBuiltinWithCredential(secret, .deepseek, "https://api.deepseek.com", value.initial_model)
                else
                    owner.createWithCredential(secret, value);
            }
        };
        var invalid = spec;
        invalid.initial_model = .{ .id = "" };
        const refused = Create.run(&runtime, builtin_recipe, "secret", invalid);
        try std.testing.expect(!refused.accepted);
        try std.testing.expect(refused.created == null);
        vault.fail_store = true;
        const unstored = Create.run(&runtime, builtin_recipe, "secret", spec);
        try std.testing.expectEqual(contract.ManagementError.credential_write_failed, unstored.error_code.?);
        try std.testing.expect(unstored.created == null);
        vault.fail_store = false;

        const result = Create.run(&runtime, builtin_recipe, "secret", spec);
        try std.testing.expect(result.accepted);
        const created = result.created orelse return error.TestExpectedEqual;
        const source = runtime.views()[0];
        try std.testing.expectEqualStrings(TestVault.slot, created.id());
        try std.testing.expectEqualStrings(source.id, created.id());
        try std.testing.expectEqual(source.provider_revision, created.provider_revision);
        try std.testing.expectEqual(source.source_generation, created.source_generation);
        try std.testing.expectEqual(source.catalog_generation, created.catalog_generation);

        // The fixture's vault hands out the same slot again: refused, no source.
        const collision = Create.run(&runtime, builtin_recipe, "second-secret", spec);
        try std.testing.expect(!collision.accepted);
        try std.testing.expect(collision.created == null);
        try std.testing.expectEqual(@as(usize, 1), runtime.views().len);
    }
}

test "Models Runtime durably creates a Provider before its first model" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory_len = try tmp.dir.realPath(std.testing.io, &directory_storage);
    const directory = directory_storage[0..directory_len];
    var vault: TestVault = .{};

    {
        var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
        try runtime.start(directory, vault.port());
        defer {
            runtime.stop();
            runtime.deinit();
        }
        try std.testing.expect(runtime.createWithCredential("provider-secret", .{
            .display_name = "Provider without models",
            .protocol = .anthropic_messages,
            .normalized_base_url = "https://api.anthropic.com/v1/messages",
        }).accepted);
        const provider = runtime.views()[0];
        try std.testing.expectEqual(contract.CustomProviderState.configuring, provider.state);
        try std.testing.expectEqual(@as(usize, 0), provider.models.len);
        try std.testing.expect(vault.present);
        try std.testing.expect(runtime.view().default_selection == null);
        try std.testing.expect((try TestSupport.resolveFixtureSelection(&runtime)) == null);
    }

    {
        var restored = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
        try restored.start(directory, vault.port());
        defer {
            restored.stop();
            restored.deinit();
        }
        const providers = restored.views();
        try std.testing.expectEqual(@as(usize, 1), providers.len);
        try std.testing.expectEqual(@as(usize, 0), providers[0].models.len);
        try std.testing.expect(restored.exact(.{ .source_id = TestVault.slot, .model_id = "gpt-5" }, restored.views()[0].source_generation, restored.views()[0].catalog_generation) == null);
    }
}

test "built-in recipe fixes protocol and endpoint while rejecting credential slot collisions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory_len = try tmp.dir.realPath(std.testing.io, &directory_storage);
    var vault: TestVault = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    try runtime.start(directory_storage[0..directory_len], vault.port());
    defer {
        runtime.stop();
        runtime.deinit();
    }

    try std.testing.expect(runtime.createBuiltinWithCredential(
        "official-secret",
        .deepseek,
        builtin_providers.find(.deepseek).default_base_url,
        null,
    ).accepted);
    try std.testing.expectEqual(
        contract.BuiltinProviderId.deepseek,
        runtime.views()[0].builtin_provider_id.?,
    );
    // The fixture deliberately generates the same credential slot again.
    try std.testing.expect(!runtime.createBuiltinWithCredential(
        "second-secret",
        .deepseek,
        builtin_providers.find(.deepseek).default_base_url,
        null,
    ).accepted);

    const provider = runtime.views()[0];
    try std.testing.expectEqualStrings(
        "https://api.deepseek.com/chat/completions",
        provider.normalized_base_url,
    );
    try std.testing.expect(runtime.submitCommand(.{ .add_custom_model = .{
        .source_id = provider.id,
        .expected_provider_revision = provider.provider_revision,
        .expected_catalog_generation = provider.catalog_generation,
        .model = .{ .id = "deepseek-chat", .display_name = "DeepSeek Chat" },
    } }).accepted);
    const before_update = runtime.views()[0];
    const before_source_generation = before_update.source_generation;
    try std.testing.expect(runtime.updateBuiltinBaseUrl(.{
        .source_id = TestVault.slot,
        .expected_provider_revision = before_update.provider_revision,
    }, "https://gateway.example.com/deepseek/v1/").accepted);
    const updated = runtime.views()[0];
    try std.testing.expectEqualStrings(
        "https://gateway.example.com/deepseek/v1/chat/completions",
        updated.normalized_base_url,
    );
    try std.testing.expectEqualStrings("DeepSeek", updated.display_name);
    try std.testing.expectEqual(contract.Protocol.openai_chat_completions, updated.protocol);
    try std.testing.expect(updated.source_generation != before_source_generation);
    try std.testing.expectEqual(@as(usize, 1), updated.models.len);
    try std.testing.expectEqual(contract.CustomModelTestStatus.untested, updated.models[0].test_status);
}

test "Models Runtime owns durable custom providers and source resolution" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory_len = try tmp.dir.realPath(std.testing.io, &directory_storage);
    const directory = directory_storage[0..directory_len];
    var vault: TestVault = .{};

    {
        var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
        try runtime.start(directory, vault.port());
        defer {
            runtime.stop();
            runtime.deinit();
        }
        try createTestProviderWithModel(
            &runtime,
            "provider-secret",
            .{
                .display_name = "OpenAI",
                .protocol = .openai_responses,
                .normalized_base_url = "https://api.openai.com/v1/responses",
            },
            .{ .id = "gpt-5", .display_name = "GPT-5" },
        );
        const view = runtime.views()[0];
        try std.testing.expectEqualStrings(TestVault.slot, view.id);
        const selection: contract.CustomProviderSelectionCommand = .{
            // Registry views are borrowed until the next committed mutation.
            // Commands arrive with independently owned request bytes in
            // production, so keep this test selection independently stable.
            .source_id = TestVault.slot,
            .expected_provider_revision = view.provider_revision,
        };
        try std.testing.expect(runtime.submitCommand(.{ .test_model = .{
            .model = .{ .source_id = selection.source_id, .model_id = "gpt-5" },
            .expected_provider_revision = selection.expected_provider_revision,
            .expected_source_generation = view.source_generation,
            .expected_catalog_generation = view.catalog_generation,
        } }).accepted);
        try std.testing.expect(runtime.completeTest(.{
            .model = .{ .source_id = selection.source_id, .model_id = "gpt-5" },
            .expected_provider_revision = selection.expected_provider_revision,
            .expected_source_generation = view.source_generation,
            .expected_catalog_generation = view.catalog_generation,
        }, .connected).accepted);
        const provider = runtime.views()[0];
        try std.testing.expectEqual(contract.Protocol.openai_responses, runtime.exact(
            .{ .source_id = selection.source_id, .model_id = "gpt-5" },
            provider.source_generation,
            provider.catalog_generation,
        ).?.target.protocol);
        try std.testing.expect(runtime.exact(
            .{ .source_id = selection.source_id, .model_id = "missing-model" },
            provider.source_generation,
            provider.catalog_generation,
        ) == null);
        try std.testing.expect(runtime.exact(
            .{ .source_id = selection.source_id, .model_id = "gpt-5" },
            provider.source_generation + 1,
            provider.catalog_generation,
        ) == null);
        try std.testing.expect(runtime.rememberPreference(.{ .source_id = selection.source_id, .model_id = "gpt-5" }).accepted);
        try std.testing.expectEqualStrings(TestVault.slot, runtime.view().default_selection.?.source_id);
        try std.testing.expect(runtime.view().selection_revision != 0);
        var candidate = (try TestSupport.resolveFixtureSelection(&runtime)) orelse
            return error.TestUnexpectedResult;
        defer candidate.deinit();
        try std.testing.expectEqualStrings("provider-secret", candidate.input().api_key);
        try std.testing.expectEqual(contract.Protocol.openai_responses, candidate.input().target.protocol);
        try std.testing.expectEqual(provider.source_generation, candidate.input().source_generation);
    }

    {
        var restored = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
        try restored.start(directory, vault.port());
        defer {
            restored.stop();
            restored.deinit();
        }
        try std.testing.expectEqual(@as(usize, 1), restored.views().len);
        {
            var candidate = (try TestSupport.resolveFixtureSelection(&restored)) orelse
                return error.TestUnexpectedResult;
            defer candidate.deinit();
            try std.testing.expectEqualStrings("provider-secret", candidate.input().api_key);
            try std.testing.expectEqualStrings("custom_provider:" ++ TestVault.slot, candidate.input().target.provider_id);
        }

        const previous_selection_revision = restored.view().selection_revision;
        try TestVault.delete(&vault, TestVault.slot);
        try std.testing.expect((try TestSupport.resolveFixtureSelection(&restored)) == null);
        try std.testing.expect(restored.store_healthy);
        try std.testing.expect(restored.exact(.{ .source_id = TestVault.slot, .model_id = "gpt-5" }, restored.views()[0].source_generation, restored.views()[0].catalog_generation) == null);
        try std.testing.expect(restored.view().default_selection != null);
        try std.testing.expect(restored.view().selection_revision == previous_selection_revision);
        const missing = restored.views()[0];
        try std.testing.expectEqual(
            contract.CustomProviderCredentialStatus.missing,
            missing.credential_status,
        );
        try std.testing.expectEqual(contract.CustomProviderState.configuring, missing.state);
    }

    {
        var restarted = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
        try restarted.start(directory, vault.port());
        defer {
            restarted.stop();
            restarted.deinit();
        }
        try std.testing.expect(restarted.store_healthy);
        try std.testing.expectEqual(@as(usize, 1), restarted.views().len);
        try std.testing.expect(restarted.exact(.{ .source_id = TestVault.slot, .model_id = "gpt-5" }, restarted.views()[0].source_generation, restarted.views()[0].catalog_generation) == null);
        try std.testing.expect(restarted.view().default_selection != null);
        const missing = restarted.views()[0];
        try std.testing.expectEqual(
            contract.CustomProviderCredentialStatus.missing,
            missing.credential_status,
        );
        try std.testing.expectEqual(contract.CustomProviderState.configuring, missing.state);
    }
}

test "a custom model test that failed is recorded once with what the Provider answered" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path);
    var vault: TestVault = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    try runtime.start(path[0..length], vault.port());
    defer {
        runtime.stop();
        runtime.deinit();
    }
    try createTestProviderWithModel(&runtime, "custom-secret", .{
        .display_name = "Other connection",
        .protocol = .openai_responses,
        .normalized_base_url = "https://other.example.com/v1/responses",
    }, .{ .id = "other-model" });
    var records: log.testing.Records = .{ .only = .@"models.operation_failed" };
    runtime.log_sink = records.sink();
    defer runtime.log_sink = null;
    const target: contract.ModelRef = .{ .source_id = TestVault.slot, .model_id = "other-model" };
    const results = [_]contract.CustomModelTestResult{
        // Closing cancelled the probe: no verdict on the Provider.
        .{ .failed = .{ .reason = .cancelled } },
        .{ .failed = .{ .reason = .provider_rejected, .http_status = 401, .category = .unauthorized } },
        .{ .failed = .{ .reason = .run_failed, .transport = .connect } },
        .connected,
    };
    var last: contract.CustomModelTestCommand = undefined;
    for (results) |result| {
        const current = runtime.views()[0];
        last = .{
            .model = target,
            .expected_provider_revision = current.provider_revision,
            .expected_source_generation = current.source_generation,
            .expected_catalog_generation = current.catalog_generation,
        };
        try std.testing.expect(runtime.submitCommand(.{ .test_model = last }).accepted);
        try std.testing.expect(runtime.completeTest(last, result).accepted);
    }
    // A completion for a test already settled changes nothing.
    try std.testing.expect(!runtime.completeTest(last, .{ .failed = .{ .reason = .timed_out } }).accepted);
    try std.testing.expectEqual(@as(usize, 2), records.count);
    try records.expect(0, .@"models.operation_failed", .warn, .{
        .operation = "test_model",
        .stage = "probe",
        .reason = "provider_rejected",
        .http_status = 401,
        .category = "unauthorized",
        .origin = "user",
    });
    try records.expect(1, .@"models.operation_failed", .warn, .{
        .operation = "test_model",
        .stage = "probe",
        .reason = "run_failed",
        .transport = "connect",
        .origin = "environment",
    });
    // A test refused before it started. A stale command, a key the vault
    // no longer holds and a Provider whose key is then marked missing are
    // the state the person sees; a credential store that cannot be read is
    // recorded.
    const Probe = struct {
        fn command(models: *Runtime, model: contract.ModelRef) contract.CustomModelTestCommand {
            const now = models.views()[0];
            return .{
                .model = model,
                .expected_provider_revision = now.provider_revision,
                .expected_source_generation = now.source_generation,
                .expected_catalog_generation = now.catalog_generation,
            };
        }
    };
    var stale = Probe.command(&runtime, target);
    stale.expected_provider_revision +%= 1;
    try std.testing.expectError(error.GenerationMismatch, runtime.resolveProbeCandidate(stale));
    const vault_port = runtime.credential_vault;
    runtime.credential_vault = null;
    try std.testing.expectError(error.CredentialStoreUnavailable, runtime.resolveProbeCandidate(Probe.command(&runtime, target)));
    runtime.credential_vault = vault_port;
    vault.present = false;
    try std.testing.expectError(error.CredentialNotFound, runtime.resolveProbeCandidate(Probe.command(&runtime, target)));
    const now = runtime.views()[0];
    try std.testing.expect((try runtime.resolveModel(target, now.source_generation, now.catalog_generation)) == null);
    try std.testing.expectError(error.InvalidProvider, runtime.resolveProbeCandidate(Probe.command(&runtime, target)));
    try std.testing.expectEqual(@as(usize, 3), records.count);
    try records.expect(2, .@"models.operation_failed", .warn, .{
        .operation = "test_model",
        .stage = "start",
        .reason = "test_unavailable",
        .@"error" = "CredentialStoreUnavailable",
        .origin = "environment",
    });
}

test "Models explicit resolution preserves the global default across sources" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path);
    var vault: TestVault = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    try runtime.start(path[0..length], vault.port());
    defer {
        runtime.stop();
        runtime.deinit();
    }
    try std.testing.expectEqual(contract.ModelsError.none, try TestSupport.refreshMetaskCatalog(&runtime, "principal", &.{.{ .id = "default-model", .display_name = "Default" }}));
    try std.testing.expect(runtime.rememberPreference(.{ .source_id = "metask", .model_id = "default-model" }).accepted);
    const default_revision = runtime.view().selection_revision;
    try createTestProviderWithModel(&runtime, "custom-secret", .{
        .display_name = "Other connection",
        .protocol = .openai_responses,
        .normalized_base_url = "https://other.example.com/v1/responses",
    }, .{ .id = "other-model" });
    const target: contract.ModelRef = .{ .source_id = TestVault.slot, .model_id = "other-model" };
    const configuring = runtime.views()[0];
    try std.testing.expect((try runtime.resolveModel(target, configuring.source_generation, configuring.catalog_generation)) == null);
    const probe: contract.CustomModelTestCommand = .{
        .model = target,
        .expected_provider_revision = configuring.provider_revision,
        .expected_source_generation = configuring.source_generation,
        .expected_catalog_generation = configuring.catalog_generation,
    };
    try std.testing.expect(runtime.submitCommand(.{ .test_model = probe }).accepted);
    try std.testing.expect(runtime.completeTest(probe, .connected).accepted);
    const ready = runtime.views()[0];
    try std.testing.expect((try runtime.resolveModel(target, ready.source_generation +% 1, ready.catalog_generation)) == null);
    try std.testing.expect((try runtime.resolveModel(target, ready.source_generation, ready.catalog_generation +% 1)) == null);
    try std.testing.expect((try runtime.resolveModel(.{ .source_id = TestVault.slot, .model_id = "missing" }, ready.source_generation, ready.catalog_generation)) == null);
    var candidate = (try runtime.resolveModel(target, ready.source_generation, ready.catalog_generation)).?;
    defer candidate.deinit();
    try std.testing.expectEqual(contract.Protocol.openai_responses, candidate.input().target.protocol);
    try std.testing.expectEqualStrings("https://other.example.com/v1/responses", candidate.input().target.base_url);
    try std.testing.expectEqualStrings("custom_provider:" ++ TestVault.slot, candidate.input().target.provider_id);
    try std.testing.expectEqualStrings("custom-secret", candidate.input().api_key);
    try std.testing.expectEqual(default_revision, runtime.view().selection_revision);
    try std.testing.expectEqualStrings("metask", runtime.view().default_selection.?.source_id);
    try std.testing.expectEqualStrings("default-model", runtime.view().default_selection.?.model_id);

    // Losing this connection's credential revokes only its new resolutions.
    // An unrelated default and an already owned execution remain intact.
    try TestVault.delete(&vault, TestVault.slot);
    try std.testing.expect((try runtime.resolveModel(target, ready.source_generation, ready.catalog_generation)) == null);
    try std.testing.expectEqual(contract.CustomProviderCredentialStatus.missing, runtime.views()[0].credential_status);
    try std.testing.expectEqual(default_revision, runtime.view().selection_revision);
    try std.testing.expectEqualStrings("metask", runtime.view().default_selection.?.source_id);
    try std.testing.expectEqualStrings("custom-secret", candidate.input().api_key);
}

test "Models explicit resolution uses the target Metask protocol and rejects stale catalogs" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path);
    var vault: TestVault = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    try runtime.start(path[0..length], vault.port());
    defer {
        runtime.stop();
        runtime.deinit();
    }
    const response =
        \\{"object":"list","has_more":false,"data":[{"id":"default-model","object":"model","type":"model","capabilities":{"endpoints":{"messages":{"supported":true}}}},{"id":"other-model","object":"model","type":"model","capabilities":{"endpoints":{"responses":{"supported":true}}}}]}
    ;
    try std.testing.expectEqual(contract.ModelsError.none, try TestSupport.refreshMetaskCatalogResponse(&runtime, "principal", response));
    try std.testing.expect(runtime.rememberPreference(.{ .source_id = "metask", .model_id = "default-model" }).accepted);
    const view = runtime.view();
    const source_generation = view.providers[0].source_generation;
    const catalog_generation = view.providers[0].catalog_generation;
    const selection_revision = view.selection_revision;
    const target: contract.ModelRef = .{ .source_id = "metask", .model_id = "other-model" };
    var candidate = (try runtime.resolveModel(target, source_generation, catalog_generation)).?;
    defer candidate.deinit();
    try std.testing.expectEqual(contract.Protocol.openai_responses, candidate.input().target.protocol);
    try std.testing.expectEqualStrings(contract.metaskEndpoint(.openai_responses).?, candidate.input().target.base_url);
    try std.testing.expectEqualStrings("refreshed-secret", candidate.input().api_key);
    try std.testing.expectEqual(source_generation, candidate.input().source_generation);
    try std.testing.expectEqual(selection_revision, runtime.view().selection_revision);
    try std.testing.expectEqualStrings("default-model", runtime.view().default_selection.?.model_id);
    try std.testing.expectEqual(contract.Protocol.anthropic_messages, runtime.exact(.{ .source_id = "metask", .model_id = "default-model" }, source_generation, catalog_generation).?.target.protocol);
    try std.testing.expect((try runtime.resolveModel(target, source_generation +% 1, catalog_generation)) == null);
    try std.testing.expect((try runtime.resolveModel(target, source_generation, catalog_generation +% 1)) == null);
    try std.testing.expect((try runtime.resolveModel(target, 0, catalog_generation)) == null);
    // A models.json that cannot be trusted has no say in Metask.
    runtime.store_healthy = false;
    var untrusted = (try runtime.resolveModel(target, source_generation, catalog_generation)).?;
    untrusted.deinit();
    try std.testing.expectEqual(contract.ManagementError.model_not_found, runtime.prepareMediaCandidate(.image).rejected);
    runtime.store_healthy = true;

    try std.testing.expectEqual(contract.ModelsError.none, try TestSupport.refreshMetaskCatalog(&runtime, "principal", &.{}));
    try std.testing.expect((try runtime.resolveModel(target, source_generation, catalog_generation)) == null);
    try std.testing.expectEqualStrings("other-model", candidate.input().target.model);
    try std.testing.expectEqualStrings("refreshed-secret", candidate.input().api_key);
}

test "credential replacement revokes readiness before writing and restores fresh authority" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory_len = try tmp.dir.realPath(std.testing.io, &directory_storage);
    const directory = directory_storage[0..directory_len];
    var vault: TestVault = .{};

    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    try runtime.start(directory, vault.port());
    defer {
        runtime.stop();
        runtime.deinit();
    }
    const old_secret = "old-secret";
    vault.expected_secret_ptr = old_secret.ptr;
    try createTestProviderWithModel(
        &runtime,
        old_secret,
        .{
            .display_name = "Provider",
            .protocol = .openai_responses,
            .normalized_base_url = "https://api.example.com/v1/responses",
        },
        .{ .id = "model-1", .display_name = "Model 1" },
    );
    try std.testing.expect(vault.observed_direct_borrow);
    try std.testing.expectEqualStrings(old_secret, vault.secret[0..vault.secret_len]);
    const created_canonical = (try runtime.store.?.loadAlloc(std.testing.allocator)) orelse
        return error.TestExpectedEqual;
    defer std.testing.allocator.free(created_canonical);
    try std.testing.expect(std.mem.indexOf(u8, created_canonical, old_secret) == null);
    const initial = runtime.views()[0];
    const selection: contract.CustomProviderSelectionCommand = .{
        .source_id = TestVault.slot,
        .expected_provider_revision = initial.provider_revision,
    };
    try std.testing.expect(runtime.submitCommand(.{ .test_model = .{
        .model = .{ .source_id = TestVault.slot, .model_id = "model-1" },
        .expected_provider_revision = initial.provider_revision,
        .expected_source_generation = initial.source_generation,
        .expected_catalog_generation = initial.catalog_generation,
    } }).accepted);
    try std.testing.expect(runtime.completeTest(.{
        .model = .{ .source_id = TestVault.slot, .model_id = "model-1" },
        .expected_provider_revision = initial.provider_revision,
        .expected_source_generation = initial.source_generation,
        .expected_catalog_generation = initial.catalog_generation,
    }, .connected).accepted);
    try std.testing.expect(runtime.rememberPreference(.{ .source_id = TestVault.slot, .model_id = "model-1" }).accepted);

    try std.testing.expect(!runtime.replaceCredential(" new-secret\t", selection).accepted);
    try std.testing.expectEqualStrings(old_secret, vault.secret[0..vault.secret_len]);
    vault.fail_store = true;
    const new_secret = "new-secret";
    vault.expected_secret_ptr = new_secret.ptr;
    vault.observed_direct_borrow = false;
    const failed = runtime.replaceCredential(new_secret, selection);
    try std.testing.expect(!failed.accepted);
    try std.testing.expect(vault.observed_direct_borrow);
    try std.testing.expectEqual(contract.ManagementError.credential_write_failed, failed.error_code.?);
    try std.testing.expectEqualStrings(old_secret, vault.secret[0..vault.secret_len]);
    const failed_canonical = (try runtime.store.?.loadAlloc(std.testing.allocator)) orelse
        return error.TestExpectedEqual;
    defer std.testing.allocator.free(failed_canonical);
    try std.testing.expect(std.mem.indexOf(u8, failed_canonical, new_secret) == null);
    try std.testing.expectEqualStrings("model-1", runtime.view().default_selection.?.model_id);
    const revoked = runtime.views()[0];
    try std.testing.expectEqual(contract.CustomProviderCredentialStatus.missing, revoked.credential_status);
    try std.testing.expectEqual(contract.CustomProviderState.configuring, revoked.state);
    try std.testing.expect(!revoked.models[0].ready);

    vault.fail_store = false;
    vault.observed_direct_borrow = false;
    try std.testing.expect(runtime.replaceCredential(new_secret, .{
        .source_id = TestVault.slot,
        .expected_provider_revision = revoked.provider_revision,
    }).accepted);
    try std.testing.expect(vault.observed_direct_borrow);
    const restored = runtime.views()[0];
    try std.testing.expectEqual(contract.CustomProviderCredentialStatus.ready, restored.credential_status);
    try std.testing.expectEqual(contract.CustomProviderState.configuring, restored.state);
    try std.testing.expect(restored.provider_revision != initial.provider_revision);
    try std.testing.expect(restored.source_generation != initial.source_generation);
    try std.testing.expectEqualStrings(new_secret, vault.secret[0..vault.secret_len]);
    const replaced_canonical = (try runtime.store.?.loadAlloc(std.testing.allocator)) orelse
        return error.TestExpectedEqual;
    defer std.testing.allocator.free(replaced_canonical);
    try std.testing.expect(std.mem.indexOf(u8, replaced_canonical, new_secret) == null);
}

test "Models owns Metask catalog authority without changing global default" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory_len = try tmp.dir.realPath(std.testing.io, &directory_storage);
    const directory = directory_storage[0..directory_len];
    var vault: TestVault = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    try runtime.start(directory, vault.port());
    defer {
        runtime.stop();
        runtime.deinit();
    }

    const models = [_]contract.ModelView{.{ .id = "model-1", .display_name = "Model One" }};
    try std.testing.expectEqual(contract.ModelsError.none, try TestSupport.refreshMetaskCatalogWithCredential(&runtime, "principal-1", "model-secret", &models));

    const first = runtime.view();
    try std.testing.expectEqual(contract.CatalogState.ready, first.providers[0].catalog_state);
    try std.testing.expectEqualStrings("principal-1", first.providers[0].principal_ref);
    try std.testing.expect(first.providers[0].source_generation != 0);
    try std.testing.expect(first.default_selection == null);
    const first_source_generation = first.providers[0].source_generation;
    const first_catalog_generation = first.providers[0].catalog_generation;

    // The same content again, asked with another token: nothing it stands
    // for changed, so neither does its generation.
    try std.testing.expectEqual(contract.ModelsError.none, try TestSupport.refreshMetaskCatalogWithCredential(&runtime, "principal-1", "rotated-model-secret", &models));
    const second = runtime.view();
    try std.testing.expectEqual(first_source_generation, second.providers[0].source_generation);
    try std.testing.expectEqual(first_catalog_generation, second.providers[0].catalog_generation);

    try std.testing.expect(runtime.rememberPreference(.{
        .source_id = "metask",
        .model_id = "model-1",
    }).accepted);
    runtime.metask_credentials = null;
    // The catalog holds no token: resolution reads the credential of the
    // moment, and only for the account whose catalog it is.
    try std.testing.expect((try TestSupport.resolveFixtureSelection(&runtime)) == null);
    var credentials = TestSupport.FakeMetaskCredentials.init("principal-2", "other-account-secret", 6);
    runtime.metask_credentials = credentials.port();
    try std.testing.expect((try TestSupport.resolveFixtureSelection(&runtime)) == null);
    credentials = TestSupport.FakeMetaskCredentials.init("principal-1", "rotated-model-secret", 6);
    var first_candidate = (try TestSupport.resolveFixtureSelection(&runtime)) orelse
        return error.TestUnexpectedResult;
    defer first_candidate.deinit();
    var second_candidate = (try TestSupport.resolveFixtureSelection(&runtime)) orelse
        return error.TestUnexpectedResult;
    defer second_candidate.deinit();
    try std.testing.expectEqualStrings(
        "rotated-model-secret",
        first_candidate.input().api_key,
    );
    try std.testing.expectEqualStrings(
        "rotated-model-secret",
        second_candidate.input().api_key,
    );
    try std.testing.expectEqual(
        second.providers[0].source_generation,
        second_candidate.input().source_generation,
    );
    // The token and its Account generation travel together.
    try std.testing.expectEqual(@as(u64, 6), second_candidate.input().credential_generation);
    try std.testing.expectEqual(
        contract.Protocol.anthropic_messages,
        second_candidate.input().target.protocol,
    );
    try std.testing.expectEqualStrings(
        contract.metask_anthropic_messages_url,
        second_candidate.input().target.base_url,
    );

    _ = runtime.followMetaskPrincipal(null, 0);
    const unavailable = runtime.view();
    try std.testing.expectEqual(
        contract.CatalogState.needs_authentication,
        unavailable.providers[0].catalog_state,
    );
    try std.testing.expectEqual(contract.ModelsError.authorization_unavailable, unavailable.providers[0].error_code);
    try std.testing.expectEqual(@as(usize, 0), unavailable.providers[0].models.len);
    try std.testing.expectEqualStrings("model-1", unavailable.default_selection.?.model_id);
    try std.testing.expect(!TestSupport.fixtureSelectionAvailable(&runtime));
    try std.testing.expect((try TestSupport.resolveFixtureSelection(&runtime)) == null);
}

test "Metask catalog drift keeps a tracked global default durable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory_len = try tmp.dir.realPath(std.testing.io, &directory_storage);
    const directory = directory_storage[0..directory_len];
    var vault: TestVault = .{};
    var committed_selection_revision: u64 = 0;

    {
        var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
        try runtime.start(directory, vault.port());
        defer {
            runtime.stop();
            runtime.deinit();
        }

        try std.testing.expectEqual(contract.ModelsError.none, try TestSupport.refreshMetaskCatalogWithCredential(&runtime, "principal-1", "initial-secret", &.{.{ .id = "model-1", .display_name = "Model One" }}));
        try std.testing.expect(runtime.rememberPreference(.{ .source_id = "metask", .model_id = "model-1" }).accepted);
        const previous_selection_revision = runtime.view().selection_revision;
        try std.testing.expectEqual(contract.ModelsError.none, try TestSupport.refreshMetaskCatalogWithCredential(&runtime, "principal-1", "replacement-secret", &.{.{ .id = "model-2", .display_name = "Model Two" }}));

        const drifted = runtime.view();
        try std.testing.expect(runtime.store_healthy);
        try std.testing.expectEqualStrings("metask", drifted.default_selection.?.source_id);
        try std.testing.expectEqualStrings("model-1", drifted.default_selection.?.model_id);
        try std.testing.expectEqualStrings("metask", drifted.default_selection.?.source_id);
        try std.testing.expectEqualStrings("model-1", drifted.default_selection.?.model_id);
        try std.testing.expectEqual(previous_selection_revision, drifted.selection_revision);
        try std.testing.expectEqual(contract.CatalogState.ready, drifted.providers[0].catalog_state);
        try std.testing.expectEqualStrings("model-2", drifted.providers[0].models[0].id);
        try std.testing.expect(!TestSupport.fixtureSelectionAvailable(&runtime));
        try std.testing.expect((try TestSupport.resolveFixtureSelection(&runtime)) == null);
        committed_selection_revision = drifted.selection_revision;
    }

    {
        var restarted = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
        try restarted.start(directory, vault.port());
        defer {
            restarted.stop();
            restarted.deinit();
        }
        try std.testing.expect(restarted.store_healthy);
        const restored = restarted.view();
        try std.testing.expectEqual(
            contract.CatalogState.needs_authentication,
            restored.providers[0].catalog_state,
        );
        try std.testing.expectEqual(@as(usize, 0), restored.providers[0].models.len);
        try std.testing.expectEqualStrings("metask", restored.default_selection.?.source_id);
        try std.testing.expectEqualStrings("model-1", restored.default_selection.?.model_id);
        try std.testing.expectEqualStrings("metask", restored.default_selection.?.source_id);
        try std.testing.expectEqualStrings("model-1", restored.default_selection.?.model_id);
        try std.testing.expectEqual(committed_selection_revision, restored.selection_revision);
    }
}

test "Models bootstrap initializes canonical store and ignores retired files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory_len = try tmp.dir.realPath(std.testing.io, &directory_storage);
    const directory = directory_storage[0..directory_len];
    try writeTestFile(
        &tmp.dir,
        "preferences.json",
        "{\"selection_owner_account_id\":\"retired\"}",
    );
    try writeTestFile(&tmp.dir, "custom-providers.json", "not-json");

    var vault: TestVault = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    try runtime.start(directory, vault.port());
    defer {
        runtime.stop();
        runtime.deinit();
    }

    try std.testing.expect(runtime.store_healthy);
    const view = runtime.view();
    try std.testing.expect(view.default_selection == null);
    try std.testing.expectEqual(@as(usize, 0), view.custom_providers.len);
    const bytes = (try runtime.store.?.loadAlloc(std.testing.allocator)) orelse
        return error.TestExpectedEqual;
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings(
        "{\"schema\":3,\"metask\":null,\"default_selection\":null,\"selection_revision\":0,\"pending_credential_deletions\":[],\"custom_providers\":[]}",
        bytes,
    );
}

test "retired Models canonical is quarantined exactly before continuing with an empty store" {
    const retired = "{\"schema\":2,\"metask\":{\"principal_ref\":\"old\",\"model_id\":\"disabled\",\"protocol\":\"anthropic_messages\",\"source_generation\":1,\"selection_revision\":2},\"default_selection\":{\"source_id\":\"metask\",\"model_id\":\"disabled\"},\"selection_revision\":3,\"pending_credential_deletions\":[],\"custom_providers\":[]}";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    try writeTestFile(&tmp.dir, registry_impl.store_file_name, retired);
    var vault: TestVault = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    try runtime.start(root, vault.port());
    defer {
        runtime.stop();
        runtime.deinit();
    }
    try std.testing.expectEqual(contract.PersistenceHealth.ready, runtime.view().persistence_health);
    try std.testing.expect(runtime.view().default_selection == null);
    try std.testing.expectEqual(@as(u64, 0), runtime.view().providers[0].source_generation);
    const current = (try runtime.store.?.loadAlloc(std.testing.allocator)).?;
    defer std.testing.allocator.free(current);
    var decoded = try registry_impl.decode(std.testing.allocator, current);
    defer decoded.deinit();
    try std.testing.expect(decoded.defaultSelection() == null);
    var dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(std.testing.io);
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(std.testing.io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".quarantine")) continue;
        const file = try no_follow_file.open(dir, std.testing.io, entry.name, .{ .follow_symlinks = false });
        defer file.close(std.testing.io);
        var bytes: [retired.len]u8 = undefined;
        try std.testing.expectEqual(bytes.len, try file.readPositionalAll(std.testing.io, &bytes, 0));
        try std.testing.expectEqualStrings(retired, &bytes);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), count);
}

test "a retired Models file is set aside with every key it names kept" {
    const retired = "{\"schema\":2,\"metask\":null,\"default_selection\":null,\"selection_revision\":0,\"pending_credential_deletions\":[\"custom-provider-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"custom-provider-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\"],\"custom_providers\":[{\"id\":\"custom-provider-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\"}]}";
    for ([_]bool{ false, true }) |explicit_reset| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(root);
        var vault: CleanupTestVault = .{};
        {
            if (!explicit_reset) try writeTestFile(&tmp.dir, registry_impl.store_file_name, retired);
            var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
            try runtime.start(root, vault.port());
            defer {
                runtime.stop();
                runtime.deinit();
            }
            if (explicit_reset) {
                try tmp.dir.deleteFile(std.testing.io, registry_impl.store_file_name);
                try writeTestFile(&tmp.dir, registry_impl.store_file_name, retired);
                runtime.store_healthy = false;
                try std.testing.expect(runtime.resetStore().accepted);
            }
            try std.testing.expect(runtime.store_healthy);
            try std.testing.expectEqual(@as(usize, 0), runtime.views().len);
            try std.testing.expect(runtime.view().default_selection == null);
            const saved = (try runtime.store.?.loadAlloc(std.testing.allocator)).?;
            defer std.testing.allocator.free(saved);
            var decoded = try registry_impl.decode(std.testing.allocator, saved);
            defer decoded.deinit();
            try std.testing.expectEqual(@as(usize, 0), decoded.credentialDeletions().len);
            const aside = (try quarantinedFile(&tmp.dir)).?;
            defer std.testing.allocator.free(aside);
            try std.testing.expectEqualStrings(retired, aside);
        }
        var restarted = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
        try restarted.start(root, vault.port());
        defer {
            restarted.stop();
            restarted.deinit();
        }
        try std.testing.expectEqual(@as(usize, 0), vault.call_count);
    }
}

test "a retired Models file whose key ids cannot be read is set aside all the same" {
    for ([_][]const u8{
        "{\"schema\":2,\"pending_credential_deletions\":[],\"custom_providers\":[{\"id\":\"invalid-slot\"}]}",
        "{\"schema\":2,\"custom_providers\":[]}",
    }) |retired| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(root);
        try writeTestFile(&tmp.dir, registry_impl.store_file_name, retired);
        var vault: CleanupTestVault = .{};
        var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
        try runtime.start(root, vault.port());
        defer {
            runtime.stop();
            runtime.deinit();
        }
        try std.testing.expect(runtime.store_healthy);
        try std.testing.expectEqual(@as(usize, 0), vault.call_count);
        const aside = (try quarantinedFile(&tmp.dir)).?;
        defer std.testing.allocator.free(aside);
        try std.testing.expectEqualStrings(retired, aside);
    }
}

test "Models bootstrap rejects damaged canonical shapes" {
    const inputs = [_][]const u8{
        "{\"schema\":3,\"metask\":null,\"default_selection\":null,\"selection_revision\":0,\"pending_credential_deletions\":[]}",
        "{\"schema\":3,\"metask\":null,\"default_selection\":null,\"selection_revision\":0,\"pending_credential_deletions\":[],\"custom_providers\":[],\"unknown\":true}",
        "not-json",
        // A newer version's file, and an empty one: read, never rewritten.
        "{\"schema\":4}",
        "",
    };
    for (inputs) |input| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var directory_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const directory_len = try tmp.dir.realPath(std.testing.io, &directory_storage);
        try writeTestFile(&tmp.dir, registry_impl.store_file_name, input);

        var vault: TestVault = .{};
        var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
        try runtime.start(directory_storage[0..directory_len], vault.port());
        defer {
            runtime.stop();
            runtime.deinit();
        }

        try std.testing.expect(!runtime.store_healthy);
        try std.testing.expectEqual(contract.CatalogState.unavailable, runtime.view().availability);
        try std.testing.expectEqual(
            contract.PersistenceHealth.recovery_required,
            runtime.view().persistence_health,
        );
        const bytes = (try runtime.store.?.loadAlloc(std.testing.allocator)) orelse
            return error.TestExpectedEqual;
        defer std.testing.allocator.free(bytes);
        try std.testing.expectEqualStrings(input, bytes);
    }
}

test "Models reset replaces damaged canonical bytes with current empty schema" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory_len = try tmp.dir.realPath(std.testing.io, &directory_storage);
    try writeTestFile(
        &tmp.dir,
        registry_impl.store_file_name,
        "{\"schema\":3,\"metask\":null,\"default_selection\":null,\"selection_revision\":0,\"pending_credential_deletions\":[]}",
    );

    var vault: TestVault = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    var records: log.testing.Records = .{};
    runtime.log_sink = records.sink();
    try runtime.start(directory_storage[0..directory_len], vault.port());
    defer {
        runtime.stop();
        runtime.deinit();
    }
    try records.expect(0, .@"storage.open_failed", .@"error", .{ .store = "models", .@"error" = "InvalidData", .origin = "unknown" });
    try std.testing.expectEqual(1, records.count);
    try std.testing.expect(!runtime.store_healthy);
    try std.testing.expectEqual(
        contract.PersistenceHealth.recovery_required,
        runtime.view().persistence_health,
    );
    try std.testing.expect(runtime.resetStore().accepted);
    try std.testing.expect(runtime.store_healthy);
    try records.expect(1, .@"storage.health_changed", .info, .{ .store = "models", .from = "recovery_required", .to = "ready", .origin = "unknown" });
    try std.testing.expectEqual(2, records.count);
    try std.testing.expectEqual(contract.PersistenceHealth.ready, runtime.view().persistence_health);
    try std.testing.expectEqual(@as(usize, 0), runtime.views().len);
    try std.testing.expect(runtime.view().default_selection == null);
    const bytes = (try runtime.store.?.loadAlloc(std.testing.allocator)) orelse
        return error.TestExpectedEqual;
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings(
        "{\"schema\":3,\"metask\":null,\"default_selection\":null,\"selection_revision\":0,\"pending_credential_deletions\":[],\"custom_providers\":[]}",
        bytes,
    );
    // The damaged bytes were set aside, exactly, before being replaced.
    const aside = (try quarantinedFile(&tmp.dir)) orelse return error.TestExpectedEqual;
    defer std.testing.allocator.free(aside);
    try std.testing.expectEqualStrings(
        "{\"schema\":3,\"metask\":null,\"default_selection\":null,\"selection_revision\":0,\"pending_credential_deletions\":[]}",
        aside,
    );
}

test "Models reset rejects healthy store and non-destructively recovers a valid canonical" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory_len = try tmp.dir.realPath(std.testing.io, &directory_storage);
    var vault: TestVault = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    try runtime.start(directory_storage[0..directory_len], vault.port());
    defer {
        runtime.stop();
        runtime.deinit();
    }
    try createTestProviderWithModel(
        &runtime,
        "reset-secret",
        .{
            .display_name = "Reset me",
            .protocol = .openai_responses,
            .normalized_base_url = "https://api.openai.com/v1/responses",
        },
        .{ .id = "gpt-5", .display_name = "GPT-5" },
    );
    try std.testing.expect(vault.present);
    try std.testing.expectEqual(
        contract.ManagementError.persistence_unavailable,
        runtime.resetStore().error_code.?,
    );
    try std.testing.expect(vault.present);
    try std.testing.expectEqual(@as(usize, 1), runtime.views().len);

    const canonical_before = (try runtime.store.?.loadAlloc(std.testing.allocator)) orelse
        return error.TestExpectedEqual;
    defer std.testing.allocator.free(canonical_before);

    // A prior uncertain result must not authorize destroying a canonical that
    // strict readback now proves valid.
    runtime.store_healthy = false;
    try std.testing.expectEqual(
        contract.PersistenceHealth.recovery_required,
        runtime.view().persistence_health,
    );
    try std.testing.expect(runtime.resetStore().accepted);
    try std.testing.expect(vault.present);
    try std.testing.expectEqual(@as(usize, 1), runtime.views().len);
    try std.testing.expect(runtime.view().default_selection == null);
    try std.testing.expectEqual(@as(usize, 0), runtime.registry.credentialDeletions().len);
    const canonical_after = (try runtime.store.?.loadAlloc(std.testing.allocator)) orelse
        return error.TestExpectedEqual;
    defer std.testing.allocator.free(canonical_after);
    try std.testing.expectEqualStrings(canonical_before, canonical_after);
}

test "Models reset durably reconciles interrupted tests in a valid canonical" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory_len = try tmp.dir.realPath(std.testing.io, &directory_storage);
    var vault: TestVault = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    try runtime.start(directory_storage[0..directory_len], vault.port());
    defer {
        runtime.stop();
        runtime.deinit();
    }
    try createTestProviderWithModel(
        &runtime,
        "reset-secret",
        .{
            .display_name = "Interrupted",
            .protocol = .openai_responses,
            .normalized_base_url = "https://api.openai.com/v1/responses",
        },
        .{ .id = "gpt-5", .display_name = "GPT-5" },
    );
    const provider = runtime.views()[0];
    try std.testing.expect(runtime.submitCommand(.{ .test_model = .{
        .model = .{ .source_id = provider.id, .model_id = "gpt-5" },
        .expected_provider_revision = provider.provider_revision,
        .expected_source_generation = provider.source_generation,
        .expected_catalog_generation = provider.catalog_generation,
    } }).accepted);
    try std.testing.expectEqual(
        contract.CustomModelTestStatus.testing,
        runtime.views()[0].models[0].test_status,
    );

    runtime.store_healthy = false;
    try std.testing.expect(runtime.resetStore().accepted);
    try std.testing.expect(runtime.store_healthy);
    try std.testing.expectEqual(
        contract.CustomModelTestStatus.failed,
        runtime.views()[0].models[0].test_status,
    );

    const bytes = (try runtime.store.?.loadAlloc(std.testing.allocator)) orelse
        return error.TestExpectedEqual;
    defer std.testing.allocator.free(bytes);
    var restored = try registry_impl.decode(std.testing.allocator, bytes);
    defer restored.deinit();
    try std.testing.expect(!restored.reconcileInterruptedTests());
}

test "Models reset rejects unavailable persistence capability" {
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    runtime.startUnavailable();
    defer runtime.deinit();

    try std.testing.expectEqual(
        contract.PersistenceHealth.unavailable,
        runtime.view().persistence_health,
    );
    try std.testing.expectEqual(
        contract.ManagementError.persistence_unavailable,
        runtime.resetStore().error_code.?,
    );
}

fn writeTestFile(dir: *std.Io.Dir, name: []const u8, bytes: []const u8) !void {
    const file = try dir.createFile(std.testing.io, name, .{ .exclusive = true });
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, bytes);
    try file.sync(std.testing.io);
}

/// The one file a reset set aside in `dir`, or null when there is none.
fn quarantinedFile(dir: *std.Io.Dir) !?[]u8 {
    var listing = try dir.openDir(std.testing.io, ".", .{ .iterate = true, .follow_symlinks = false });
    defer listing.close(std.testing.io);
    var it = listing.iterate();
    var found: ?[]u8 = null;
    errdefer if (found) |bytes| std.testing.allocator.free(bytes);
    while (try it.next(std.testing.io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".quarantine")) continue;
        if (found != null) return error.TestUnexpectedResult;
        found = try listing.readFileAlloc(std.testing.io, entry.name, std.testing.allocator, .limited(1024 * 1024));
    }
    return found;
}

test "successful empty Metask catalog preserves intent but removes all resolvable members" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    var vault = TestVault{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    try runtime.start(home, vault.port());
    defer {
        runtime.stop();
        runtime.deinit();
    }
    try TestSupport.installMetaskDefault(
        &runtime,
        "principal-1",
        "old-secret",
        &.{.{ .id = "model-1", .display_name = "Model One" }},
        "model-1",
        1,
        2,
        3,
        4,
    );
    try std.testing.expectEqual(contract.ModelsError.none, try TestSupport.refreshMetaskCatalog(&runtime, "principal-1", &.{}));
    const view = runtime.view();
    try std.testing.expectEqual(contract.CatalogState.ready, view.providers[0].catalog_state);
    try std.testing.expectEqual(contract.ModelsError.no_models, view.providers[0].error_code);
    try std.testing.expectEqual(@as(usize, 0), view.providers[0].models.len);
    try std.testing.expect(view.providers[0].catalog_generation != 4);
    try std.testing.expectEqual(@as(u64, 1), view.providers[0].source_generation);
    try std.testing.expectEqual(@as(u64, 3), view.selection_revision);
    try std.testing.expectEqualStrings("model-1", view.default_selection.?.model_id);
    try std.testing.expectEqualStrings("model-1", view.default_selection.?.model_id);
    try std.testing.expect(!TestSupport.fixtureSelectionAvailable(&runtime));
    try std.testing.expect((try TestSupport.resolveFixtureSelection(&runtime)) == null);
}

test "fixed image model resolves without user configuration alongside a Custom dialogue default" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory_len = try tmp.dir.realPath(std.testing.io, &directory_storage);
    const directory = directory_storage[0..directory_len];
    var vault: TestVault = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    try runtime.start(directory, vault.port());
    defer {
        runtime.stop();
        runtime.deinit();
    }
    try createTestProviderWithModel(&runtime, "custom-secret", .{
        .display_name = "Custom",
        .protocol = .openai_responses,
        .normalized_base_url = "https://example.com/v1/responses",
    }, .{ .id = "chat" });
    const provider = runtime.views()[0];
    const probe: contract.CustomModelTestCommand = .{
        .model = .{ .source_id = TestVault.slot, .model_id = "chat" },
        .expected_provider_revision = provider.provider_revision,
        .expected_source_generation = provider.source_generation,
        .expected_catalog_generation = provider.catalog_generation,
    };
    try std.testing.expect(runtime.submitCommand(.{ .test_model = probe }).accepted);
    try std.testing.expect(runtime.completeTest(probe, .connected).accepted);
    try std.testing.expect(runtime.rememberPreference(probe.model).accepted);
    const dialogue_revision = runtime.view().selection_revision;
    const catalog = test_image_catalog;
    try std.testing.expectEqual(contract.ModelsError.none, try TestSupport.refreshMetaskCatalogResponse(&runtime, "principal-a", catalog));
    try std.testing.expectEqual(contract.ModelsError.no_models, runtime.view().providers[0].error_code);
    try std.testing.expectEqual(@as(usize, 0), runtime.view().providers[0].models.len);
    var credentials = TestSupport.FakeMetaskCredentials.init("principal-a", "fresh-lease", 17);
    runtime.metask_credentials = credentials.port();
    var candidate = runtime.prepareMediaCandidate(.image).ready;
    defer candidate.deinit();
    // The candidate owns its copy of the credential of that moment.
    credentials.set("principal-a", "other-lease");
    try std.testing.expectEqualStrings("fresh-lease", candidate.input().bearer);
    try std.testing.expectEqual(@as(u64, 17), candidate.credential_generation);
    try std.testing.expectEqualStrings("qwen-image-3.0-pro", candidate.input().selection.model_id);
    try std.testing.expectEqualStrings(contract.metask_images_generations_url, candidate.input().endpoint);
    const bytes = (try runtime.store.?.loadAlloc(std.testing.allocator)).?;
    defer std.testing.allocator.free(bytes);
    for ([_][]const u8{ "fresh-lease", "refreshed-secret", "custom-secret", "metask_image" }) |secret|
        try std.testing.expect(std.mem.indexOf(u8, bytes, secret) == null);
    _ = runtime.followMetaskPrincipal(null, 0);
    try std.testing.expectEqual(contract.ManagementError.catalog_unavailable, runtime.prepareMediaCandidate(.image).rejected);
    try std.testing.expectEqualStrings("fresh-lease", candidate.input().bearer);
    var dialogue = (try TestSupport.resolveFixtureSelection(&runtime)).?;
    defer dialogue.deinit();
    try std.testing.expectEqualStrings("chat", dialogue.input().target.model);
    try std.testing.expectEqualStrings("custom-secret", dialogue.input().api_key);
    try std.testing.expectEqual(dialogue_revision, runtime.view().selection_revision);
    runtime.stop();
    try runtime.start(directory, vault.port());
    try std.testing.expectEqual(contract.ModelsError.none, try TestSupport.refreshMetaskCatalogResponse(&runtime, "principal-b", catalog));
    // Another account's credential does not resolve against this catalog.
    credentials = TestSupport.FakeMetaskCredentials.init("principal-a", "new-account-lease", 18);
    runtime.metask_credentials = credentials.port();
    try std.testing.expectEqual(contract.ManagementError.authorization_unavailable, runtime.prepareMediaCandidate(.image).rejected);
    credentials.set("principal-b", "new-account-lease");
    var restarted = runtime.prepareMediaCandidate(.image).ready;
    defer restarted.deinit();
    try std.testing.expectEqualStrings(contract.metask_default_image_model, restarted.input().selection.model_id);
    try std.testing.expectEqual(dialogue_revision, runtime.view().selection_revision);
}

const test_image_catalog = "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"" ++ contract.metask_default_image_model ++ "\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"images_generations\":{\"supported\":true}}}}]}";

test "image preparation requires current lease and falls back only before sending" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path);
    var vault: TestVault = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    try runtime.start(path[0..len], vault.port());
    defer {
        runtime.stop();
        runtime.deinit();
    }
    var credentials = TestSupport.FakeMetaskCredentials.init("principal", "fresh-secret", 17);
    runtime.metask_credentials = credentials.port();
    try std.testing.expectEqual(contract.ManagementError.catalog_unavailable, runtime.prepareMediaCandidate(.image).rejected);
    try std.testing.expectEqual(contract.ModelsError.none, try TestSupport.refreshMetaskCatalogResponse(&runtime, "principal", test_image_catalog));
    // The helper left the port this test installed.
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(&credentials)), runtime.metask_credentials.?.context);
    for (0..3) |case| {
        var wrong = TestSupport.FakeMetaskCredentials.init("principal", "fresh-secret", 17);
        switch (case) {
            0 => wrong.set("other", "fresh-secret"),
            1 => wrong.generation = 0,
            2 => wrong.set("principal", ""),
            else => unreachable,
        }
        runtime.metask_credentials = wrong.port();
        try std.testing.expectEqual(contract.ManagementError.authorization_unavailable, runtime.prepareMediaCandidate(.image).rejected);
    }
    runtime.metask_credentials = credentials.port();
    // A request underway and a renewed credential neither stop nor delay a
    // preparation: it reads the credential of the moment.
    _ = runtime.beginMetaskCatalogRequest(.user, .{ .ready = .{ .principal_ref = "principal", .generation = 17 } }, 0);
    credentials.generation = 18;
    var candidate = runtime.prepareMediaCandidate(.image).ready;
    defer candidate.deinit();
    try std.testing.expectEqualStrings("fresh-secret", candidate.input().bearer);
    try std.testing.expectEqual(@as(u64, 18), candidate.credential_generation);
    _ = runtime.failMetaskCatalogRequest(runtime.metask.request.?.id, .{ .code = .catalog_unavailable, .retryable = true }, 0);
    const unsupported = "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"" ++ contract.metask_default_image_model ++ "\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"images_generations\":{\"supported\":false}}}}]}";
    const absent = "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"other-image\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"images_generations\":{\"supported\":true}}}}]}";
    for ([_][]const u8{ unsupported, "{\"object\":\"list\",\"has_more\":false,\"data\":[]}" }) |body| {
        try std.testing.expectEqual(contract.ModelsError.none, try TestSupport.refreshMetaskCatalogResponse(&runtime, "principal", body));
        try std.testing.expectEqual(contract.ManagementError.model_not_found, runtime.prepareMediaCandidate(.image).rejected);
    }
    try std.testing.expectEqual(contract.ModelsError.none, try TestSupport.refreshMetaskCatalogResponse(&runtime, "principal", absent));
    // Each preparation reads the credential of its own moment.
    credentials.set("principal", "later-secret");
    var fallback = runtime.prepareMediaCandidate(.image).ready;
    defer fallback.deinit();
    try std.testing.expectEqualStrings("other-image", fallback.input().selection.model_id);
    try std.testing.expectEqualStrings("later-secret", fallback.input().bearer);
    try std.testing.expectEqualStrings("fresh-secret", candidate.input().bearer);
    try std.testing.expectEqualStrings(contract.metask_default_image_model, candidate.input().selection.model_id);
}

test "first empty Metask catalog has no inferred selection" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path);
    var vault: TestVault = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    try runtime.start(path[0..length], vault.port());
    defer {
        runtime.stop();
        runtime.deinit();
    }
    try std.testing.expectEqual(contract.ModelsError.none, try TestSupport.refreshMetaskCatalog(&runtime, "principal-1", &.{}));
    const view = runtime.view();
    try std.testing.expectEqual(contract.CatalogState.ready, view.providers[0].catalog_state);
    try std.testing.expectEqual(contract.ModelsError.no_models, view.providers[0].error_code);
    try std.testing.expect(view.providers[0].catalog_generation != 0);
    try std.testing.expect(view.default_selection == null);
    try std.testing.expect(!TestSupport.fixtureSelectionAvailable(&runtime));
    // A later populated catalog also leaves the starting preference unset.
    try std.testing.expectEqual(contract.ModelsError.none, try TestSupport.refreshMetaskCatalog(&runtime, "principal-1", &.{.{ .id = "model-2", .display_name = "Model Two" }}));
    try std.testing.expect(runtime.view().default_selection == null);
}

test "stale Metask completion leaves the current catalog attempt intact" {
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    defer runtime.deinit();
    try TestSupport.installMetaskDefault(
        &runtime,
        "principal-1",
        "old-secret",
        &.{.{ .id = "model-1", .display_name = "Model One" }},
        "model-1",
        1,
        2,
        3,
        4,
    );
    _ = runtime.followMetaskPrincipal("principal-1", 17);
    const id = runtime.beginMetaskCatalogRequest(.user, .{ .ready = .{ .principal_ref = "principal-1", .generation = 17 } }, 0).outcome.started;
    var session = metask_provider.CatalogSession.init(std.testing.allocator);
    try metask_provider.TestSupport.replaceOwnedCatalog(&session, "principal-1", &.{});
    var completion = metask_provider.OwnedCatalogCompletion.init(&session);
    var port = completion.ownedPort();
    // Another request's answer is destroyed and changes nothing.
    try std.testing.expect(!runtime.completeMetaskCatalogRequest(id +% 1, &port, 0));
    try std.testing.expectEqual(id, runtime.metask.request.?.id);
    try std.testing.expectEqual(contract.CatalogState.ready, runtime.view().providers[0].catalog_state);
    try std.testing.expectEqual(@as(u64, 4), runtime.view().providers[0].catalog_generation);
    try std.testing.expect(!runtime.failMetaskCatalogRequest(id +% 1, .{ .code = .catalog_unavailable, .retryable = true }, 0));
    try std.testing.expectEqual(id, runtime.metask.request.?.id);
}

test "declared protocol refresh changes default authority and preserves old owned candidates" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path);
    var vault: TestVault = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    try runtime.start(path[0..length], vault.port());
    defer {
        runtime.stop();
        runtime.deinit();
    }
    const initial =
        \\{"object":"list","has_more":false,"data":[{"id":"model-1","object":"model","type":"model","capabilities":{"endpoints":{"messages":{"supported":true}}}}]}
    ;
    try std.testing.expectEqual(contract.ModelsError.none, try TestSupport.refreshMetaskCatalogResponse(&runtime, "principal-1", initial));
    try std.testing.expect(runtime.rememberPreference(.{ .source_id = "metask", .model_id = "model-1" }).accepted);
    const old_source = runtime.view().providers[0].source_generation;
    const old_selection = runtime.view().selection_revision;
    var old_owned = (try TestSupport.resolveFixtureSelection(&runtime)).?;
    defer old_owned.deinit();

    const replacement =
        \\{"object":"list","has_more":false,"data":[{"id":"model-1","object":"model","type":"model","capabilities":{"endpoints":{"messages":{"supported":false,"status":"unknown"},"chat_completions":{"supported":true}}}},{"id":"model-2","object":"model","type":"model","capabilities":{"endpoints":{"responses":{"supported":true},"chat_completions":{"supported":true}}}}]}
    ;
    try std.testing.expectEqual(contract.ModelsError.none, try TestSupport.refreshMetaskCatalogResponse(&runtime, "principal-1", replacement));
    const current = runtime.view();
    try std.testing.expectEqualStrings("model-1", current.default_selection.?.model_id);
    try std.testing.expectEqual(old_selection, current.selection_revision);
    try std.testing.expectEqual(old_source, current.providers[0].source_generation);
    try std.testing.expectEqual(contract.Protocol.openai_chat_completions, runtime.exact(.{ .source_id = "metask", .model_id = "model-1" }, current.providers[0].source_generation, current.providers[0].catalog_generation).?.target.protocol);
    try std.testing.expectEqual(contract.Protocol.openai_responses, runtime.lookup(.{ .source_id = "metask", .model_id = "model-2" }, .current).present.target.protocol);
    var new_owned = (try TestSupport.resolveFixtureSelection(&runtime)).?;
    defer new_owned.deinit();
    try std.testing.expectEqual(contract.Protocol.openai_chat_completions, new_owned.input().target.protocol);
    try std.testing.expectEqualStrings(contract.metaskEndpoint(.openai_chat_completions).?, new_owned.input().target.base_url);
    try std.testing.expectEqual(contract.Protocol.anthropic_messages, old_owned.input().target.protocol);
    try std.testing.expectEqualStrings(contract.metaskEndpoint(.anthropic_messages).?, old_owned.input().target.base_url);

    try std.testing.expect(runtime.rememberPreference(.{ .source_id = "metask", .model_id = "model-2" }).accepted);
    var other = (try runtime.resolveModel(.{ .source_id = "metask", .model_id = "model-2" }, current.providers[0].source_generation, current.providers[0].catalog_generation)).?;
    defer other.deinit();
    try std.testing.expectEqual(contract.Protocol.openai_responses, other.input().target.protocol);
    try std.testing.expectEqualStrings("model-2", runtime.view().default_selection.?.model_id);
}

test "vision target stays in its source and follows dialogue image capability and catalog order" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    var vault: TestVault = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    try runtime.start(path, vault.port());
    defer {
        runtime.stop();
        runtime.deinit();
    }
    const primary: contract.Target = .{ .provider_id = contract.metask_source_id, .protocol = .anthropic_messages, .model = "primary", .base_url = contract.metask_anthropic_messages_url };
    const first =
        \\{"id":"first","object":"model","type":"model","capabilities":{"endpoints":{"messages":{"supported":true}},"input":{"image":{"supported":true}},"reasoning":{"disable":{"supported":true}}}}
    ;
    const media =
        \\{"id":"generation","object":"model","type":"model","capabilities":{"endpoints":{"images_generations":{"supported":true}},"input":{"image":{"supported":true}}}}
    ;
    for ([_][]const u8{ "true", "false", "null" }) |flag| {
        const entries = try std.mem.concat(std.testing.allocator, u8, &.{
            "{\"object\":\"list\",\"has_more\":false,\"data\":[",                                                                                                  media, ",",      first, ",{\"id\":\"", contract.metask_default_vision_model,
            "\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"messages\":{\"supported\":true}},\"input\":{\"image\":{\"supported\":", flag,  "}}}}]}",
        });
        defer std.testing.allocator.free(entries);
        try std.testing.expectEqual(contract.ModelsError.none, try TestSupport.refreshMetaskCatalogResponse(&runtime, "principal", entries));
        const vision = runtime.visionTarget(primary).?;
        const preferred = std.mem.eql(u8, flag, "true");
        try std.testing.expectEqualStrings(if (preferred) contract.metask_default_vision_model else "first", vision.target.model);
        try std.testing.expectEqual(!preferred, vision.can_disable_reasoning);
        var custom = primary;
        custom.provider_id = "custom_provider:another-service";
        try std.testing.expect(runtime.visionTarget(custom) == null);
    }
    inline for (.{ first, media }) |entry| {
        try std.testing.expectEqual(contract.ModelsError.none, try TestSupport.refreshMetaskCatalogResponse(&runtime, "principal", "{\"object\":\"list\",\"has_more\":false,\"data\":[" ++ entry ++ "]}"));
        if (std.mem.eql(u8, entry, first)) try std.testing.expectEqualStrings("first", runtime.visionTarget(primary).?.target.model) else try std.testing.expect(runtime.visionTarget(primary) == null);
    }
}

test "image model policy prefers the default and then the first declared generation endpoint" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    var vault: TestVault = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    try runtime.start(path, vault.port());
    defer {
        runtime.stop();
        runtime.deinit();
    }
    const entries = "{\"id\":\"text\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"messages\":{\"supported\":true}}}}," ++
        "{\"id\":\"video\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"videos\":{\"supported\":true}}}}," ++
        "{\"id\":\"guessed-image\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"output\":{\"image\":{\"supported\":true}}}}," ++
        "{\"id\":\"first-image\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"images_generations\":{\"supported\":true}}}}," ++
        "{\"id\":\"second-image\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"images_generations\":{\"supported\":true}}}}";
    const fallback_catalog = "{\"object\":\"list\",\"has_more\":false,\"data\":[" ++ entries ++ "]}";
    const preferred_catalog = "{\"object\":\"list\",\"has_more\":false,\"data\":[" ++ entries ++ "," ++
        "{\"id\":\"" ++ contract.metask_default_image_model ++ "\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"images_generations\":{\"supported\":true}}}}]}";
    try std.testing.expectEqual(contract.ModelsError.none, try TestSupport.refreshMetaskCatalogResponse(&runtime, "principal", preferred_catalog));
    var preferred = runtime.prepareMediaCandidate(.image).ready;
    defer preferred.deinit();
    try std.testing.expectEqualStrings(contract.metask_default_image_model, preferred.input().selection.model_id);
    try std.testing.expectEqual(@as(usize, 1), runtime.view().providers[0].models.len);
    try std.testing.expectEqualStrings("text", runtime.view().providers[0].models[0].id);
    try std.testing.expectEqual(contract.ModelsError.none, try TestSupport.refreshMetaskCatalogResponse(&runtime, "principal", fallback_catalog));
    var fallback = runtime.prepareMediaCandidate(.image).ready;
    defer fallback.deinit();
    try std.testing.expectEqualStrings("first-image", fallback.input().selection.model_id);
    try std.testing.expectEqualStrings(contract.metask_default_image_model, preferred.input().selection.model_id);
}

test "Metask source survives a credential change when the selected model leaves the catalog" {
    const Refresh = struct {
        fn run(runtime: *Runtime, token: []const u8, generation: u64, body: []const u8) !void {
            var session = metask_provider.CatalogSession.init(std.testing.allocator);
            defer session.deinit();
            try metask_provider.TestSupport.loadCatalogResponse(&session, "principal", token, body);
            _ = runtime.followMetaskPrincipal("principal", generation);
            const id = runtime.beginMetaskCatalogRequest(.user, .{ .ready = .{ .principal_ref = "principal", .generation = generation } }, 0).outcome.started;
            // What Account lends from now on: this token, of this generation.
            TestSupport.useSharedCredentials(runtime, "principal", token);
            TestSupport.shared_credentials.generation = generation;
            var completion = metask_provider.OwnedCatalogCompletion.init(&session);
            var port = completion.ownedPort();
            _ = runtime.completeMetaskCatalogRequest(id, &port, 0);
            try std.testing.expect(runtime.metask.catalog != null);
        }
    };
    const initial =
        \\{"object":"list","has_more":false,"data":[{"id":"selected","object":"model","type":"model","capabilities":{"endpoints":{"messages":{"supported":true}}}},{"id":"other","object":"model","type":"model","capabilities":{"endpoints":{"messages":{"supported":true}}}}]}
    ;
    const removed =
        \\{"object":"list","has_more":false,"data":[{"id":"other","object":"model","type":"model","capabilities":{"endpoints":{"messages":{"supported":true}}}}]}
    ;
    const excluded =
        \\{"object":"list","has_more":false,"data":[{"id":"selected","object":"model","type":"model","capabilities":{"endpoints":{"messages":{"supported":true},"images_generations":{"supported":true}}}},{"id":"other","object":"model","type":"model","capabilities":{"endpoints":{"messages":{"supported":true}}}}]}
    ;
    const empty =
        \\{"object":"list","has_more":false,"data":[]}
    ;
    for ([_][]const u8{ removed, excluded, empty }) |updated| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(home);
        var vault = TestVault{};
        var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
        try runtime.start(home, vault.port());
        defer {
            runtime.stop();
            runtime.deinit();
        }
        try Refresh.run(&runtime, "synthetic-authority-a", 17, initial);
        try std.testing.expect(runtime.rememberPreference(.{ .source_id = "metask", .model_id = "selected" }).accepted);
        const source_a = runtime.view().providers[0].source_generation;
        const selection = runtime.view().selection_revision;
        try Refresh.run(&runtime, "synthetic-authority-b", 18, updated);
        const source_b = runtime.view().providers[0].source_generation;
        try std.testing.expect(source_b != 0 and source_b == source_a);
        try std.testing.expectEqual(selection, runtime.view().selection_revision);
        try std.testing.expectEqualStrings("selected", runtime.view().default_selection.?.model_id);
        try std.testing.expectEqualStrings("selected", runtime.view().default_selection.?.model_id);
        try std.testing.expect((try TestSupport.resolveFixtureSelection(&runtime)) == null);
        if (!std.mem.eql(u8, updated, empty)) {
            var other = (try runtime.resolveModel(.{ .source_id = "metask", .model_id = "other" }, source_b, runtime.view().providers[0].catalog_generation)).?;
            defer other.deinit();
            try std.testing.expectEqualStrings("synthetic-authority-b", other.input().api_key);
            try std.testing.expectEqual(source_b, other.input().source_generation);
            try std.testing.expectEqual(@as(u64, 18), other.input().credential_generation);
        }
        // No new persistent shape or implicit selection is needed.
        const encoded = try registry_impl.encodeAlloc(std.testing.allocator, &runtime.registry);
        defer std.testing.allocator.free(encoded);
        var decoded = try registry_impl.decode(std.testing.allocator, encoded);
        defer decoded.deinit();
        try std.testing.expectEqual(source_b, decoded.metaskSource().?.source_generation);
        try std.testing.expectEqualStrings("selected", decoded.defaultSelection().?.model_id);
        try Refresh.run(&runtime, "synthetic-authority-b", 18, updated);
        try std.testing.expectEqual(source_b, runtime.view().providers[0].source_generation);
    }
}

test "Metask source follows its account through a switch, a return, a restart and an adoption" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    var vault = TestVault{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    try runtime.start(home, vault.port());
    defer {
        runtime.stop();
        runtime.deinit();
    }
    const models = [_]contract.ModelView{.{ .id = "model-1", .display_name = "Model One" }};
    const Account = struct { principal: []const u8, token: []const u8 };
    var seen: [4]u64 = undefined;
    for ([_]Account{
        .{ .principal = "account-a", .token = "a-1" },
        .{ .principal = "account-a", .token = "a-2" },
        .{ .principal = "account-b", .token = "b-1" },
        .{ .principal = "account-a", .token = "a-3" },
    }, &seen) |account, *generation| {
        try std.testing.expectEqual(contract.ModelsError.none, try TestSupport.refreshMetaskCatalogWithCredential(&runtime, account.principal, account.token, &models));
        generation.* = runtime.view().providers[0].source_generation;
    }
    try std.testing.expect(seen[0] == seen[1] and seen[0] == seen[3] and seen[0] != seen[2]);
    runtime.stop();
    try runtime.start(home, vault.port());
    try std.testing.expectEqual(seen[0], runtime.view().providers[0].source_generation);
    try std.testing.expect(runtime.pendingMetaskAdoption() == null);

    // An older version left the same account under a value it drew itself.
    runtime.registry.metask_source_generation = 1234;
    try std.testing.expect(runtime.rememberPreference(.{ .source_id = "metask", .model_id = "model-1" }).accepted);
    for ([_]bool{ false, true }) |writes| {
        runtime.stop();
        try runtime.start(home, vault.port());
        const adoption = runtime.pendingMetaskAdoption().?;
        try std.testing.expectEqual(@as(u64, 1234), adoption.stored);
        try std.testing.expectEqual(seen[0], adoption.derived);
        // Until it is adopted the stored value is as stable as the derived one.
        try std.testing.expectEqual(contract.ModelsError.none, try TestSupport.refreshMetaskCatalogWithCredential(&runtime, "account-a", "a-4", &models));
        try std.testing.expectEqual(@as(u64, 1234), runtime.view().providers[0].source_generation);
        const store = runtime.store;
        if (!writes) runtime.store = null;
        runtime.adoptMetaskGeneration(adoption);
        runtime.store = store;
        try std.testing.expectEqual(seen[0], runtime.view().providers[0].source_generation);
        // The file decides what is still to adopt: a record that could not
        // be written is adopted again, which moves nothing a second time.
        try std.testing.expectEqual(!writes, runtime.pendingMetaskAdoption() != null);
    }
    runtime.stop();
    try runtime.start(home, vault.port());
    try std.testing.expect(runtime.pendingMetaskAdoption() == null);
    try std.testing.expectEqual(seen[0], runtime.view().providers[0].source_generation);
}

/// Passes allocations through and remembers whether anything freed still held
/// `secret`, which is how a key that was not zeroed would be left behind.
const SecretWatchingAllocator = struct {
    secret: []const u8,
    leaked: bool = false,

    fn allocator(self: *@This()) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        return std.testing.allocator.rawAlloc(len, alignment, ra);
    }
    fn resize(_: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
        return std.testing.allocator.rawResize(bytes, alignment, len, ra);
    }
    fn remap(_: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        return std.testing.allocator.rawRemap(bytes, alignment, len, ra);
    }
    fn free(context: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (std.mem.indexOf(u8, bytes, self.secret) != null) self.leaked = true;
        std.testing.allocator.rawFree(bytes, alignment, ra);
    }
};

test "a held key is zeroed when it is dropped and when Models is destroyed" {
    const secret = "held-configured-key-0001";
    const Sink = struct {
        admitted: usize = 0,
        retired: usize = 0,
        held_at: ?[*]const u8 = null,
        retired_at: ?[*]const u8 = null,
        fn admit(context: *anyopaque, value: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            std.debug.assert(std.mem.eql(u8, value, secret));
            self.admitted += 1;
            return true;
        }
        fn retire(context: *anyopaque, value: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            std.debug.assert(std.mem.eql(u8, value, secret));
            self.retired += 1;
            self.retired_at = value.ptr;
            return true;
        }
        fn remember(context: *anyopaque, value: []const u8) std.mem.Allocator.Error!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.held_at = value.ptr;
        }
        fn port(self: *@This()) ResidentSink {
            return .{ .context = self, .admit_fn = admit, .retire_fn = retire };
        }
        fn count(context: *anyopaque, _: []const u8) std.mem.Allocator.Error!void {
            const held: *usize = @ptrCast(@alignCast(context));
            held.* += 1;
        }
    };
    // Dropped by a sync once Models stopped, or still held when it is destroyed.
    for ([_]bool{ true, false }) |drop_before_deinit| {
        var watching: SecretWatchingAllocator = .{ .secret = secret };
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var directory_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const directory_len = try tmp.dir.realPath(std.testing.io, &directory_storage);
        var vault: TestVault = .{};
        var runtime = Runtime.init(watching.allocator(), std.testing.io, std.Thread.getCurrentId());
        try runtime.start(directory_storage[0..directory_len], vault.port());
        try std.testing.expect(runtime.createWithCredential(secret, .{
            .display_name = "Local",
            .protocol = .openai_chat_completions,
            .normalized_base_url = "http://127.0.0.1:11434/v1/chat/completions",
        }).accepted);
        var sink: Sink = .{};
        runtime.syncResidentCredentials(sink.port());
        var held: usize = 0;
        try runtime.visitResidentCredentials(&held, Sink.count);
        try std.testing.expectEqual(@as(usize, 1), sink.admitted);
        try std.testing.expectEqual(@as(usize, 1), held);
        try runtime.visitResidentCredentials(&sink, Sink.remember);
        runtime.stop();
        if (drop_before_deinit) {
            runtime.syncResidentCredentials(sink.port());
            try std.testing.expectEqual(@as(usize, 1), sink.retired);
            // What leaves is the copy that was held, so a caller can tell it
            // apart by pointer from another holder's equal bytes.
            try std.testing.expectEqual(sink.held_at, sink.retired_at);
            held = 0;
            try runtime.visitResidentCredentials(&held, Sink.count);
            try std.testing.expectEqual(@as(usize, 0), held);
        }
        runtime.deinit();
        try std.testing.expect(!watching.leaked);
    }
}

test "a key the sink refuses is not read again until its revision changes or the sink can try again" {
    const Sink = struct {
        refuse: bool = true,
        admits: usize = 0,
        retires: usize = 0,
        fn admit(context: *anyopaque, _: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.admits += 1;
            return !self.refuse;
        }
        fn retire(context: *anyopaque, _: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.retires += 1;
            return !self.refuse;
        }
        fn port(self: *@This()) ResidentSink {
            return .{ .context = self, .admit_fn = admit, .retire_fn = retire };
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory_len = try tmp.dir.realPath(std.testing.io, &directory_storage);
    var vault: TestVault = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    try runtime.start(directory_storage[0..directory_len], vault.port());
    defer {
        runtime.stop();
        runtime.deinit();
    }
    try std.testing.expect(runtime.createWithCredential("first-configured-key-0001", .{
        .display_name = "Local",
        .protocol = .openai_chat_completions,
        .normalized_base_url = "http://127.0.0.1:11434/v1/chat/completions",
    }).accepted);
    var sink: Sink = .{};
    // A key the sink cannot take now is asked about once per revision.
    runtime.syncResidentCredentials(sink.port());
    runtime.syncResidentCredentials(sink.port());
    try std.testing.expectEqual(@as(usize, 1), sink.admits);
    runtime.retryRefusedResidentCredentials();
    sink.refuse = false;
    runtime.syncResidentCredentials(sink.port());
    try std.testing.expectEqual(@as(usize, 2), sink.admits);
    // So is one it cannot let go of when the key is replaced.
    sink.refuse = true;
    const view = runtime.views()[0];
    try std.testing.expect(runtime.replaceCredential("second-configured-key-02", .{ .source_id = view.id, .expected_provider_revision = view.provider_revision }).accepted);
    runtime.syncResidentCredentials(sink.port());
    runtime.syncResidentCredentials(sink.port());
    try std.testing.expectEqual(@as(usize, 1), sink.retires);
    try std.testing.expectEqual(@as(usize, 2), sink.admits);
    runtime.retryRefusedResidentCredentials();
    sink.refuse = false;
    runtime.syncResidentCredentials(sink.port());
    try std.testing.expectEqual(@as(usize, 2), sink.retires);
    try std.testing.expectEqual(@as(usize, 3), sink.admits);
}

test "every catalog helper starts the shared credential port afresh" {
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    defer runtime.deinit();
    const models = [_]contract.ModelView{.{ .id = "model-1", .display_name = "Model One" }};
    for ([_][]const u8{ "secret-a", "secret-b" }) |secret| {
        // Whatever an earlier test left behind.
        TestSupport.shared_credentials.generation = 99;
        TestSupport.shared_credentials.reads = 5;
        try TestSupport.installMetaskDefault(&runtime, "principal-1", secret, &models, "model-1", 1, 2, 3, 4);
        try std.testing.expectEqual(TestSupport.FakeMetaskCredentials.default_generation, TestSupport.shared_credentials.generation);
        try std.testing.expectEqual(@as(usize, 0), TestSupport.shared_credentials.reads);
        var candidate = (try TestSupport.resolveFixtureSelection(&runtime)).?;
        defer candidate.deinit();
        try std.testing.expectEqualStrings(secret, candidate.input().api_key);
        try std.testing.expectEqual(TestSupport.FakeMetaskCredentials.default_generation, candidate.input().credential_generation);
        try std.testing.expectEqual(@as(usize, 1), TestSupport.shared_credentials.reads);
    }
}

/// A started Models runtime for the Metask catalog tests below.
const MetaskCatalogFixture = struct {
    tmp: std.testing.TmpDir,
    vault: TestVault = .{},
    runtime: Runtime,
    credentials: TestSupport.FakeMetaskCredentials,

    fn init(self: *MetaskCatalogFixture) !void {
        self.* = .{
            .tmp = std.testing.tmpDir(.{}),
            .runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId()),
            .credentials = TestSupport.FakeMetaskCredentials.init("principal", "token-a", 17),
        };
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try self.tmp.dir.realPath(std.testing.io, &path);
        try self.runtime.start(path[0..len], self.vault.port());
        self.runtime.metask_credentials = self.credentials.port();
    }

    fn deinit(self: *MetaskCatalogFixture) void {
        self.runtime.stop();
        self.runtime.deinit();
        self.tmp.cleanup();
    }

    fn begin(self: *MetaskCatalogFixture, kind: contract.CatalogRequestKind, generation: u64, now_ms: u64) contract.CatalogRequestStart {
        return self.runtime.beginMetaskCatalogRequest(kind, .{ .ready = .{ .principal_ref = "principal", .generation = generation } }, now_ms);
    }

    /// Completes request `id` with these models; whether anything published changed.
    fn complete(self: *MetaskCatalogFixture, id: u64, models: []const contract.ModelView, now_ms: u64) !bool {
        return self.completeAs("principal", id, models, now_ms);
    }

    fn completeAs(self: *MetaskCatalogFixture, principal: []const u8, id: u64, models: []const contract.ModelView, now_ms: u64) !bool {
        var session = metask_provider.CatalogSession.init(std.testing.allocator);
        defer session.deinit();
        try metask_provider.TestSupport.replaceOwnedCatalog(&session, principal, models);
        session.http.received(200, log.RequestId.init("gw-loaded"));
        var completion = metask_provider.OwnedCatalogCompletion.init(&session);
        var port = completion.ownedPort();
        return self.runtime.completeMetaskCatalogRequest(id, &port, now_ms);
    }

    fn provider(self: *MetaskCatalogFixture) contract.ProviderView {
        return self.runtime.view().providers[0];
    }
};

const catalog_one = [_]contract.ModelView{.{ .id = "model-1", .display_name = "Model One" }};
const catalog_two = [_]contract.ModelView{ .{ .id = "model-1", .display_name = "Model One" }, .{ .id = "model-2", .display_name = "Model Two" } };
const catalog_two_reordered = [_]contract.ModelView{ .{ .id = "model-2", .display_name = "Model Two" }, .{ .id = "model-1", .display_name = "Model One" } };

test "a model the account's level locks keeps its place, still resolves, and opens with the next catalog" {
    var fixture: MetaskCatalogFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const runtime = &fixture.runtime;
    const locked = [_]contract.ModelView{ .{ .id = "model-1", .display_name = "Model One", .vip_lock = .{ .min_level = 3 } }, .{ .id = "model-2", .display_name = "Model Two" } };
    const target: contract.ModelRef = .{ .source_id = contract.metask_source_id, .model_id = "model-1" };
    _ = runtime.followMetaskPrincipal("principal", 17);
    var now: u64 = 0;
    var generation: u64 = 0;
    for ([_]struct { models: []const contract.ModelView, lock: ?contract.VipLock }{
        .{ .models = &catalog_two, .lock = null },
        .{ .models = &locked, .lock = .{ .min_level = 3 } },
        // The account's level went up: no restart, only the next catalog.
        .{ .models = &catalog_two, .lock = null },
    }) |step| {
        try std.testing.expect(try fixture.complete(fixture.begin(.user, 17, now).outcome.started, step.models, now));
        now += 1000;
        const provider = fixture.provider();
        try std.testing.expect(provider.catalog_generation != generation);
        generation = provider.catalog_generation;
        try std.testing.expectEqual(@as(usize, 2), provider.models.len);
        try std.testing.expectEqualStrings("model-1", provider.models[0].id);
        try std.testing.expectEqual(step.lock, provider.models[0].vip_lock);
        try std.testing.expectEqual(@as(?contract.VipLock, null), provider.models[1].vip_lock);
        // A Task on it is not refused here: the gateway decides.
        try std.testing.expect(runtime.lookup(target, .current) == .present);
        var candidate = (try runtime.resolveModel(target, provider.source_generation, provider.catalog_generation)).?;
        candidate.deinit();
    }
}

test "a menu read that learned nothing is recorded once by its own name and changes nothing" {
    var fixture: MetaskCatalogFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const runtime = &fixture.runtime;
    var records: log.testing.Records = .{};
    runtime.log_sink = records.sink();
    const before = runtime.view();
    var refused = metask_provider.failure(error.RateLimited);
    refused.http.received(429, log.RequestId.init("gw-load"));
    runtime.recordMenuReadFailure(.load, refused);
    runtime.recordMenuReadFailure(.ratio, metask_provider.failure(error.DeadlineExceeded));
    // Account records a refused token, and a cancelled read is no failure.
    for (std.enums.values(contract.MenuFact)) |fact| {
        runtime.recordMenuReadFailure(fact, metask_provider.failure(error.Unauthorized));
        runtime.recordMenuReadFailure(fact, metask_provider.failure(error.Cancelled));
    }
    // A 403 may be the account or the token's scope; the status is what is known.
    var forbidden = metask_provider.failure(error.Forbidden);
    forbidden.http.received(403, null);
    runtime.recordMenuReadFailure(.ratio, forbidden);
    try std.testing.expectEqual(@as(usize, 3), records.count);
    try records.expect(0, .@"models.operation_failed", .warn, .{ .operation = "read_load", .@"error" = "RateLimited", .origin = "external_service", .http_status = 429, .request_id = "gw-load" });
    try records.expect(1, .@"models.operation_failed", .warn, .{ .operation = "read_ratios", .@"error" = "DeadlineExceeded", .origin = "environment" });
    try records.expect(2, .@"models.operation_failed", .warn, .{ .operation = "read_ratios", .@"error" = "Forbidden", .origin = "external_service", .http_status = 403 });
    try std.testing.expectEqualDeep(before, runtime.view());
}

test "catalog logs a failed load, its retry, and the model a later refresh removed" {
    var fixture: MetaskCatalogFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const runtime = &fixture.runtime;
    var records: log.testing.Records = .{};
    runtime.log_sink = records.sink();
    _ = runtime.followMetaskPrincipal("principal", 17);
    const first = fixture.begin(.due, 17, 0).outcome.started;
    var failed = metask_provider.failure(error.ServiceUnavailable);
    failed.http.received(503, log.RequestId.init("gw-failed"));
    _ = runtime.failMetaskCatalogRequest(first, failed, 0);
    const retry = fixture.begin(.due, 17, metask_provider.retry_delay_ms).outcome.started;
    _ = try fixture.complete(retry, &catalog_two, metask_provider.retry_delay_ms);
    const refresh = fixture.begin(.user, 17, 3000).outcome.started;
    _ = try fixture.complete(refresh, &catalog_one, 3000);
    const final = fixture.begin(.user, 17, 4000).outcome.started;
    _ = runtime.failMetaskCatalogRequest(final, metask_provider.failure(error.Forbidden), 4000);
    try std.testing.expectEqual(@as(usize, 7), records.count);
    try records.expect(0, .@"models.source_changed", .info, .{ .changed = true, .dropped = false });
    try records.expect(1, .@"models.catalog_refreshed", .warn, .{ .catalog_request_seq = first, .kind = "due", .outcome = "failed", .@"error" = "ServiceUnavailable", .error_code = "catalog_unavailable", .origin = "external_service", .http_status = 503, .request_id = "gw-failed", .retryable = true, .model_count = 0 });
    try records.expect(2, .@"models.source_changed", .info, .{ .changed = true, .dropped = false });
    try records.expect(3, .@"models.catalog_refreshed", .info, .{ .catalog_request_seq = retry, .kind = "due", .outcome = "succeeded", .error_code = "none", .model_count = 2, .request_id = "gw-loaded" });
    try records.expect(4, .@"models.source_changed", .info, .{ .changed = true, .dropped = true, .dropped_models = 1 });
    try records.expect(5, .@"models.catalog_refreshed", .info, .{ .catalog_request_seq = refresh, .kind = "user", .outcome = "succeeded", .error_code = "none", .model_count = 1, .request_id = "gw-loaded" });
    try records.expect(6, .@"models.catalog_refreshed", .@"error", .{ .catalog_request_seq = final, .kind = "user", .outcome = "failed", .@"error" = "Forbidden", .error_code = "account_suspended", .origin = "external_service", .retryable = false });
}

test "the Metask catalog follows its account: a new credential changes nothing, another account empties it" {
    var fixture: MetaskCatalogFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const runtime = &fixture.runtime;
    // Before any account Models has nothing, and nothing is due.
    try std.testing.expectEqual(contract.CatalogState.needs_authentication, fixture.provider().catalog_state);
    try std.testing.expectEqual(contract.ModelsError.none, fixture.provider().error_code);
    try std.testing.expectEqual(@as(?u64, null), runtime.metaskCatalogNext());
    // A cold start without an account lost none: no reason to show.
    try std.testing.expect(!runtime.followMetaskPrincipal(null, 0).changed);
    try std.testing.expectEqual(contract.CatalogState.needs_authentication, fixture.provider().catalog_state);
    try std.testing.expectEqual(contract.ModelsError.none, fixture.provider().error_code);
    const first = runtime.followMetaskPrincipal("principal", 17);
    try std.testing.expect(first.changed and !first.dropped);
    try std.testing.expectEqual(contract.CatalogState.loading, fixture.provider().catalog_state);
    try std.testing.expectEqual(contract.ModelsOperation.refreshing_catalog, runtime.view().operation);
    try std.testing.expect(runtime.metaskCatalogDue(0));
    const id = fixture.begin(.due, 17, 0).outcome.started;
    try std.testing.expect(try fixture.complete(id, &catalog_one, 0));
    const loaded = fixture.provider();
    try std.testing.expectEqual(contract.CatalogState.ready, loaded.catalog_state);
    try std.testing.expectEqual(contract.ModelsOperation.idle, runtime.view().operation);
    // Renewed: the account is the same, so the catalog, its generation and
    // its next time stay as they were.
    const renewed = runtime.followMetaskPrincipal("principal", 18);
    try std.testing.expect(!renewed.changed and !renewed.dropped);
    try std.testing.expectEqual(loaded.catalog_generation, fixture.provider().catalog_generation);
    try std.testing.expect(!runtime.metaskCatalogDue(0));
    // Another account: the content goes, a request underway with it.
    const background = fixture.begin(.user, 18, 0).outcome.started;
    _ = background;
    const switched = runtime.followMetaskPrincipal("principal-b", 3);
    try std.testing.expect(switched.changed and switched.dropped);
    try std.testing.expect(runtime.metask.request == null);
    try std.testing.expectEqual(contract.CatalogState.loading, fixture.provider().catalog_state);
    try std.testing.expectEqual(@as(u64, 0), fixture.provider().catalog_generation);
    try std.testing.expectEqual(@as(usize, 0), fixture.provider().models.len);
    // Signed out: nothing is left, and the view says why.
    try std.testing.expect(runtime.followMetaskPrincipal(null, 0).changed);
    try std.testing.expectEqual(contract.CatalogState.needs_authentication, fixture.provider().catalog_state);
    try std.testing.expectEqual(contract.ModelsError.authorization_unavailable, fixture.provider().error_code);
    try std.testing.expectEqual(@as(?u64, null), runtime.metaskCatalogNext());
}

test "a Metask refresh with content in hand publishes only a change of content" {
    var fixture: MetaskCatalogFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const runtime = &fixture.runtime;
    _ = runtime.followMetaskPrincipal("principal", 17);
    try std.testing.expect(try fixture.complete(fixture.begin(.due, 17, 0).outcome.started, &catalog_two, 0));
    const generation = fixture.provider().catalog_generation;
    const source = fixture.provider().source_generation;
    // The beat runs only in front.
    try std.testing.expectEqual(@as(?u64, null), runtime.metaskCatalogNext());
    runtime.setMetaskCatalogActive(true);
    const due = metask_provider.refresh_interval_ms;
    try std.testing.expectEqual(@as(?u64, due), runtime.metaskCatalogNext());
    try std.testing.expect(fixture.begin(.due, 17, due - 1).outcome == .skipped);
    // Out of sight while underway, and when it fails.
    const failing = fixture.begin(.due, 17, due);
    try std.testing.expect(!failing.changed);
    try std.testing.expectEqual(contract.ModelsOperation.idle, runtime.view().operation);
    try std.testing.expect(!runtime.failMetaskCatalogRequest(failing.outcome.started, .{ .code = .catalog_unavailable, .retryable = true }, due));
    try std.testing.expectEqual(contract.CatalogState.ready, fixture.provider().catalog_state);
    try std.testing.expectEqual(@as(?u64, 2 * due), runtime.metaskCatalogNext());
    // The same content, in another order, is no change.
    try std.testing.expect(!try fixture.complete(fixture.begin(.due, 17, 2 * due).outcome.started, &catalog_two_reordered, 2 * due));
    try std.testing.expectEqual(generation, fixture.provider().catalog_generation);
    try std.testing.expectEqualStrings("model-1", fixture.provider().models[0].id);
    // A model gone is: the whole catalog is replaced under a new generation,
    // the source identity untouched.
    try std.testing.expect(try fixture.complete(fixture.begin(.due, 17, 3 * due).outcome.started, &catalog_one, 3 * due));
    try std.testing.expect(generation != fixture.provider().catalog_generation);
    try std.testing.expectEqual(source, fixture.provider().source_generation);
    try std.testing.expectEqual(@as(usize, 1), fixture.provider().models.len);
    // The person's own refresh shows while it runs.
    const own = fixture.begin(.user, 17, 3 * due);
    try std.testing.expect(own.changed);
    try std.testing.expectEqual(contract.ModelsOperation.refreshing_catalog, runtime.view().operation);
    try std.testing.expect(try fixture.complete(own.outcome.started, &catalog_one, 3 * due));
    try std.testing.expectEqual(contract.ModelsOperation.idle, runtime.view().operation);
    // In the background nothing comes due, however long it stays there.
    runtime.setMetaskCatalogActive(false);
    try std.testing.expectEqual(@as(?u64, null), runtime.metaskCatalogNext());
    try std.testing.expect(!runtime.metaskCatalogDue(10 * due));
    // Back in front after its time passed: due at once.
    runtime.setMetaskCatalogActive(true);
    try std.testing.expect(runtime.metaskCatalogDue(10 * due));
}

test "a Metask load tries once more before it fails, and stays lit in between" {
    var fixture: MetaskCatalogFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const runtime = &fixture.runtime;
    _ = runtime.followMetaskPrincipal("principal", 17);
    const first = fixture.begin(.due, 17, 0).outcome.started;
    // The first failure is not the end of the load anyone waits for.
    try std.testing.expect(!runtime.failMetaskCatalogRequest(first, .{ .code = .catalog_unavailable, .retryable = true }, 0));
    try std.testing.expectEqual(contract.CatalogState.loading, fixture.provider().catalog_state);
    try std.testing.expectEqual(contract.ModelsOperation.refreshing_catalog, runtime.view().operation);
    try std.testing.expectEqual(contract.MetaskCatalogAvailability.loading, runtime.metaskCatalog());
    try std.testing.expectEqual(@as(?u64, metask_provider.retry_delay_ms), runtime.metaskCatalogNext());
    try std.testing.expect(!runtime.metaskCatalogDue(metask_provider.retry_delay_ms - 1));
    // An Account publication in between does not try the same token early.
    _ = runtime.followMetaskPrincipal("principal", 17);
    try std.testing.expectEqual(@as(?u64, metask_provider.retry_delay_ms), runtime.metaskCatalogNext());
    const second = fixture.begin(.due, 17, metask_provider.retry_delay_ms).outcome.started;
    try std.testing.expect(runtime.failMetaskCatalogRequest(second, .{ .code = .catalog_unavailable, .retryable = true }, metask_provider.retry_delay_ms));
    try std.testing.expectEqual(contract.CatalogState.failed, fixture.provider().catalog_state);
    try std.testing.expectEqual(contract.ModelsError.catalog_unavailable, fixture.provider().error_code);
    try std.testing.expectEqual(contract.ModelsOperation.idle, runtime.view().operation);
    // A failure nothing changes soon ends the load at once.
    _ = runtime.followMetaskPrincipal(null, 0);
    _ = runtime.followMetaskPrincipal("principal", 17);
    const refused = fixture.begin(.due, 17, 0).outcome.started;
    try std.testing.expect(runtime.failMetaskCatalogRequest(refused, .{ .code = .catalog_invalid, .retryable = false }, 0));
    try std.testing.expectEqual(contract.CatalogState.failed, fixture.provider().catalog_state);
}

test "a failed Metask load tries once with another credential, out of sight, and the person's retry is the load they see" {
    var fixture: MetaskCatalogFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const runtime = &fixture.runtime;
    _ = runtime.followMetaskPrincipal("principal", 17);
    _ = runtime.failMetaskCatalogRequest(fixture.begin(.due, 17, 0).outcome.started, .{ .code = .catalog_unavailable, .retryable = true }, 0);
    _ = runtime.failMetaskCatalogRequest(fixture.begin(.due, 17, 2_000).outcome.started, .{ .code = .catalog_unavailable, .retryable = true }, 2_000);
    try std.testing.expectEqual(contract.CatalogState.failed, fixture.provider().catalog_state);
    // The credential it failed with asks for nothing again.
    _ = runtime.followMetaskPrincipal("principal", 17);
    try std.testing.expect(!runtime.metaskCatalogDue(2_000));
    // Another one does, in front or not, and out of sight.
    _ = runtime.followMetaskPrincipal("principal", 18);
    try std.testing.expect(runtime.metaskCatalogDue(2_000));
    const quiet = fixture.begin(.due, 18, 2_000);
    try std.testing.expect(!quiet.changed);
    try std.testing.expectEqual(contract.CatalogState.failed, fixture.provider().catalog_state);
    try std.testing.expectEqual(contract.ModelsOperation.idle, runtime.view().operation);
    // The person asks meanwhile: that request becomes the load they see.
    try std.testing.expect(runtime.joinMetaskCatalogRequest());
    try std.testing.expectEqual(contract.CatalogState.loading, fixture.provider().catalog_state);
    try std.testing.expectEqual(contract.ModelsOperation.refreshing_catalog, runtime.view().operation);
    try std.testing.expect(runtime.metask.request.?.visible);
    try std.testing.expect(try fixture.complete(quiet.outcome.started, &catalog_one, 2_000));
    try std.testing.expectEqual(contract.CatalogState.ready, fixture.provider().catalog_state);
    try std.testing.expectEqual(contract.ModelsOperation.idle, runtime.view().operation);
}

test "a Metask load that fails after Account renewed under it tries the new credential at once" {
    var fixture: MetaskCatalogFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const runtime = &fixture.runtime;
    const retry = metask_provider.retry_delay_ms;
    _ = runtime.followMetaskPrincipal("principal", 17);
    _ = runtime.failMetaskCatalogRequest(fixture.begin(.due, 17, 0).outcome.started, .{ .code = .catalog_unavailable, .retryable = true }, 0);
    // The second try goes out with 17, and Account renews while it is underway.
    const second = fixture.begin(.due, 17, retry).outcome.started;
    _ = runtime.followMetaskPrincipal("principal", 18);
    try std.testing.expect(runtime.failMetaskCatalogRequest(second, .{ .code = .catalog_unavailable, .retryable = true }, retry));
    try std.testing.expectEqual(contract.CatalogState.failed, fixture.provider().catalog_state);
    // Not the beat: 18 has not been tried.
    try std.testing.expect(runtime.metaskCatalogDue(retry));
    const third = fixture.begin(.due, 18, retry);
    try std.testing.expect(!third.changed);
    try std.testing.expect(!runtime.failMetaskCatalogRequest(third.outcome.started, .{ .code = .catalog_unavailable, .retryable = true }, retry));
    // 18 failed too: now the beat.
    try std.testing.expect(!runtime.metaskCatalogDue(retry));
    try std.testing.expectEqual(@as(?u64, null), runtime.metaskCatalogNext());
    runtime.setMetaskCatalogActive(true);
    try std.testing.expectEqual(@as(?u64, retry + metask_provider.refresh_interval_ms), runtime.metaskCatalogNext());
}

test "a Metask request without a credential waits for Account, and models.json never stops the catalog" {
    var fixture: MetaskCatalogFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const runtime = &fixture.runtime;
    _ = runtime.followMetaskPrincipal("principal", 17);
    // No credential to give now: the load waits for Account's next one.
    const waiting = runtime.beginMetaskCatalogRequest(.due, .unavailable, 0);
    try std.testing.expectEqual(contract.ModelsError.authorization_unavailable, waiting.outcome.rejected);
    try std.testing.expectEqual(contract.CatalogState.loading, fixture.provider().catalog_state);
    try std.testing.expectEqual(@as(?u64, null), runtime.metaskCatalogNext());
    _ = runtime.followMetaskPrincipal("principal", 17);
    try std.testing.expect(runtime.metaskCatalogDue(0));
    try std.testing.expect(try fixture.complete(fixture.begin(.due, 17, 0).outcome.started, &catalog_one, 0));
    // With content, a beat without a credential just skips.
    runtime.setMetaskCatalogActive(true);
    const due = metask_provider.refresh_interval_ms;
    _ = runtime.beginMetaskCatalogRequest(.due, .unavailable, due);
    try std.testing.expectEqual(@as(?u64, 2 * due), runtime.metaskCatalogNext());
    // A models.json that cannot be trusted has no say in the catalog: the
    // beat stays, and the person's request starts and lands.
    runtime.store_healthy = false;
    try std.testing.expectEqual(@as(?u64, 2 * due), runtime.metaskCatalogNext());
    const generation = fixture.provider().catalog_generation;
    _ = try fixture.complete(fixture.begin(.user, 17, 2 * due).outcome.started, &catalog_two, 2 * due);
    try std.testing.expect(fixture.provider().catalog_generation != generation);
    // A reset leaves the catalog as it is, its account recorded.
    try std.testing.expect(runtime.resetStore().accepted);
    try std.testing.expectEqual(contract.CatalogState.ready, fixture.provider().catalog_state);
    try std.testing.expect(runtime.metaskCatalogNext() != null);
    try std.testing.expectEqualStrings("principal", runtime.registry.metaskSource().?.principal_ref);
}

test "Metask resolution reads the credential once, for the catalog's account only" {
    var fixture: MetaskCatalogFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const runtime = &fixture.runtime;
    _ = runtime.followMetaskPrincipal("principal", 17);
    try std.testing.expect(try fixture.complete(fixture.begin(.due, 17, 0).outcome.started, &catalog_one, 0));
    const provider = fixture.provider();
    const target: contract.ModelRef = .{ .source_id = "metask", .model_id = "model-1" };
    const reads = fixture.credentials.reads;
    fixture.credentials.generation = 21;
    var candidate = (try runtime.resolveModel(target, provider.source_generation, provider.catalog_generation)).?;
    defer candidate.deinit();
    try std.testing.expectEqual(reads + 1, fixture.credentials.reads);
    try std.testing.expectEqualStrings("token-a", candidate.input().api_key);
    try std.testing.expectEqual(@as(u64, 21), candidate.input().credential_generation);
    // Another account's credential, or none, resolves nothing.
    fixture.credentials.set("principal-b", "token-b");
    try std.testing.expect((try runtime.resolveModel(target, provider.source_generation, provider.catalog_generation)) == null);
    fixture.credentials.set("principal", "");
    try std.testing.expect((try runtime.resolveModel(target, provider.source_generation, provider.catalog_generation)) == null);
}

test "one lookup answers every source state for both identities" {
    var fixture: MetaskCatalogFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const runtime = &fixture.runtime;
    const metask: contract.ModelRef = .{ .source_id = contract.metask_source_id, .model_id = "model-1" };
    const custom: contract.ModelRef = .{ .source_id = TestVault.slot, .model_id = "gpt-5" };
    try std.testing.expect(runtime.lookup(metask, .current) == .not_ready);
    try std.testing.expect(runtime.lookup(custom, .current) == .source_changed);
    _ = runtime.followMetaskPrincipal("principal", 17);
    try std.testing.expect(try fixture.complete(fixture.begin(.due, 17, 0).outcome.started, &catalog_one, 0));
    try createTestProviderWithModel(runtime, "provider-secret", .{
        .display_name = "OpenAI",
        .protocol = .openai_responses,
        .normalized_base_url = "https://api.openai.com/v1/responses",
    }, .{ .id = "gpt-5" });
    // Listed but never tested: the source answers, without this model.
    try std.testing.expect(runtime.lookup(custom, .current) == .missing);
    const untested = runtime.views()[0];
    const probe: contract.CustomModelTestCommand = .{
        .model = custom,
        .expected_provider_revision = untested.provider_revision,
        .expected_source_generation = untested.source_generation,
        .expected_catalog_generation = untested.catalog_generation,
    };
    try std.testing.expect(runtime.submitCommand(.{ .test_model = probe }).accepted);
    try std.testing.expect(runtime.completeTest(probe, .connected).accepted);

    const source = fixture.provider();
    const provider = runtime.views()[0];
    const Row = struct { target: contract.ModelRef, expect: Expect, answer: std.meta.Tag(Lookup) };
    for ([_]Row{
        .{ .target = metask, .expect = .current, .answer = .present },
        .{ .target = metask, .expect = .{ .bound = source.source_generation }, .answer = .present },
        .{ .target = metask, .expect = .{ .bound = source.source_generation +% 1 }, .answer = .source_changed },
        .{ .target = .{ .source_id = contract.metask_source_id, .model_id = "absent" }, .expect = .current, .answer = .missing },
        .{ .target = custom, .expect = .current, .answer = .present },
        .{ .target = custom, .expect = .{ .bound = provider.source_generation }, .answer = .present },
        .{ .target = custom, .expect = .{ .bound = provider.source_generation +% 1 }, .answer = .source_changed },
        .{ .target = .{ .source_id = TestVault.slot, .model_id = "absent" }, .expect = .current, .answer = .missing },
        .{ .target = .{ .source_id = "removed", .model_id = "gpt-5" }, .expect = .current, .answer = .source_changed },
    }) |row| try std.testing.expectEqual(row.answer, std.meta.activeTag(runtime.lookup(row.target, row.expect)));
    const found = runtime.lookup(custom, .current).present;
    try std.testing.expectEqual(contract.Protocol.openai_responses, found.target.protocol);
    try std.testing.expectEqual(provider.catalog_generation, found.catalog_generation);
    // The one exact judgement holds both generations, and only both.
    try std.testing.expect(runtime.exact(custom, provider.source_generation, provider.catalog_generation) != null);
    try std.testing.expect(runtime.exact(custom, provider.source_generation, provider.catalog_generation +% 1) == null);
    try std.testing.expect(runtime.exact(metask, source.source_generation, source.catalog_generation +% 1) == null);
    try std.testing.expect(runtime.exact(custom, 0, provider.catalog_generation) == null);
    // A key gone from the store keeps its generation: no answer yet.
    fixture.vault.present = false;
    try std.testing.expect((try runtime.resolveModel(custom, provider.source_generation, provider.catalog_generation)) == null);
    try std.testing.expect(runtime.lookup(custom, .{ .bound = provider.source_generation }) == .not_ready);
    // models.json has no say in Metask.
    runtime.store_healthy = false;
    try std.testing.expect(runtime.lookup(metask, .current) == .present);

    // A models.json this version cannot decode leaves no provider to find:
    // the answer must still be "not now", never "gone".
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path);
    try writeTestFile(&tmp.dir, registry_impl.store_file_name, "{\"schema\":4}");
    var vault: TestVault = .{};
    var unread = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    try unread.start(path[0..length], vault.port());
    defer {
        unread.stop();
        unread.deinit();
    }
    try std.testing.expect(!unread.store_healthy);
    try std.testing.expect(unread.lookup(custom, .{ .bound = provider.source_generation }) == .not_ready);
    unread.store_healthy = true;
    try std.testing.expect(unread.lookup(custom, .{ .bound = provider.source_generation }) == .source_changed);
}

const reasoning_catalog = [_]contract.ModelView{
    .{ .id = "kimi", .display_name = "Kimi", .reasoning_effort = .{ .efforts = &.{ .low, .high, .max }, .selected = .max } },
    .{ .id = "hy4", .display_name = "Hy4", .reasoning_effort = .{ .efforts = &.{ .low, .high }, .selected = .high } },
    .{ .id = "plain", .display_name = "Plain" },
};
const reasoning_catalog_without_kimi = [_]contract.ModelView{reasoning_catalog[1]};

fn testSelectedEffort(runtime: *Runtime, model_id: []const u8) ?contract.ReasoningEffort {
    for (runtime.view().providers[0].models) |model| if (std.mem.eql(u8, model.id, model_id))
        return (model.reasoning_effort orelse return null).selected;
    unreachable;
}

fn testReadEfforts(dir: std.Io.Dir) ![]u8 {
    return dir.readFileAlloc(std.testing.io, reasoning_efforts_file_name, std.testing.allocator, .limited(4096));
}

test "a model's reasoning effort is remembered for every Task and only where its catalog offers it" {
    var fixture: MetaskCatalogFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const runtime = &fixture.runtime;
    const kimi: contract.ModelRef = .{ .source_id = contract.metask_source_id, .model_id = "kimi" };
    const hy4: contract.ModelRef = .{ .source_id = contract.metask_source_id, .model_id = "hy4" };
    // No catalog yet: nothing can be set.
    try std.testing.expectEqual(contract.ReasoningEffortResult.unavailable, runtime.setReasoningEffort(kimi, .low));
    _ = runtime.followMetaskPrincipal("principal", 17);
    try std.testing.expect(try fixture.complete(fixture.begin(.due, 17, 0).outcome.started, &reasoning_catalog, 0));

    // Never chosen: the menu shows the default, a Run asks for nothing.
    try std.testing.expectEqual(@as(?contract.ReasoningEffort, .max), testSelectedEffort(runtime, "kimi"));
    try std.testing.expectEqual(@as(?contract.ReasoningEffort, null), runtime.reasoningEffortToApply(kimi));
    try std.testing.expectEqual(@as(?contract.ReasoningEffort, null), testSelectedEffort(runtime, "plain"));

    try std.testing.expectEqual(contract.ReasoningEffortResult.accepted, runtime.setReasoningEffort(kimi, .low));
    try std.testing.expectEqual(@as(?contract.ReasoningEffort, .low), testSelectedEffort(runtime, "kimi"));
    try std.testing.expectEqual(@as(?contract.ReasoningEffort, .low), runtime.reasoningEffortToApply(kimi));
    // Models do not share a choice.
    try std.testing.expectEqual(@as(?contract.ReasoningEffort, null), runtime.reasoningEffortToApply(hy4));
    {
        const saved = try testReadEfforts(fixture.tmp.dir);
        defer std.testing.allocator.free(saved);
        try std.testing.expectEqualStrings(
            \\{"schema":1,"entries":[{"source_id":"metask","model_id":"kimi","effort":"low"}]}
        , saved);
    }

    // What the catalog does not offer cannot be set.
    for ([_]struct { contract.ModelRef, contract.ReasoningEffort }{
        .{ hy4, .max },
        .{ .{ .source_id = contract.metask_source_id, .model_id = "plain" }, .low },
        .{ .{ .source_id = contract.metask_source_id, .model_id = "missing" }, .low },
        .{ .{ .source_id = "custom-provider-0123456789abcdef0123456789abcdef", .model_id = "kimi" }, .low },
    }) |case| try std.testing.expectEqual(contract.ReasoningEffortResult.unavailable, runtime.setReasoningEffort(case[0], case[1]));

    // The same effort again writes nothing.
    fixture.runtime.efforts_store.?.commit_fault = .write_failed;
    try std.testing.expectEqual(contract.ReasoningEffortResult.accepted, runtime.setReasoningEffort(kimi, .low));
    // A write that fails changes nothing remembered, and is recorded once
    // with the store's error.
    var records: log.testing.Records = .{ .only = .@"models.operation_failed" };
    runtime.log_sink = records.sink();
    try std.testing.expectEqual(contract.ReasoningEffortResult.persistence_failed, runtime.setReasoningEffort(kimi, .high));
    runtime.log_sink = null;
    try std.testing.expectEqual(@as(usize, 1), records.count);
    try records.expect(0, .@"models.operation_failed", .@"error", .{
        .operation = "set_reasoning_effort",
        .stage = "commit",
        .reason = "persistence_failed",
        .@"error" = "WriteFailed",
        .origin = @tagName(log.storageFailureOrigin(error.WriteFailed)),
    });
    try std.testing.expectEqual(@as(?contract.ReasoningEffort, .low), runtime.reasoningEffortToApply(kimi));
    try std.testing.expectEqual(@as(?contract.ReasoningEffort, .low), testSelectedEffort(runtime, "kimi"));
    fixture.runtime.efforts_store.?.commit_fault = .none;

    // Kimi leaves the catalog: it asks for nothing, and the next write forgets it.
    try std.testing.expect(try fixture.complete(fixture.begin(.user, 17, 1).outcome.started, &reasoning_catalog_without_kimi, 1));
    try std.testing.expectEqual(@as(?contract.ReasoningEffort, null), runtime.reasoningEffortToApply(kimi));
    try std.testing.expectEqual(contract.ReasoningEffortResult.accepted, runtime.setReasoningEffort(hy4, .low));
    {
        const saved = try testReadEfforts(fixture.tmp.dir);
        defer std.testing.allocator.free(saved);
        try std.testing.expectEqualStrings(
            \\{"schema":1,"entries":[{"source_id":"metask","model_id":"hy4","effort":"low"}]}
        , saved);
    }

    // A restart reads what was saved.
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try fixture.tmp.dir.realPath(std.testing.io, &path);
    runtime.stop();
    try runtime.start(path[0..len], fixture.vault.port());
    runtime.metask_credentials = fixture.credentials.port();
    _ = runtime.followMetaskPrincipal("principal", 17);
    try std.testing.expect(try fixture.complete(fixture.begin(.due, 17, 2).outcome.started, &reasoning_catalog, 2));
    try std.testing.expectEqual(@as(?contract.ReasoningEffort, .low), runtime.reasoningEffortToApply(hy4));
    try std.testing.expectEqual(@as(?contract.ReasoningEffort, null), runtime.reasoningEffortToApply(kimi));
}

test "a reasoning-efforts file this version cannot read is an empty table the next choice replaces" {
    for ([_][]const u8{
        "not json",
        \\{"schema":2,"entries":[]}
        ,
        \\{"schema":1,"entries":[{"source_id":"metask","model_id":"kimi","effort":"none"}]}
        ,
        \\{"schema":1,"entries":[{"source_id":"metask","model_id":"kimi","effort":"low"},{"source_id":"metask","model_id":"kimi","effort":"high"}]}
        ,
        \\{"schema":1,"entries":[{"source_id":"other","model_id":"kimi","effort":"low"}]}
        ,
        \\{"schema":1,"entries":[],"extra":true}
        ,
    }) |unreadable| {
        var fixture: MetaskCatalogFixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        const runtime = &fixture.runtime;
        try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = reasoning_efforts_file_name, .data = unreadable });
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try fixture.tmp.dir.realPath(std.testing.io, &path);
        runtime.stop();
        try runtime.start(path[0..len], fixture.vault.port());
        runtime.metask_credentials = fixture.credentials.port();
        try std.testing.expectEqual(@as(usize, 0), runtime.reasoning_efforts.items.len);
        // models.json is not touched by it.
        try std.testing.expect(runtime.store_healthy);
        _ = runtime.followMetaskPrincipal("principal", 17);
        try std.testing.expect(try fixture.complete(fixture.begin(.due, 17, 0).outcome.started, &reasoning_catalog, 0));
        try std.testing.expectEqual(@as(?contract.ReasoningEffort, .max), testSelectedEffort(runtime, "kimi"));
        try std.testing.expectEqual(contract.ReasoningEffortResult.accepted, runtime.setReasoningEffort(.{ .source_id = contract.metask_source_id, .model_id = "kimi" }, .high));
        const saved = try testReadEfforts(fixture.tmp.dir);
        defer std.testing.allocator.free(saved);
        try std.testing.expectEqualStrings(
            \\{"schema":1,"entries":[{"source_id":"metask","model_id":"kimi","effort":"high"}]}
        , saved);
    }
}

test "a switched account's catalog loads whatever models.json can take" {
    for ([_]enum { untrusted, write_fails }{ .untrusted, .write_fails }) |case| {
        var fixture: MetaskCatalogFixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        const runtime = &fixture.runtime;
        _ = runtime.followMetaskPrincipal("principal", 17);
        try std.testing.expect(try fixture.complete(fixture.begin(.due, 17, 0).outcome.started, &catalog_one, 0));
        switch (case) {
            .untrusted => runtime.store_healthy = false,
            .write_fails => runtime.store.?.commit_fault = .write_failed,
        }
        _ = runtime.followMetaskPrincipal("other", 18);
        const credential: contract.CatalogCredential = .{ .ready = .{ .principal_ref = "other", .generation = 18 } };
        _ = try fixture.completeAs("other", runtime.beginMetaskCatalogRequest(.due, credential, 0).outcome.started, &catalog_one, 0);
        // The account's catalog is in hand and answers; only its record waits.
        const derived = registry_impl.metaskSourceGeneration("other");
        try std.testing.expectEqual(contract.MetaskCatalogAvailability.ready, runtime.metaskCatalog());
        try std.testing.expectEqual(derived, fixture.provider().source_generation);
        try std.testing.expect(runtime.lookup(.{ .source_id = contract.metask_source_id, .model_id = "model-1" }, .{ .bound = derived }) == .present);
        try std.testing.expectEqualStrings("principal", runtime.registry.metaskSource().?.principal_ref);
        try std.testing.expectEqual(case == .write_fails, runtime.store_healthy);
        // Once models.json takes a write, the next catalog that lands records it.
        runtime.store_healthy = true;
        runtime.store.?.commit_fault = .none;
        _ = try fixture.completeAs("other", runtime.beginMetaskCatalogRequest(.user, credential, 1).outcome.started, &catalog_one, 1);
        try std.testing.expectEqualStrings("other", runtime.registry.metaskSource().?.principal_ref);
    }
}

/// What an older version wrote: a drawn generation, not the derived one.
const older_record = "{\"schema\":3,\"metask\":{\"principal_ref\":\"principal\",\"source_generation\":1234},\"default_selection\":null,\"selection_revision\":0,\"pending_credential_deletions\":[],\"custom_providers\":[]}";

test "an older version's generation is rewritten from the record, whatever account memory holds" {
    const recorded = older_record;
    for ([_][]const u8{ "principal", "other" }) |landed| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &path);
        // Started on a file this version cannot read, an account's catalog
        // landed; the file then turned out to be an older version's.
        try writeTestFile(&tmp.dir, registry_impl.store_file_name, "{\"schema\":4}");
        var vault: TestVault = .{};
        var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
        try runtime.start(path[0..length], vault.port());
        defer {
            runtime.stop();
            runtime.deinit();
        }
        try std.testing.expectEqual(contract.ModelsError.none, try TestSupport.refreshMetaskCatalog(&runtime, landed, &catalog_one));
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = registry_impl.store_file_name, .data = recorded });
        try std.testing.expect(runtime.resetStore().accepted);
        const adoption = runtime.pendingMetaskAdoption() orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(@as(u64, 1234), adoption.stored);
        try std.testing.expectEqual(registry_impl.metaskSourceGeneration("principal"), adoption.derived);
        runtime.adoptMetaskGeneration(adoption);
        // Memory keeps the account whose content it holds; the record follows it.
        try std.testing.expectEqual(registry_impl.metaskSourceGeneration(landed), runtime.view().providers[0].source_generation);
        try std.testing.expectEqualStrings(landed, runtime.registry.metaskSource().?.principal_ref);
        try std.testing.expect(runtime.pendingMetaskAdoption() == null);
    }
}

test "an older version's generation outlasts a switch until Schedule has moved its bindings" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path);
    try writeTestFile(&tmp.dir, registry_impl.store_file_name, older_record);
    var vault: TestVault = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    try runtime.start(path[0..length], vault.port());
    defer {
        runtime.stop();
        runtime.deinit();
    }
    const adoption = runtime.pendingMetaskAdoption() orelse return error.TestExpectedEqual;
    // Schedule has not moved the bindings yet when another account's
    // catalog lands: memory follows it, the record keeps what is owed.
    try std.testing.expectEqual(contract.ModelsError.none, try TestSupport.refreshMetaskCatalog(&runtime, "other", &catalog_one));
    try std.testing.expectEqual(registry_impl.metaskSourceGeneration("other"), runtime.view().providers[0].source_generation);
    try std.testing.expectEqual(adoption, runtime.pendingMetaskAdoption().?);
    // Once they are moved, the record follows memory.
    runtime.adoptMetaskGeneration(adoption);
    try std.testing.expectEqualStrings("other", runtime.registry.metaskSource().?.principal_ref);
    try std.testing.expect(runtime.pendingMetaskAdoption() == null);
}

test "a commit that only keeps records stops nothing when its outcome is unknown" {
    var fixture: MetaskCatalogFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const runtime = &fixture.runtime;
    const spec: contract.CustomProviderSpec = .{
        .display_name = "OpenAI",
        .protocol = .openai_responses,
        .normalized_base_url = "https://api.openai.com/v1/responses",
    };
    // Only the changes a person asked for are recorded when they fail.
    var records: log.testing.Records = .{ .only = .@"models.operation_failed" };
    runtime.log_sink = records.sink();
    defer runtime.log_sink = null;
    runtime.store.?.commit_fault = .outcome_unknown;
    // The tombstone a new provider is reserved under.
    try std.testing.expect(!runtime.createWithCredential("provider-secret", spec).accepted);
    try std.testing.expect(runtime.store_healthy);
    runtime.store.?.commit_fault = .none;
    try createTestProviderWithModel(runtime, "provider-secret", spec, .{ .id = "gpt-5" });
    // A record of the Metask source.
    _ = runtime.followMetaskPrincipal("principal", 17);
    runtime.store.?.commit_fault = .outcome_unknown;
    try std.testing.expect(try fixture.complete(fixture.begin(.due, 17, 0).outcome.started, &catalog_one, 0));
    try std.testing.expect(runtime.store_healthy);
    // A tombstone whose key is gone.
    runtime.store.?.commit_fault = .none;
    var reserved = try runtime.registry.clone();
    defer reserved.deinit();
    try reserved.reserveCredentialDeletion("custom-provider-00000000000000000000000000000002");
    try std.testing.expect(runtime.commitCandidate(&reserved, false, .bookkeeping, null).accepted);
    runtime.store.?.commit_fault = .outcome_unknown;
    runtime.drainCredentialCleanup();
    try std.testing.expect(runtime.store_healthy);
    try std.testing.expectEqual(@as(usize, 1), runtime.registry.credentialDeletions().len);
    // A key the store lost, recorded nowhere.
    const provider = runtime.views()[0];
    runtime.store.?.commit_fault = .write_failed;
    fixture.vault.present = false;
    _ = try runtime.resolveModel(.{ .source_id = provider.id, .model_id = "gpt-5" }, provider.source_generation, provider.catalog_generation);
    try std.testing.expect(runtime.store_healthy);
    // A change to what a Custom Provider can do is another matter.
    runtime.store.?.commit_fault = .outcome_unknown;
    const current = runtime.views()[0];
    try std.testing.expect(!runtime.submitCommand(.{ .add_custom_model = .{
        .source_id = current.id,
        .expected_provider_revision = current.provider_revision,
        .expected_catalog_generation = current.catalog_generation,
        .model = .{ .id = "gpt-6" },
    } }).accepted);
    try std.testing.expect(!runtime.store_healthy);
    try std.testing.expectEqual(@as(usize, 2), records.count);
    inline for (.{ "create_provider", "add_model" }, 0..) |operation, index| try records.expect(index, .@"models.operation_failed", .@"error", .{
        .operation = operation,
        .stage = "commit",
        .reason = "persistence_unavailable",
        .@"error" = "PersistenceOutcomeUnknown",
        .origin = @tagName(log.storageFailureOrigin(error.PersistenceOutcomeUnknown)),
    });
}

test "denied canonical readback reports one environmental health transition for an authority command" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: MetaskCatalogFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const runtime = &fixture.runtime;
    try createTestProviderWithModel(runtime, "provider-secret", .{
        .display_name = "Test",
        .protocol = .openai_responses,
        .normalized_base_url = "https://api.openai.com/v1/responses",
    }, .{ .id = "first" });
    var records: log.testing.Records = .{};
    runtime.log_sink = records.sink();
    const file = registry_impl.store_file_name;
    try fixture.tmp.dir.setFilePermissions(std.testing.io, file, .fromMode(0), .{});
    defer fixture.tmp.dir.setFilePermissions(std.testing.io, file, .fromMode(0o600), .{}) catch unreachable;
    if (fixture.tmp.dir.openFile(std.testing.io, file, .{})) |readable| {
        readable.close(std.testing.io);
        return error.SkipZigTest;
    } else |err| try std.testing.expect(err == error.AccessDenied or err == error.PermissionDenied);
    runtime.store.?.commit_fault = .outcome_unknown;
    const current = runtime.views()[0];
    const command: contract.CustomProviderCommand = .{ .add_custom_model = .{
        .source_id = current.id,
        .expected_provider_revision = current.provider_revision,
        .expected_catalog_generation = current.catalog_generation,
        .model = .{ .id = "second" },
    } };
    try std.testing.expect(!runtime.submitCommand(command).accepted);
    try std.testing.expect(!runtime.submitCommand(command).accepted);
    try std.testing.expectEqual(contract.PersistenceHealth.recovery_required, runtime.view().persistence_health);
    try records.expect(0, .@"storage.health_changed", .@"error", .{ .store = "models", .from = "ready", .to = "recovery_required", .origin = "environment" });
    // The command whose readback was denied is recorded once. The second
    // finds the store already unavailable and records nothing.
    try records.expect(1, .@"models.operation_failed", .@"error", .{
        .operation = "add_model",
        .stage = "commit",
        .reason = "persistence_unavailable",
        .@"error" = "AccessDenied",
        .origin = "environment",
    });
    try std.testing.expectEqual(2, records.count);
}

const newer_store = "{\"schema\":4,\"pending_credential_deletions\":[\"custom-provider-cccccccccccccccccccccccccccccccc\"],\"custom_providers\":[{\"id\":\"custom-provider-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"newer\":true},{\"id\":\"custom-provider-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\"}]}";

test "an explicit reset sets the original aside and keeps every key it names" {
    var oversized: [70 * 1024]u8 = undefined;
    @memset(&oversized, ' ');
    const Row = struct { bytes: []const u8, aside: bool };
    for ([_]Row{
        .{ .bytes = newer_store, .aside = true },
        .{ .bytes = "not-json", .aside = true },
        .{ .bytes = &oversized, .aside = true },
        // An empty file is a missing one: nothing is set aside or kept.
        .{ .bytes = "", .aside = false },
    }, 0..) |row, index| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &path);
        try writeTestFile(&tmp.dir, registry_impl.store_file_name, row.bytes);
        var vault: CleanupTestVault = .{};
        var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
        try runtime.start(path[0..length], vault.port());
        defer {
            runtime.stop();
            runtime.deinit();
        }
        try std.testing.expect(!runtime.store_healthy);
        if (index == 0) {
            // A catalog request underway holds no reset back, and outlives it.
            try std.testing.expectEqual(contract.ModelsError.none, try TestSupport.refreshMetaskCatalog(&runtime, "principal", &catalog_one));
            _ = runtime.beginMetaskCatalogRequest(.user, .{ .ready = .{ .principal_ref = "principal", .generation = TestSupport.FakeMetaskCredentials.default_generation } }, 0).outcome.started;
        }
        try std.testing.expect(runtime.resetStore().accepted);
        try std.testing.expect(runtime.store_healthy);
        try std.testing.expectEqual(@as(usize, 0), vault.call_count);
        try std.testing.expectEqual(row.aside, runtime.view().error_code == .credentials_retained);
        const aside = try quarantinedFile(&tmp.dir);
        defer if (aside) |bytes| std.testing.allocator.free(bytes);
        try std.testing.expectEqual(row.aside, aside != null);
        if (aside) |bytes| try std.testing.expectEqualStrings(row.bytes, bytes);
        if (index == 0) {
            try std.testing.expectEqual(contract.MetaskCatalogAvailability.ready, runtime.metaskCatalog());
            try std.testing.expect(runtime.metask.request != null);
        }
    }
}

test "a reset that cannot commit leaves models.json where it can be read again" {
    var oversized: [70 * 1024]u8 = undefined;
    @memset(&oversized, ' ');
    for ([_][]const u8{ newer_store, &oversized }) |original| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &path);
        try writeTestFile(&tmp.dir, registry_impl.store_file_name, original);
        var vault: CleanupTestVault = .{};
        var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
        try runtime.start(path[0..length], vault.port());
        defer {
            runtime.stop();
            runtime.deinit();
        }
        runtime.store.?.commit_fault = .write_failed;
        try std.testing.expect(!runtime.resetStore().accepted);
        try std.testing.expect(!runtime.store_healthy);
        try std.testing.expectEqual(@as(usize, 0), vault.call_count);
        // Read as bytes: one too large is set aside unread, and put back.
        const still = try tmp.dir.readFileAlloc(std.testing.io, registry_impl.store_file_name, std.testing.allocator, .limited(1024 * 1024));
        defer std.testing.allocator.free(still);
        try std.testing.expectEqualStrings(original, still);
        // The next attempt sets it aside and says its keys stay.
        runtime.store.?.commit_fault = .none;
        try std.testing.expect(runtime.resetStore().accepted);
        try std.testing.expectEqual(@as(usize, 0), vault.call_count);
        try std.testing.expectEqual(contract.ModelsError.credentials_retained, runtime.view().error_code);
    }
}

test "a preference that cannot be saved publishes no notice of its own" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path);
    try writeTestFile(&tmp.dir, registry_impl.store_file_name, "not-json");
    var vault: CleanupTestVault = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId());
    try runtime.start(path[0..length], vault.port());
    defer {
        runtime.stop();
        runtime.deinit();
    }
    try std.testing.expect(runtime.resetStore().accepted);
    try std.testing.expectEqual(contract.ModelsError.credentials_retained, runtime.view().error_code);
    const choice: contract.ModelRef = .{ .source_id = contract.metask_source_id, .model_id = "model-1" };
    runtime.store.?.commit_fault = .write_failed;
    try std.testing.expect(!runtime.rememberPreference(choice).accepted);
    try std.testing.expectEqual(contract.ModelsError.credentials_retained, runtime.view().error_code);
    runtime.store.?.commit_fault = .none;
    try std.testing.expect(runtime.rememberPreference(choice).accepted);
    try std.testing.expectEqual(contract.ModelsError.credentials_retained, runtime.view().error_code);
}
