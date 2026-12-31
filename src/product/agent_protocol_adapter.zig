//! Product-owned anti-corruption adapter for the Agent execution boundary.
//!
//! Product Protocol is an admitted product capability; Agent Protocol is an
//! executable codec capability. Keep both enums independently owned and map
//! the admitted subset here exactly once.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const models_contract = @import("metawork_product_models_contract");

pub fn toAgent(protocol: models_contract.Protocol) agent.Protocol {
    return switch (protocol) {
        .openai_responses => .openai_responses,
        .openai_chat_completions => .openai_chat_completions,
        .anthropic_messages => .anthropic_messages,
        .gemini_native => .gemini_native,
    };
}

pub fn toAgentEffort(effort: models_contract.ReasoningEffort) agent.CompletionEffort {
    return switch (effort) {
        .minimal => .minimal,
        .low => .low,
        .medium => .medium,
        .high => .high,
        .xhigh => .xhigh,
        .max => .max,
    };
}

test "every admitted Product protocol maps to an explicit Agent codec" {
    try std.testing.expectEqual(
        agent.Protocol.openai_responses,
        toAgent(.openai_responses),
    );
    try std.testing.expectEqual(
        agent.Protocol.openai_chat_completions,
        toAgent(.openai_chat_completions),
    );
    try std.testing.expectEqual(
        agent.Protocol.anthropic_messages,
        toAgent(.anthropic_messages),
    );
    try std.testing.expectEqual(
        agent.Protocol.gemini_native,
        toAgent(.gemini_native),
    );
}

test "every Product effort maps to the Agent's of the same rank" {
    try std.testing.expectEqual(std.enums.values(models_contract.ReasoningEffort).len, std.enums.values(agent.CompletionEffort).len);
    for (std.enums.values(models_contract.ReasoningEffort), std.enums.values(agent.CompletionEffort)) |effort, expected|
        try std.testing.expectEqual(expected, toAgentEffort(effort));
}
