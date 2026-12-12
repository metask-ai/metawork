//! The identity the 0.3.x release builds ran as: the development identity of
//! its time. These values are history; they never change. The only place in
//! product code that spells them (an architecture guard keeps it so); the
//! development identity of today derives its equal values and never spells
//! them.

pub const bundle_id = "com.metask.metawork.dev";

pub const account_credential_service = "com.metask.metawork.dev.account";
pub const models_credential_service = "com.metask.metawork.dev.account.custom-providers";
pub const mcp_credential_service = "com.metask.metawork.dev.mcp";

/// macOS kept the data root in `Application Support/MetaWork Dev`. Windows
/// kept it where the release identity keeps it, so it never moves.
pub const macos_data_directory_name = "MetaWork Dev";
