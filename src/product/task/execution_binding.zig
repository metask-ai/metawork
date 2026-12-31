//! Process-local execution authority owned by one Task attachment.

const std = @import("std");
const models_contract = @import("metawork_product_models_contract");
pub const credential = @import("execution_credential.zig");

pub const OwnedTaskExecution = struct {
    model_declarations: models_contract.OwnedModelDeclarations = .{},
    allocator: std.mem.Allocator,
    provider_id: []u8,
    protocol: models_contract.Protocol,
    model: []u8,
    base_url: []u8,
    execution_generation: u64,
    /// The source this was installed from. For Metask that is the account of
    /// the moment and decides nothing later: any login renews it in place.
    source_generation: u64 = 0,
    /// Process-local proof that this attachment installed the committed intent.
    model_intent_revision: u64 = 0,
    /// The effort the Task kept for `model` when its last Run began. The Task
    /// may have another model and effort by now, while that Run goes on.
    reasoning_effort: models_contract.KeptReasoningEffort = .unset,
    secret: []u8,
    /// The Account generation `secret` was leased at, for Metask.
    credential_generation: u64 = 0,
    credential_source: ?*credential.Source = null,
    retired_credentials: std.ArrayList([]u8) = .empty,
    owned: bool = true,

    pub fn clone(
        allocator: std.mem.Allocator,
        source: models_contract.ConfigInput,
    ) std.mem.Allocator.Error!OwnedTaskExecution {
        std.debug.assert(source.api_key.len != 0);
        var result = try cloneTarget(allocator, source.target, source.execution_generation);
        errdefer result.deinit();
        result.secret = try allocator.dupe(u8, source.api_key);
        return result;
    }

    /// Delayed consumers freeze their target separately from the live reader.
    pub fn cloneTarget(
        allocator: std.mem.Allocator,
        target: models_contract.Target,
        execution_generation: u64,
    ) std.mem.Allocator.Error!OwnedTaskExecution {
        std.debug.assert(target.provider_id.len != 0);
        std.debug.assert(target.model.len != 0);
        std.debug.assert(target.base_url.len != 0);
        std.debug.assert(execution_generation != 0);
        const provider_id = try allocator.dupe(u8, target.provider_id);
        errdefer allocator.free(provider_id);
        const owned_model = try allocator.dupe(u8, target.model);
        errdefer allocator.free(owned_model);
        const owned_base_url = try allocator.dupe(u8, target.base_url);
        errdefer allocator.free(owned_base_url);
        return .{
            .model_declarations = try .copy(allocator, target.model_declarations),
            .allocator = allocator,
            .provider_id = provider_id,
            .protocol = target.protocol,
            .model = owned_model,
            .base_url = owned_base_url,
            .execution_generation = execution_generation,
            .secret = &.{},
        };
    }

    pub fn take(self: *OwnedTaskExecution) OwnedTaskExecution {
        std.debug.assert(self.owned);
        const result = self.*;
        self.owned = false;
        self.model_declarations = .{};
        self.provider_id = &.{};
        self.model = &.{};
        self.base_url = &.{};
        self.secret = &.{};
        self.credential_source = null;
        self.retired_credentials = .empty;
        self.execution_generation = 0;
        return result;
    }

    pub fn input(self: *const OwnedTaskExecution) models_contract.ConfigInput {
        std.debug.assert(self.owned);
        return .{
            .target = .{
                .model_declarations = self.model_declarations.entries,
                .provider_id = self.provider_id,
                .protocol = self.protocol,
                .model = self.model,
                .base_url = self.base_url,
            },
            .api_key = self.secret,
            .execution_generation = self.execution_generation,
        };
    }

    /// The secret as the projection knows it: empty for a Custom Provider
    /// placeholder, which requests still send.
    pub fn projectedSecret(self: *const OwnedTaskExecution) []const u8 {
        return self.projectedCredential(self.secret);
    }

    /// A credential read for this execution's source, as the projection
    /// knows it.
    pub fn projectedCredential(self: *const OwnedTaskExecution, value: []const u8) []const u8 {
        return models_contract.projectedCredential(self.provider_id, value);
    }

    pub fn modelRef(self: *const OwnedTaskExecution) ?models_contract.ModelRef {
        const source = models_contract.providerSourceId(self.provider_id) orelse return null;
        return .{ .source_id = source, .model_id = self.model };
    }

    pub fn isMetask(self: *const OwnedTaskExecution) bool {
        return std.mem.eql(u8, self.provider_id, models_contract.metask_source_id);
    }

    pub fn matchesIntentRevision(self: *const OwnedTaskExecution, revision: u64) bool {
        return self.model_intent_revision == revision;
    }

    /// Whether the Session as installed serves this target: the same route,
    /// and the same statement about the target model's own execution.
    pub fn servesTarget(self: *const OwnedTaskExecution, target: models_contract.TargetFacts) bool {
        return self.servesRoute(target) and self.declaresAsTarget(target);
    }

    /// The same route: protocol, source and endpoint. A Metask account and its
    /// token renew in place, so they are no part of it; a Custom Provider's
    /// credential is, through its source generation.
    pub fn servesRoute(self: *const OwnedTaskExecution, target: models_contract.TargetFacts) bool {
        const installed = self.modelRef() orelse return false;
        return self.owned and self.protocol == target.protocol and
            self.isMetask() == std.mem.eql(u8, target.source_id, models_contract.metask_source_id) and
            std.mem.eql(u8, installed.source_id, target.source_id) and
            std.mem.eql(u8, self.base_url, target.base_url) and
            (self.isMetask() or (self.source_generation != 0 and self.source_generation == target.source_generation));
    }

    /// Whether the installed statement about the target model's own image
    /// input and token limits is the target's. Other models' statements are
    /// no part of it.
    pub fn declaresAsTarget(self: *const OwnedTaskExecution, target: models_contract.TargetFacts) bool {
        const installed = models_contract.declaredFacts(self.model_declarations.entries, target.model_id);
        return installed.image_input == target.declared.image_input and
            installed.max_input_tokens == target.declared.max_input_tokens and
            installed.max_output_tokens == target.declared.max_output_tokens;
    }

    pub fn reader(self: *OwnedTaskExecution, io: std.Io) std.mem.Allocator.Error!*credential.Source {
        if (self.credential_source == null)
            self.credential_source = try credential.Source.create(self.allocator, io, self.secret);
        return self.credential_source.?.retain();
    }

    /// Reserves all allocation before the external Session mutation. The
    /// caller must either install or securely discard the returned bytes.
    pub fn prepareCredential(self: *OwnedTaskExecution, value: []const u8) std.mem.Allocator.Error![]u8 {
        try self.retired_credentials.ensureUnusedCapacity(self.allocator, 1);
        return self.allocator.dupe(u8, value);
    }

    pub fn installCredential(self: *OwnedTaskExecution, value: []u8, generation: u64) void {
        self.retired_credentials.appendAssumeCapacity(self.secret);
        self.secret = value;
        self.credential_generation = generation;
        if (self.credential_source) |source| source.replace(value);
    }

    /// A rejected restore retains only the metadata needed to close its
    /// Session owner. It cannot keep a credential for future execution.
    pub fn clearCredential(self: *OwnedTaskExecution) void {
        std.debug.assert(self.owned);
        std.crypto.secureZero(u8, self.secret);
        self.allocator.free(self.secret);
        self.secret = &.{};
        for (self.retired_credentials.items) |value| {
            std.crypto.secureZero(u8, value);
            self.allocator.free(value);
        }
        self.retired_credentials.deinit(self.allocator);
        self.retired_credentials = .empty;
        if (self.credential_source) |source| source.release();
        self.credential_source = null;
    }

    pub fn deinit(self: *OwnedTaskExecution) void {
        if (!self.owned) return;
        self.model_declarations.deinit();
        self.clearCredential();
        self.allocator.free(self.base_url);
        self.allocator.free(self.model);
        self.allocator.free(self.provider_id);
        self.owned = false;
        self.provider_id = &.{};
        self.model = &.{};
        self.base_url = &.{};
        self.secret = &.{};
        self.execution_generation = 0;
    }
};

test {
    _ = credential;
}
