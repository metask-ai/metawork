//! Models-owned, application-bundled official Provider recipes.
//!
//! These values are not user-editable and never contain credentials. A recipe
//! chooses the one MetaWork-supported protocol route for a vendor; it is not a
//! list of every protocol the vendor advertises.

const contract = @import("metawork_product_models_contract");

pub const Definition = struct {
    id: contract.BuiltinProviderId,
    display_name: []const u8,
    protocol: contract.Protocol,
    default_base_url: []const u8,
    api_key_url: []const u8,
    documentation_url: []const u8,
    model_ids: []const []const u8,

    pub fn spec(self: Definition, normalized_endpoint: []const u8) contract.CustomProviderSpec {
        return .{
            .builtin_provider_id = self.id,
            .display_name = self.display_name,
            .protocol = self.protocol,
            .normalized_base_url = normalized_endpoint,
        };
    }

    pub fn view(self: Definition) contract.BuiltinProviderPresetView {
        return .{
            .id = self.id,
            .display_name = self.display_name,
            .protocol = self.protocol,
            .default_base_url = self.default_base_url,
            .api_key_url = self.api_key_url,
            .documentation_url = self.documentation_url,
            .model_ids = self.model_ids,
        };
    }
};

// Order by display name, using pinyin for Chinese names.
pub const definitions = [_]Definition{
    .{
        .id = .deepseek,
        .display_name = "DeepSeek",
        .protocol = .openai_chat_completions,
        .default_base_url = "https://api.deepseek.com",
        .api_key_url = "https://platform.deepseek.com/api_keys",
        .documentation_url = "https://api-docs.deepseek.com/",
        .model_ids = &.{ "deepseek-flash", "deepseek-v4-pro" },
    },
    .{
        .id = .kimi,
        .display_name = "Kimi",
        .protocol = .openai_chat_completions,
        .default_base_url = "https://api.moonshot.cn/v1",
        .api_key_url = "https://platform.kimi.com/console/api-keys",
        .documentation_url = "https://platform.kimi.com/docs/api/overview",
        .model_ids = &.{ "kimi-k3.1-pro", "kimi-k3.1-pro-highspeed", "kimi-k3" },
    },
    .{
        .id = .minimax,
        .display_name = "MiniMax",
        .protocol = .anthropic_messages,
        .default_base_url = "https://api.minimax.cn/anthropic",
        .api_key_url = "https://platform.minimax.cn/console/keys",
        .documentation_url = "https://platform.minimax.cn/docs/api-reference/api-overview",
        .model_ids = &.{
            "MiniMax-M4",
            "MiniMax-M4-Highspeed",
            "MiniMax-Internal-Model",
            "MiniMax-M3.1-Flash",
            "MiniMax-M3",
        },
    },
    .{
        .id = .hunyuan,
        .display_name = "腾讯混元",
        .protocol = .openai_chat_completions,
        .default_base_url = "https://tokenhub.tencentmaas.com/v1",
        .api_key_url = "https://console.cloud.tencent.com/tokenhub/apikey",
        .documentation_url = "https://cloud.tencent.com/document/product/1823/132252",
        .model_ids = &.{ "hy4", "hy4-flash", "hy3" },
    },
    .{
        .id = .glm,
        .display_name = "智谱 GLM",
        .protocol = .openai_chat_completions,
        .default_base_url = "https://open.bigmodel.cn/api/paas/v4",
        .api_key_url = "https://bigmodel.cn/usercenter/proj-mgmt/apikeys",
        .documentation_url = "https://docs.bigmodel.cn/cn/api/introduction",
        .model_ids = &.{
            "glm-5.4",
            "glm-5.3",
            "glm-5.3-flash",
            "glm-5.3-flashx",
            "glm-5.3-flashx-legal",
            "glm-5.2",
            "glm-5.1",
        },
    },
};

pub fn find(id: contract.BuiltinProviderId) *const Definition {
    for (&definitions) |*definition|
        if (definition.id == id) return definition;
    unreachable;
}

pub fn views() []const contract.BuiltinProviderPresetView {
    const Static = struct {
        const value = build: {
            var result: [definitions.len]contract.BuiltinProviderPresetView = undefined;
            for (definitions, 0..) |definition, index| result[index] = definition.view();
            break :build result;
        };
    };
    return &Static.value;
}

test "official Provider recipes use explicit execution routes" {
    const std = @import("std");

    try std.testing.expectEqual(@typeInfo(contract.BuiltinProviderId).@"enum".fields.len, definitions.len);
    for (definitions) |definition| {
        try std.testing.expect(definition.display_name.len != 0);
        try std.testing.expect(contract.validProviderBaseUrl(definition.default_base_url));
        try std.testing.expect(definition.api_key_url.len != 0);
        try std.testing.expect(definition.documentation_url.len != 0);
        const endpoint = try contract.completionEndpointFromBaseUrlAlloc(
            std.testing.allocator,
            definition.protocol,
            definition.default_base_url,
        );
        defer std.testing.allocator.free(endpoint);
        const spec = definition.spec(endpoint);
        try std.testing.expectEqual(definition.id, spec.builtin_provider_id.?);
        try std.testing.expect(contract.validCustomProviderEndpoint(
            definition.protocol,
            endpoint,
        ));
    }
}
