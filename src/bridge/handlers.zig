//! Strict payload records and parsing shared by Bridge handlers.

const std = @import("std");
const models_contract = @import("metawork_product_models_contract");
const product_control = @import("metawork_product_control");
const max_skill_argument_values: usize = 64;

pub const PermissionChoice = enum {
    allow_once,
    allow_session,
    deny_once,
    deny_session,
};

pub const RendererBridgeConnect = struct {
    contractId: []const u8,
    contractRevision: u32,
};
pub const EventDisconnect = struct { generation: []const u8 };
pub const ModelsSetReasoningEffort = struct {
    modelRef: struct {
        sourceId: []const u8,
        modelId: []const u8,
    },
    reasoningEffort: models_contract.ReasoningEffort,
};

pub const WireText = struct {
    value: []const u8,
    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
        if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
        return .{ .value = try std.json.innerParse([]const u8, allocator, source, options) };
    }
};
pub const WireId = struct {
    value: u64,
    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
        const text = try WireText.jsonParse(allocator, source, options);
        return .{ .value = parseWireId(text.value) catch return error.InvalidNumber };
    }
};
const JsonRunLimit = struct {
    value: u8,
    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
        if (try source.peekNextTokenType() != .number) return error.UnexpectedToken;
        const token = try source.nextAllocMax(allocator, .alloc_always, options.max_value_len.?);
        const text = switch (token) {
            .number, .allocated_number => |value| value,
            else => return error.UnexpectedToken,
        };
        for (text) |byte| if (byte < '0' or byte > '9') return error.UnexpectedToken;
        return .{ .value = try std.fmt.parseInt(u8, text, 10) };
    }
};
const JsonU32 = struct {
    value: u32,
    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
        if (try source.peekNextTokenType() != .number) return error.UnexpectedToken;
        const token = try source.nextAllocMax(allocator, .alloc_always, options.max_value_len.?);
        const text = switch (token) {
            .number, .allocated_number => |value| value,
            else => return error.UnexpectedToken,
        };
        for (text) |byte| if (byte < '0' or byte > '9') return error.UnexpectedToken;
        return .{ .value = try std.fmt.parseInt(u32, text, 10) };
    }
};
const JsonManagement = struct {
    value: @FieldType(product_control.ViewRequest, "management"),
    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
        if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
        return .{ .value = try std.json.innerParse(@FieldType(@This(), "value"), allocator, source, options) };
    }
};
pub const ProductSnapshotContinue = struct { preparingSnapshotId: WireId };
pub const ProductSnapshotChunk = struct { snapshotId: WireId, offset: WireId };
pub const ViewVersions = struct {
    context: WireId,
    workspaces: WireId,
    taskIndex: WireId,
    taskPage: WireId,
    historyPage: WireId,
    management: WireId,
    searchIndex: WireId,
};
pub const ProductViewRequest = struct {
    taskId: ?WireId,
    beforeRunId: ?WireId,
    runLimit: JsonRunLimit,
    management: JsonManagement,
    search: bool,
    searchQuery: WireText,
    searchCursor: ?struct { revision: WireId, securityEpoch: WireId, task: WireId, run: WireId, part: WireId, offset: WireId },
    receipts: []const struct { taskId: WireId, operationId: WireText },
    known: struct { securityEpoch: WireId, versions: ViewVersions },

    pub fn product(self: ProductViewRequest, storage: []product_control.ViewReceiptQuery) !product_control.ViewRequest {
        if (self.receipts.len > 64 or self.receipts.len > storage.len) return error.InvalidViewRequest;
        for (self.receipts, storage[0..self.receipts.len]) |query, *target| target.* = .{ .task_id = query.taskId.value, .operation_id = query.operationId.value };
        var request: product_control.ViewRequest = .{
            .task_id = if (self.taskId) |id| id.value else null,
            .before_run_id = if (self.beforeRunId) |id| id.value else null,
            .run_limit = self.runLimit.value,
            .management = self.management.value,
            .search = self.search,
            .search_query = self.searchQuery.value,
            .search_cursor = if (self.searchCursor) |cursor| .{ .revision = cursor.revision.value, .security_epoch = cursor.securityEpoch.value, .task = std.math.cast(usize, cursor.task.value) orelse return error.InvalidViewRequest, .run = std.math.cast(usize, cursor.run.value) orelse return error.InvalidViewRequest, .part = std.math.cast(usize, cursor.part.value) orelse return error.InvalidViewRequest, .offset = std.math.cast(usize, cursor.offset.value) orelse return error.InvalidViewRequest } else null,
            .receipts = storage[0..self.receipts.len],
        };
        request.known_epoch = self.known.securityEpoch.value;
        inline for (std.meta.fields(ViewVersions)) |field| @field(request.known_versions, field.name) = @field(self.known.versions, field.name).value;
        try request.validate();
        return request;
    }
};
pub const FileActionRequest = struct {
    generation: WireId,
    operationId: WireId,
    target: FileTarget,
    action: struct {
        value: product_control.FileAction,
        pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
            const name = try WireText.jsonParse(allocator, source, options);
            return .{ .value = std.meta.stringToEnum(product_control.FileAction, name.value) orelse return error.UnexpectedToken };
        }
    },
};
pub const OutputRegisterRequest = struct {
    generation: WireId,
    operationId: WireId,
    taskId: WireId,
    runId: WireId,
    changeId: WireText,
};
pub const FileActionCancel = struct { generation: WireId, operationId: WireId };
pub fn parseOutputId(value: []const u8) ![16]u8 {
    if (value.len != 32) return error.InvalidBridgeId;
    for (value) |byte| if (!(byte >= '0' and byte <= '9') and !(byte >= 'a' and byte <= 'f')) return error.InvalidBridgeId;
    var id: [16]u8 = undefined;
    _ = std.fmt.hexToBytes(&id, value) catch return error.InvalidBridgeId;
    if (std.mem.allEqual(u8, &id, 0)) return error.InvalidBridgeId;
    return id;
}

pub const Empty = struct {};
pub const McpApplyConfiguration = struct { serverId: ?[]const u8 = null };
pub const WindowChromeRefresh = struct { generation: []const u8 };
pub const WindowChromeControl = struct {
    generation: []const u8,
    action: []const u8,
};
pub const WindowChromeDisconnect = struct { generation: []const u8 };
pub const ExternalLinkOpen = struct { url: []const u8 };
pub const WebPageBounds = struct { x: f64, y: f64, width: f64, height: f64, scale: f64 };
pub const WebPageOpen = struct { generation: []const u8, pageId: []const u8, url: []const u8, bounds: WebPageBounds };
pub const WebPageOpenFile = struct { generation: WireId, operationId: WireId, pageId: WireId, target: FileTarget, bounds: WebPageBounds };
pub const WebPagePlace = struct { generation: []const u8, pageId: []const u8, bounds: ?WebPageBounds };
pub const WebPageAct = struct { generation: []const u8, pageId: []const u8, action: []const u8 };
pub const WebPageClose = struct { generation: []const u8, pageId: []const u8 };

pub const ModelCapabilities = struct {
    textInput: ?bool = null,
    audioInput: ?bool = null,
    videoInput: ?bool = null,
    output: @FieldType(models_contract.ModelCapabilities, "output") = .{},
    imageInput: ?bool = null,
    pdfInput: ?bool = null,
    batch: ?bool = null,
    citations: ?bool = null,
    codeExecution: ?bool = null,
    structuredOutputs: ?bool = null,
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
    contextManagement: struct {
        supported: ?bool = null,
        clearThinking20251015: ?bool = null,
        clearToolUses20250919: ?bool = null,
        compact20260112: ?bool = null,
    } = .{},
};
pub const ModelMetadata = struct {
    maxInputTokens: ?[]const u8 = null,
    maxOutputTokens: ?[]const u8 = null,
    capabilities: ModelCapabilities = .{},
};
pub const CustomModel = struct {
    id: []const u8,
    displayName: []const u8 = "",
    metadata: ModelMetadata = .{},
};
pub const ModelRef = struct {
    sourceId: []const u8,
    modelId: []const u8,
};
pub const CustomProviderCreate = struct {
    displayName: []const u8,
    protocol: []const u8,
    normalizedBaseUrl: []const u8,
    apiKey: []const u8,
    model: ?CustomModel = null,
};
pub const BuiltinProviderCreate = struct {
    providerId: []const u8,
    baseUrl: []const u8,
    apiKey: []const u8,
    model: ?CustomModel = null,
};
pub const BuiltinProviderBaseUrlUpdate = struct {
    providerId: []const u8,
    expectedProviderRevision: []const u8,
    baseUrl: []const u8,
};
pub const CustomProviderUpdate = struct {
    providerId: []const u8,
    expectedProviderRevision: []const u8,
    displayName: []const u8,
    protocol: []const u8,
    normalizedBaseUrl: []const u8,
};
pub const CustomProviderSelection = struct {
    providerId: []const u8,
    expectedProviderRevision: []const u8,
};
pub const CustomProviderCredentialReplace = struct {
    providerId: []const u8,
    expectedProviderRevision: []const u8,
    apiKey: []const u8,
};
pub const CustomModelTest = struct {
    model: ModelRef,
    expectedProviderRevision: []const u8,
    expectedSourceGeneration: []const u8,
    expectedCatalogGeneration: []const u8,
};
pub const CustomModelAdd = struct {
    providerId: []const u8,
    expectedProviderRevision: []const u8,
    expectedCatalogGeneration: []const u8,
    model: CustomModel,
};
pub const CustomModelReplace = struct {
    selection: ModelRef,
    expectedProviderRevision: []const u8,
    expectedCatalogGeneration: []const u8,
    replacement: CustomModel,
};
pub const CustomModelRemove = struct {
    selection: ModelRef,
    expectedProviderRevision: []const u8,
    expectedCatalogGeneration: []const u8,
};
pub const WorkspaceIdentity = struct {
    workspaceId: []const u8,
    expectedWorkspaceEpoch: []const u8,
};
pub const WorkspaceProjectPin = struct {
    workspaceId: []const u8,
    expectedWorkspaceEpoch: []const u8,
    pinned: bool,
};
pub const AutomaticWorkspaceRootMutation = struct {
    expectedGeneration: []const u8,
};
pub const GlobalInstructionsRead = struct {};

pub const InboxBinding = struct {
    binding: []const u8,
};

/// The user saw the conversation `peerId` through the message `upToId`.
pub const InboxMarkRead = struct {
    binding: []const u8,
    peerId: []const u8,
    upToId: []const u8,
};

/// `page` is `latest`, `before` with `anchorId`, or `changes` with
/// `sinceRevision`; the other one of the two is null.
pub const InboxConversationRead = struct {
    generation: []const u8,
    binding: []const u8,
    requestId: []const u8,
    peerId: []const u8,
    page: []const u8,
    anchorId: ?[]const u8,
    sinceRevision: ?[]const u8,
};

pub const InboxTaskRead = struct {
    generation: []const u8,
    binding: []const u8,
    requestId: []const u8,
    taskId: []const u8,
};

/// One message to a conversation the Renderer can name: one in the list, a
/// member of the directory, or `me`; the Host decides the address.
/// `requestKey` is the request identity MetaTeam deduplicates by, sent again
/// only by the user's retry.
pub const InboxSend = struct {
    generation: []const u8,
    binding: []const u8,
    requestId: []const u8,
    peerId: []const u8,
    text: []const u8,
    requestKey: []const u8,
};

/// One feedback report. `diagnostics` carries closed identifiers and
/// numbers only; `transcriptBytes` names the session staged under `key`.
/// Without `generation` it comes from the startup window before any
/// App connection, and then carries no session. `automatic` marks a
/// report MetaWork sends on its own; `taskId` and `runId` name what the user
/// reported from.
pub const FeedbackSubmit = struct {
    generation: ?[]const u8 = null,
    requestId: []const u8,
    delivery: []const u8,
    kind: []const u8,
    description: []const u8,
    key: []const u8,
    model: ?[]const u8 = null,
    diagnostics: ?FeedbackDiagnostics = null,
    transcriptBytes: ?[]const u8 = null,
    automatic: bool = false,
    taskId: ?[]const u8 = null,
    runId: ?[]const u8 = null,
};

/// Transition T4: `describe`, `request` or `dismiss`.
pub const LegacyCredentials = struct { action: []const u8 };

/// A change to the settings the user decides; absent fields are unchanged.
pub const SettingsChange = struct {
    displayLanguage: ?[]const u8 = null,
    automaticErrorReports: ?bool = null,
    modelSetupIntroduced: ?bool = null,
    shareNewTasks: ?bool = null,
};

/// The damaged configurations whose notice the user saw, by name.
pub const ConfigRecoveryAcknowledge = struct { configs: []const []const u8 };

/// Which draft: exactly one id, the one its kind names.
pub const DraftSlot = struct {
    kind: []const u8,
    taskId: ?[]const u8 = null,
    project: ?[]const u8 = null,
    operationId: ?[]const u8 = null,
};

pub const DraftRead = struct {
    generation: []const u8,
    requestId: []const u8,
    slot: DraftSlot,
};

/// `value` null removes the draft; its shape follows the slot's kind.
pub const DraftWrite = struct {
    generation: []const u8,
    requestId: []const u8,
    slot: DraftSlot,
    value: std.json.Value,
};

/// Transition: handoffs an older release kept in the WebView.
pub const DraftImport = struct {
    generation: []const u8,
    requestId: []const u8,
    items: []const struct {
        operationId: []const u8,
        record: std.json.Value,
        content: std.json.Value,
    },
};

/// One part of a report's transcript, appended where the staged bytes end.
pub const FeedbackStage = struct {
    generation: []const u8,
    key: []const u8,
    offset: []const u8,
    text: []const u8,
};

pub const FeedbackDiagnostics = struct {
    source: []const u8,
    category: ?[]const u8 = null,
    code: ?[]const u8 = null,
    httpStatus: ?u16 = null,
    requestId: ?[]const u8 = null,
    attempts: ?[]const u8 = null,
};

pub const InboxPeopleRead = struct {
    generation: []const u8,
    binding: []const u8,
    requestId: []const u8,
};

/// The account the user saw when they chose to start.
pub const KnowledgeStart = struct {
    accountId: WireText,
};

/// Every read names the account whose page asks.
pub const KnowledgeSpacesList = struct {
    generation: WireId,
    requestId: WireId,
    accountId: WireText,
    /// Asks the service past its own short memory of the last answer.
    fresh: bool,
};

pub const KnowledgeMeasuresRead = struct {
    generation: WireId,
    requestId: WireId,
    accountId: WireText,
};

pub const KnowledgeFilesList = struct {
    generation: WireId,
    requestId: WireId,
    accountId: WireText,
    spaceId: WireText,
};

pub const KnowledgeFileRead = struct {
    generation: WireId,
    requestId: WireId,
    accountId: WireText,
    spaceId: WireText,
    /// As the list named the file.
    name: WireText,
};

pub const KnowledgeCreate = struct {
    generation: WireId,
    requestId: WireId,
    accountId: WireText,
    name: WireText,
    description: WireText,
};

pub const KnowledgeEdit = struct {
    generation: WireId,
    requestId: WireId,
    accountId: WireText,
    spaceId: WireText,
    name: WireText,
    description: WireText,
};

pub const KnowledgeRemove = struct {
    generation: WireId,
    requestId: WireId,
    accountId: WireText,
    spaceId: WireText,
    /// The one the user was shown; null asks for it, or leaves a shared space.
    confirmation: ?WireId,
};

pub const KnowledgeMaterialRemove = struct {
    generation: WireId,
    requestId: WireId,
    accountId: WireText,
    spaceId: WireText,
    /// A file as the list named it, or a folder of such names.
    path: WireText,
    folder: bool,
};

pub const KnowledgeMaterialsPick = struct {
    generation: WireId,
    requestId: WireId,
    accountId: WireText,
    folder: bool,
    /// Paths the user dropped; without any, the system's dialog asks.
    dropped: []const WireText,
    /// Adds to what was picked before.
    more: bool,
};

pub const KnowledgeUploadBegin = struct {
    generation: WireId,
    requestId: WireId,
    accountId: WireText,
    spaceId: WireText,
    /// As they were numbered when they were picked.
    picks: []const WireId,
    links: []const WireText,
};

/// The latest upload, to read or to stop.
pub const KnowledgeUpload = struct {
    generation: WireId,
    requestId: WireId,
    accountId: WireText,
};

/// Either read of the model menu.
pub const ModelsMenuRead = struct {
    generation: []const u8,
    requestId: []const u8,
};

pub const InboxFileOpen = struct {
    generation: []const u8,
    binding: []const u8,
    requestId: []const u8,
    fileId: []const u8,
};
/// `text` is the whole file the editor wants saved; the payload limit makes
/// room for its JSON escaping, and the Host checks the decoded bytes.
pub const GlobalInstructionsSave = struct {
    expectedRevision: []const u8,
    text: []const u8,
};
/// 32 KiB of text, each byte escaped at worst as `\u00XX`, plus the revision.
pub const max_global_instructions_save_payload_bytes: usize = 256 * 1024;
pub const MemoryRead = struct {};
pub const MemorySetEnabled = struct {
    enabled: bool,
};
pub const SkillImportTarget = struct {
    kind: []const u8,
    workspaceId: ?[]const u8,
    expectedWorkspaceEpoch: ?[]const u8,
    installId: ?[]const u8,
};
pub const SkillImportChoice = struct { kind: []const u8, target: SkillImportTarget };
pub const SkillPrepareImport = struct { previewId: []const u8, preparationRevision: []const u8, target: ?SkillImportTarget };
pub const SkillSetEnabled = struct {
    scope: []const u8,
    workspaceId: ?[]const u8,
    expectedWorkspaceEpoch: ?[]const u8,
    skillPolicyKey: []const u8,
    state: []const u8,
    expectedCatalogRevision: []const u8,
    expectedSelectionRevision: []const u8,
};
pub const SkillInstall = struct {
    previewId: []const u8,
    preparationRevision: []const u8,
    confirmation: []const u8,
};
pub const SkillReimport = SkillInstall;
pub const SkillIdentity = struct { installId: []const u8 };
pub const ExternalSkillUninstall = struct {
    skillId: []const u8,
    expectedCatalogRevision: []const u8,
};
pub const McpCreateStdioServer = struct {
    expectedDesiredGeneration: []const u8,
    displayName: []const u8,
    negotiation: []const u8,
    timeoutMs: u32,
    command: []const u8,
    arguments: []const []const u8,
    cwd: ?[]const u8,
    environmentNames: []const []const u8,
};
pub const McpOauthRegistration = struct {
    kind: []const u8,
    clientId: ?[]const u8 = null,
    tokenEndpointAuthMethod: ?[]const u8 = null,
};
pub const McpCreateHttpServer = struct {
    expectedDesiredGeneration: []const u8,
    displayName: []const u8,
    negotiation: []const u8,
    timeoutMs: u32,
    endpoint: []const u8,
    sensitiveEndpoint: bool = false,
    authMode: []const u8,
    headerNames: []const []const u8,
    registration: ?McpOauthRegistration = null,
};
pub const McpHttpDraft = struct {
    expectedDesiredGeneration: []const u8,
    displayName: []const u8,
    endpoint: []const u8,
};
pub const McpHttpDraftCreate = struct {
    expectedDesiredGeneration: []const u8,
    displayName: []const u8,
    endpoint: []const u8,
    headers: []const @import("metawork_product_mcp").contract.HttpDraftHeader,
};
pub const McpUpdateStdioConnection = struct {
    expectedDesiredGeneration: []const u8,
    serverId: []const u8,
    displayName: []const u8,
    negotiation: []const u8,
    timeoutMs: u32,
    command: []const u8,
    arguments: []const []const u8,
    cwd: ?[]const u8,
    environmentNames: []const []const u8,
};
pub const McpUpdateHttpConnection = struct {
    expectedDesiredGeneration: []const u8,
    serverId: []const u8,
    displayName: []const u8,
    negotiation: []const u8,
    timeoutMs: u32,
    endpoint: []const u8,
    sensitiveEndpoint: bool = false,
    authMode: []const u8,
    headerNames: []const []const u8,
    registration: ?McpOauthRegistration = null,
};
pub const McpServerRename = struct {
    expectedDesiredGeneration: []const u8,
    serverId: []const u8,
    displayName: []const u8,
};
pub const McpServerEnable = struct {
    expectedDesiredGeneration: []const u8,
    serverId: []const u8,
    enabled: bool,
};
pub const McpAllowedTools = struct {
    expectedDesiredGeneration: []const u8,
    serverId: []const u8,
    toolNames: []const []const u8,
};
pub const McpInstallationIdentity = struct { serverId: []const u8, installationRevision: []const u8 };
/// The user's answer on a Task's Office card. `revision` is the component
/// revision the card showed; `text` comes only with `continue`.
pub const OfficeAnswerRequest = struct { taskId: []const u8, runId: []const u8, revision: u32, action: []const u8, text: ?[]const u8 };
pub const McpServerIdentity = struct {
    expectedDesiredGeneration: []const u8,
    serverId: []const u8,
};
pub const McpSecretSlot = struct {
    kind: []const u8,
    name: ?[]const u8 = null,
};
pub const McpCaptureSecret = struct {
    expectedDesiredGeneration: []const u8,
    serverId: []const u8,
    slot: McpSecretSlot,
    secret: []const u8,
};

test "MCP credential payload requires a value and rejects unrelated fields" {
    var payload = try parsePayload(McpCaptureSecret,
        \\{"expectedDesiredGeneration":"7","serverId":"server-1","slot":{"kind":"oauth_client_secret"},"secret":"fixture-client-secret"}
    );
    defer payload.deinit();
    try std.testing.expectEqualStrings("fixture-client-secret", payload.value.secret);
    try std.testing.expectError(error.InvalidBridgePayload, parsePayload(McpCaptureSecret,
        \\{"expectedDesiredGeneration":"7","serverId":"server-1","slot":{"kind":"oauth_client_secret"}}
    ));
    try std.testing.expectError(error.InvalidBridgePayload, parsePayload(McpCaptureSecret,
        \\{"expectedDesiredGeneration":"7","serverId":"server-1","slot":{"kind":"oauth_client_secret"},"secret":"fixture","accessToken":"not-allowed"}
    ));
}
pub const McpCancelAuthorization = struct {
    operationId: []const u8,
};
pub const TaskWorkspaceIntent = struct {
    kind: []const u8,
    workspaceId: ?[]const u8 = null,
    expectedWorkspaceEpoch: ?[]const u8 = null,
    ensureProjectEntry: bool = false,
};
pub const NewTaskModelSelection = struct {
    targetModelRef: struct {
        sourceId: []const u8,
        modelId: []const u8,
    },
    expectedSourceGeneration: []const u8,
    expectedCatalogGeneration: []const u8,
};
pub const HandoffReference = struct {
    binding: WireId,
    account: WireText,
    referenced: WireText,
    canonical: WireText,

    pub fn source(self: HandoffReference) product_control.HandoffSource {
        return .{ .binding = self.binding.value, .account = self.account.value, .referenced = self.referenced.value, .canonical = self.canonical.value };
    }
};

pub const TaskCreate = struct {
    handoff: ?struct { source: HandoffReference, operationId: WireText, storeId: WireText } = null,
    projectId: ?[]const u8,
    workspace: TaskWorkspaceIntent,
    modelSelection: NewTaskModelSelection,
    expectedSkillCatalogRevision: ?[]const u8,
    expectedSkillSelectionRevision: ?[]const u8,
    approvalMode: []const u8,
};
pub const TaskRun = struct {
    taskId: []const u8,
    expectedBindingEpoch: []const u8,
    input: std.json.Value,
};
/// Every queued message stays in the record as stopped; none goes back to a
/// draft (#701).
// The commands #701 added take their identities and text as JSON strings
// only: std.json would otherwise read an array of numbers as the bytes.
pub const TaskStop = struct { taskId: WireText };

pub fn parseTaskStop(payload: []const u8) !std.json.Parsed(TaskStop) {
    return parsePayloadWithLimit(TaskStop, payload, 1024);
}

/// The user goes on with a goal that stopped, or ends it.
pub const TaskGoalControl = struct { taskId: WireText, action: enum { @"resume", end } };

pub fn parseTaskGoalControl(payload: []const u8) !std.json.Parsed(TaskGoalControl) {
    return parsePayloadWithLimit(TaskGoalControl, payload, 1024);
}

/// Retry or continue an ended turn (#701). `action` names what was offered.
/// `text` is the message a continue shows, in the interface's language; a
/// retry says nothing, so it is null.
pub const TaskRecover = struct { operationId: WireText, taskId: WireText, sourceRunId: WireText, action: WireText, text: ?WireText };
pub const max_recover_text_bytes = 1024;

pub fn parseTaskRecover(payload: []const u8) !std.json.Parsed(TaskRecover) {
    var parsed = try parsePayloadWithLimit(TaskRecover, payload, 4 * 1024);
    errdefer parsed.deinit();
    try validateInputOperationId(parsed.value.operationId.value);
    const action = parsed.value.action.value;
    if (std.mem.eql(u8, action, "retry")) return if (parsed.value.text == null) parsed else error.InvalidBridgePayload;
    if (!std.mem.eql(u8, action, "continue")) return error.InvalidBridgePayload;
    const text = (parsed.value.text orelse return error.InvalidBridgePayload).value;
    if (text.len == 0 or text.len > max_recover_text_bytes or !std.unicode.utf8ValidateSlice(text) or
        std.mem.trim(u8, text, " \t\r\n").len == 0) return error.InvalidBridgePayload;
    return parsed;
}
/// What the user chose for this message while a Run is running: wait for
/// the next Run, or be inserted into the Run in flight.
pub const InputDelivery = enum { next_run, current_run };
pub const TaskSendInput = struct { operationId: []const u8, taskId: []const u8, input: std.json.Value, delivery: InputDelivery };
/// A queued message, by identity only: insert it, or take it back.
pub const TaskQueuedInput = struct { taskId: []const u8, operationId: []const u8 };
/// A queued message to go next in place of `runId`, the Run the user saw.
pub const TaskInterruptInput = struct { taskId: []const u8, runId: []const u8, operationId: []const u8 };
/// A stopped or queued message `stopInput` names (#701).
pub const TaskInputRef = struct { taskId: WireText, operationId: WireText };
/// A stopped message `deleteInput` names (#701). `returnedToDraft` is true
/// only when the Renderer already restored a missing-reference message to the
/// draft and wants the Host to keep its returned notice.
pub const TaskDeleteInput = struct {
    taskId: WireText,
    operationId: WireText,
    returnedToDraft: bool = false,
};
pub const TaskTurnStartAnswer = struct { taskId: []const u8, operationId: []const u8, revision: []const u8, answer: []const u8 };
pub const TaskRetryInput = struct { operationId: []const u8, originalOperationId: []const u8, taskId: []const u8 };
/// `runId` is the Run whose own input is being replaced. Product reads the
/// Conversation position it recorded for that Run; the Renderer never sends
/// a position of its own.
pub const TaskEditInput = struct { operationId: []const u8, taskId: []const u8, runId: []const u8, input: std.json.Value };
pub const TaskDiscardInputRetry = struct { originalOperationId: []const u8, taskId: []const u8 };
pub fn validateInputOperationId(value: []const u8) !void {
    if (value.len == 0 or value.len > 64) return error.InvalidBridgePayload;
    for (value) |byte| if (byte < 0x21 or byte > 0x7e) return error.InvalidBridgePayload;
}

pub const TaskApprovalMode = struct {
    taskId: []const u8,
    targetMode: product_control.ApprovalMode,
    expectedBindingEpoch: []const u8,
    expectedApprovalRevision: []const u8,
};
pub const TaskModelSelection = struct {
    taskId: []const u8,
    expectedSelectionRevision: []const u8,
    targetModelRef: struct {
        sourceId: []const u8,
        modelId: []const u8,
    },
    expectedSourceGeneration: []const u8,
    expectedCatalogGeneration: []const u8,
};
/// The effort chosen in a Task for `modelRef`, the model of its next Run.
pub const TaskReasoningEffort = struct {
    taskId: WireId,
    modelRef: struct {
        sourceId: WireText,
        modelId: WireText,
    },
    reasoningEffort: models_contract.ReasoningEffort,
};
pub const TaskRestore = struct {
    taskId: []const u8,
    expectedBindingEpoch: []const u8,
};
pub const TaskCompact = struct {
    taskId: []const u8,
    expectedBindingEpoch: []const u8,
};
pub const TaskCompactIdentity = struct {
    taskId: []const u8,
    operationId: []const u8,
};
pub const TaskRunInput = union(enum) {
    text: []const u8,
    skill: struct {
        skill_id: []const u8,
        catalog_revision: []const u8,
        selection_revision: u64,
        argument_values: []const []const u8,
    },
    multimodal: struct {
        text: []const u8,
        attachment_tokens: []const []const u8,
        /// The Skill the user selected for this message (#201).
        skill: ?TaskRunSkillSelection,
    },
};
/// An exact Skill selection without arguments: the message text is the user's.
pub const TaskRunSkillSelection = struct {
    skill_id: []const u8,
    catalog_revision: []const u8,
    selection_revision: u64,
};
pub const ParsedTaskRunInput = struct {
    value: TaskRunInput,
    /// What the message quotes, whatever its kind.
    quotes: []const product_control.quote.Quote = &.{},
    owned_argument_values: ?[][]const u8 = null,
    owned_attachment_tokens: ?[][]const u8 = null,

    pub fn deinit(self: *ParsedTaskRunInput) void {
        std.heap.c_allocator.free(self.quotes);
        if (self.owned_argument_values) |values|
            std.heap.c_allocator.free(values);
        if (self.owned_attachment_tokens) |values|
            std.heap.c_allocator.free(values);
        self.* = undefined;
    }
};
pub const TaskCatalogRefresh = struct {
    taskId: []const u8,
    expectedBindingEpoch: []const u8,
};
/// AgentCore looks at this many at once.
pub const max_shared_rows = 200;
pub const SharedAttention = struct { taskId: ?[]const u8, rows: []const []const u8 };
pub const SharedTaskAction = struct {
    taskId: []const u8,
    action: enum { take_over, confirm, cancel, retry, open_from_copy, dismiss },
};

pub const TaskIdentity = struct { taskId: []const u8, runId: []const u8 };
pub const FilePreviewKey = struct { generation: []const u8, previewId: []const u8 };
pub const ListDirectoryRequest = struct {
    generation: []const u8,
    previewId: []const u8,
    taskId: []const u8,
    workspaceId: []const u8,
    workspaceEpoch: []const u8,
    path: []const u8,
};
/// One Workspace file, exactly in the shape its kind declares. Every kind
/// names its own fields: nothing is optional, nothing is substituted, and an
/// unknown kind fails closed. A path carries no authority here; Product
/// decides whether it is one.
pub const FileTarget = struct {
    value: product_control.FileTarget,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !FileTarget {
        return fromValue(try std.json.innerParse(std.json.Value, allocator, source, options));
    }
    fn fromValue(value: std.json.Value) !FileTarget {
        const object = switch (value) {
            .object => |fields| fields,
            else => return error.UnexpectedToken,
        };
        const kind = try targetText(object, "kind");
        if (std.mem.eql(u8, kind, "reference")) {
            if (object.count() != 4) return error.UnexpectedToken;
            const id = try targetText(object, "fileReferenceId");
            if (id.len == 0 or id.len > 128) return error.UnexpectedToken;
            return .{ .value = .{ .reference = .{
                .task_id = try fileTargetId(object, "taskId"),
                .run_id = try fileTargetId(object, "runId"),
                .id = id,
            } } };
        }
        if (std.mem.eql(u8, kind, "output")) {
            if (object.count() != 4) return error.UnexpectedToken;
            return .{ .value = .{ .output = .{
                .task_id = try fileTargetId(object, "taskId"),
                .run_id = try fileTargetId(object, "runId"),
                .id = parseOutputId(try targetText(object, "outputId")) catch return error.UnexpectedToken,
            } } };
        }
        if (std.mem.eql(u8, kind, "workspace")) {
            if (object.count() != 5) return error.UnexpectedToken;
            const path = try targetText(object, "path");
            if (path.len == 0 or path.len > product_control.max_file_target_path_bytes) return error.UnexpectedToken;
            return .{ .value = .{ .workspace = .{
                .task_id = try fileTargetId(object, "taskId"),
                .workspace_id = try fileTargetId(object, "workspaceId"),
                .workspace_epoch = try fileTargetId(object, "workspaceEpoch"),
                .path = path,
            } } };
        }
        return error.UnexpectedToken;
    }
};

fn fileTargetId(object: std.json.ObjectMap, name: []const u8) !u64 {
    const id = try targetId(object, name);
    if (id == 0) return error.UnexpectedToken;
    return id;
}

/// One registered media identity. `kind` is the registry's wire name and the
/// fields a kind does not use are absent, not null: a target is exact.
/// One registered media target, exactly in the shape its kind declares. Every
/// kind names its own fields: nothing is optional, nothing is substituted, and
/// an unregistered kind fails closed rather than resolving to a default.
pub const MediaTarget = union(product_control.MediaKind) {
    draft_attachment: struct { token: []const u8 },
    message_attachment: product_control.MessageAttachment,
    /// The `avatarRevision` the Account projection named.
    account_avatar: u64,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
        return fromValue(try std.json.innerParse(std.json.Value, allocator, source, options));
    }
    fn fromValue(value: std.json.Value) !MediaTarget {
        const object = switch (value) {
            .object => |fields| fields,
            else => return error.UnexpectedToken,
        };
        const kind_text = switch (object.get("kind") orelse return error.UnexpectedToken) {
            .string => |text| text,
            else => return error.UnexpectedToken,
        };
        const kind = product_control.MediaKind.fromWire(kind_text) orelse return error.UnexpectedToken;
        switch (kind) {
            .draft_attachment => {
                if (object.count() != 2) return error.UnexpectedToken;
                return .{ .draft_attachment = .{ .token = try targetText(object, "token") } };
            },
            .message_attachment => {
                if (object.count() != 4) return error.UnexpectedToken;
                return .{ .message_attachment = .{
                    .task_id = try fileTargetId(object, "taskId"),
                    .message = try targetMessage(object),
                    .index = try mediaTargetIndex(object),
                } };
            },
            .account_avatar => {
                if (object.count() != 2) return error.UnexpectedToken;
                return .{ .account_avatar = try fileTargetId(object, "revision") };
            },
        }
    }

    /// The Product-side target, once the Bridge has proved the shape. A draft
    /// token resolves against its grant instead, so it is not a Product target
    /// until the dispatcher has exchanged it.
    pub fn product(self: @This()) ?product_control.MediaTarget {
        return switch (self) {
            .draft_attachment => null,
            .message_attachment => |value| .{ .message_attachment = value },
            .account_avatar => |revision| .{ .account_avatar = revision },
        };
    }
};

fn targetText(object: std.json.ObjectMap, name: []const u8) ![]const u8 {
    return switch (object.get(name) orelse return error.UnexpectedToken) {
        .string => |text| text,
        else => error.UnexpectedToken,
    };
}

fn targetId(object: std.json.ObjectMap, name: []const u8) !u64 {
    return parseWireId(try targetText(object, name)) catch error.UnexpectedToken;
}

/// Which message owns the attachment, exactly in the shape its identity takes.
fn targetMessage(object: std.json.ObjectMap) !@FieldType(product_control.MessageAttachment, "message") {
    const message = switch (object.get("message") orelse return error.UnexpectedToken) {
        .object => |fields| fields,
        else => return error.UnexpectedToken,
    };
    if (message.count() != 2) return error.UnexpectedToken;
    const kind = try targetText(message, "kind");
    if (std.mem.eql(u8, kind, "run")) return .{ .run = try fileTargetId(message, "runId") };
    if (!std.mem.eql(u8, kind, "submission")) return error.UnexpectedToken;
    const operation_id = try targetText(message, "operationId");
    validateInputOperationId(operation_id) catch return error.UnexpectedToken;
    return .{ .submission = operation_id };
}

/// The position inside the message that owns the attachment, as a number
/// bounded by the attachments one message can carry.
fn mediaTargetIndex(object: std.json.ObjectMap) !u32 {
    const value = switch (object.get("index") orelse return error.UnexpectedToken) {
        .integer => |number| number,
        else => return error.UnexpectedToken,
    };
    if (value < 0 or value > product_control.max_media_index) return error.UnexpectedToken;
    return @intCast(value);
}

/// What a thumbnail may be asked of: a Workspace file, by any of its
/// identities, or a registered attachment. Each keeps its exact shape.
pub const ThumbnailTarget = union(enum) {
    file: product_control.FileTarget,
    media: MediaTarget,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
        const value = try std.json.innerParse(std.json.Value, allocator, source, options);
        const object = switch (value) {
            .object => |fields| fields,
            else => return error.UnexpectedToken,
        };
        const kind = try targetText(object, "kind");
        for ([_][]const u8{ "reference", "output", "workspace" }) |file_kind| {
            if (std.mem.eql(u8, kind, file_kind)) return .{ .file = (try FileTarget.fromValue(value)).value };
        }
        return .{ .media = try MediaTarget.fromValue(value) };
    }
};
pub const MediaThumbnailRequest = struct { generation: []const u8, previewId: []const u8, target: ThumbnailTarget };
pub const MediaPreviewRequest = struct { generation: []const u8, previewId: []const u8, target: MediaTarget };
pub const SharedMessagesRequest = struct {
    generation: []const u8,
    requestId: []const u8,
    taskId: []const u8,
    /// The content version the Task's view names, and the first message.
    version: u64,
    from: u64,
};
pub const RunProcessRequest = struct {
    generation: []const u8,
    requestId: []const u8,
    taskId: []const u8,
    runId: []const u8,
    afterOrder: []const u8,
    /// Optional end of the requested range, after `afterOrder`.
    throughOrder: ?[]const u8 = null,
};
pub const FilePreviewRequest = struct { generation: []const u8, previewId: []const u8, target: FileTarget };
pub const FileChangeDiffRequest = struct {
    taskId: []const u8,
    runId: []const u8,
    fileChangeId: []const u8,
};
pub const FileChangesRequest = struct {
    taskId: []const u8,
    /// The last record the caller has; null reads from the first.
    after: ?struct { runId: []const u8, order: []const u8 },
};
pub const AttachmentRelease = struct { token: []const u8 };
pub const AttachmentPaths = struct { paths: []const []const u8 };
pub const AttachmentReceiveKey = struct { generation: []const u8, batchId: []const u8 };
pub const AttachmentReceiveBegin = struct {
    generation: []const u8,
    batchId: []const u8,
    files: []const struct { name: []const u8, sizeBytes: []const u8 },
};
pub const AttachmentAddBegin = struct {
    generation: []const u8,
    batchId: []const u8,
    remainingFiles: JsonU32 = .{ .value = product_control.max_attachment_batch_files },
    source: union(enum) {
        picker,
        native_paths: []const []const u8,
        file_bytes: []const struct { name: []const u8, sizeBytes: []const u8 },
        workspace_file: product_control.FileTarget,
        message_file: product_control.MessageAttachment,

        pub fn jsonParse(allocator: std.mem.Allocator, reader: anytype, options: std.json.ParseOptions) !@This() {
            const value = try std.json.innerParse(std.json.Value, allocator, reader, options);
            if (value != .object) return error.UnexpectedToken;
            const fields = value.object;
            const kind = std.meta.stringToEnum(std.meta.Tag(@This()), try targetText(fields, "kind")) orelse return error.UnexpectedToken;
            if (fields.count() != (if (kind == .picker) @as(usize, 1) else @as(usize, 2))) return error.UnexpectedToken;
            return switch (kind) {
                .picker => .picker,
                .native_paths => .{ .native_paths = try std.json.innerParseFromValue(@FieldType(@This(), "native_paths"), allocator, fields.get("paths") orelse return error.UnexpectedToken, options) },
                .file_bytes => .{ .file_bytes = try std.json.innerParseFromValue(@FieldType(@This(), "file_bytes"), allocator, fields.get("files") orelse return error.UnexpectedToken, options) },
                .workspace_file => .{ .workspace_file = (try FileTarget.fromValue(fields.get("target") orelse return error.UnexpectedToken)).value },
                .message_file => switch (try MediaTarget.fromValue(fields.get("attachment") orelse return error.UnexpectedToken)) {
                    .message_attachment => |message| .{ .message_file = message },
                    else => error.UnexpectedToken,
                },
            };
        }
    },
};
pub const AttachmentReceiveAppend = struct {
    generation: []const u8,
    batchId: []const u8,
    fileIndex: u32,
    offset: []const u8,
    dataBase64: []const u8,
};
pub const TaskSetProject = struct { taskId: []const u8, projectId: ?[]const u8 };
pub const TaskSetPinned = struct { taskId: []const u8, pinned: bool };
pub const TaskRename = struct { taskId: []const u8, title: []const u8 };
pub const TaskArchive = struct { taskId: []const u8, archived: bool };
pub const TaskDelete = struct { taskId: []const u8 };
pub const PersistenceRecovery = struct { expectedRevision: []const u8 };
pub const ScheduledTaskMutation = struct {
    title: []const u8,
    modelSelection: NewTaskModelSelection,
    /// Null when the person picked none in the form.
    reasoningEffort: ?models_contract.ReasoningEffort,
    approvalMode: []const u8,
    input: std.json.Value,
    recurrence: std.json.Value,
};
pub const ScheduledTaskUpdate = struct {
    scheduledTaskId: []const u8,
    expectedEpoch: []const u8,
    title: []const u8,
    modelSelection: ?NewTaskModelSelection,
    reasoningEffort: ?models_contract.ReasoningEffort,
    approvalMode: []const u8,
    input: std.json.Value,
    recurrence: std.json.Value,
};
pub const ScheduledTaskIdentity = struct {
    scheduledTaskId: []const u8,
    expectedEpoch: []const u8,
};
pub const ScheduledTaskEnable = struct {
    scheduledTaskId: []const u8,
    expectedEpoch: []const u8,
    enabled: bool,
};
pub const UiResponseRequest = struct {
    taskId: []const u8,
    runId: []const u8,
    requestId: []const u8,
    kind: []const u8,
    permission: ?[]const u8 = null,
};

pub fn parsePayload(comptime T: type, payload: []const u8) !std.json.Parsed(T) {
    return parsePayloadWithLimit(T, payload, 4096);
}

pub fn parsePayloadWithLimit(comptime T: type, payload: []const u8, limit: usize) !std.json.Parsed(T) {
    if (payload.len > limit) return error.InvalidBridgePayload;
    return std.json.parseFromSlice(T, std.heap.c_allocator, payload, .{
        .ignore_unknown_fields = false,
    }) catch error.InvalidBridgePayload;
}

pub fn parseWireId(value: []const u8) !u64 {
    if (value.len == 0 or (value.len > 1 and value[0] == '0')) return error.InvalidBridgeId;
    for (value) |byte| if (byte < '0' or byte > '9') return error.InvalidBridgeId;
    return std.fmt.parseInt(u64, value, 10) catch error.InvalidBridgeId;
}

pub fn approvalMode(value: []const u8) ?product_control.ApprovalMode {
    return std.meta.stringToEnum(product_control.ApprovalMode, value);
}

/// Any kind of input may carry `quotes`, only when it quotes something.
pub fn parseTaskRunInput(value: std.json.Value) !ParsedTaskRunInput {
    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidBridgePayload,
    };
    const quotes = if (object.get("quotes")) |items| try parseQuotes(items) else &.{};
    errdefer std.heap.c_allocator.free(quotes);
    var parsed = try parseTaskRunInputKind(object, object.count() - @intFromBool(object.contains("quotes")));
    parsed.quotes = quotes;
    return parsed;
}

/// One or more `{ source, text }`, as many as a message may have.
fn parseQuotes(value: std.json.Value) ![]const product_control.quote.Quote {
    const quote = product_control.quote;
    const items = switch (value) {
        .array => |items| items.items,
        else => return error.InvalidBridgePayload,
    };
    if (items.len == 0 or items.len > quote.max_per_message) return error.InvalidBridgePayload;
    const quotes = try std.heap.c_allocator.alloc(quote.Quote, items.len);
    errdefer std.heap.c_allocator.free(quotes);
    for (items, quotes) |item, *target| {
        const object = switch (item) {
            .object => |object| object,
            else => return error.InvalidBridgePayload,
        };
        if (object.count() != 2) return error.InvalidBridgePayload;
        const source = object.get("source") orelse return error.InvalidBridgePayload;
        const text = object.get("text") orelse return error.InvalidBridgePayload;
        if (source != .string or text != .string) return error.InvalidBridgePayload;
        target.* = .{
            .source = std.meta.stringToEnum(quote.Source, source.string) orelse return error.InvalidBridgePayload,
            .text = text.string,
        };
    }
    if (!quote.valid(quotes)) return error.InvalidBridgePayload;
    return quotes;
}

fn parseTaskRunInputKind(object: std.json.ObjectMap, count: usize) !ParsedTaskRunInput {
    const kind = object.get("kind") orelse return error.InvalidBridgePayload;
    const kind_text = switch (kind) {
        .string => |text| text,
        else => return error.InvalidBridgePayload,
    };
    if (std.mem.eql(u8, kind_text, "text")) {
        if (count != 2) return error.InvalidBridgePayload;
        const text_value = object.get("text") orelse
            return error.InvalidBridgePayload;
        const text = switch (text_value) {
            .string => |text| text,
            else => return error.InvalidBridgePayload,
        };
        return .{ .value = .{ .text = text } };
    }
    if (std.mem.eql(u8, kind_text, "multimodal")) {
        if (count != 4) return error.InvalidBridgePayload;
        const skill = try parseTaskRunSkillSelection(object.get("skill") orelse
            return error.InvalidBridgePayload);
        const text = switch (object.get("text") orelse return error.InvalidBridgePayload) {
            .string => |text| text,
            else => return error.InvalidBridgePayload,
        };
        const token_values = switch (object.get("attachmentTokens") orelse
            return error.InvalidBridgePayload) {
            .array => |values| values,
            else => return error.InvalidBridgePayload,
        };
        if (token_values.items.len == 0 or token_values.items.len > 8)
            return error.InvalidBridgePayload;
        const tokens = try std.heap.c_allocator.alloc([]const u8, token_values.items.len);
        errdefer std.heap.c_allocator.free(tokens);
        for (token_values.items, tokens) |token_value, *token| token.* = switch (token_value) {
            .string => |token_text| if (validAttachmentToken(token_text)) token_text else return error.InvalidBridgePayload,
            else => return error.InvalidBridgePayload,
        };
        return .{
            .value = .{ .multimodal = .{
                .text = text,
                .attachment_tokens = tokens,
                .skill = skill,
            } },
            .owned_attachment_tokens = tokens,
        };
    }
    if (!std.mem.eql(u8, kind_text, "skill") or count != 5)
        return error.InvalidBridgePayload;
    const skill_id = switch (object.get("skillId") orelse
        return error.InvalidBridgePayload) {
        .string => |text| text,
        else => return error.InvalidBridgePayload,
    };
    const catalog_revision = switch (object.get("catalogRevision") orelse
        return error.InvalidBridgePayload) {
        .string => |text| text,
        else => return error.InvalidBridgePayload,
    };
    const selection_revision = switch (object.get("selectionRevision") orelse
        return error.InvalidBridgePayload) {
        .string => |text| try parseWireId(text),
        else => return error.InvalidBridgePayload,
    };
    const argument_array = switch (object.get("argumentValues") orelse
        return error.InvalidBridgePayload) {
        .array => |items| items,
        else => return error.InvalidBridgePayload,
    };
    if (argument_array.items.len > max_skill_argument_values)
        return error.InvalidBridgePayload;
    const argument_values = try std.heap.c_allocator.alloc(
        []const u8,
        argument_array.items.len,
    );
    errdefer std.heap.c_allocator.free(argument_values);
    for (argument_array.items, argument_values) |item, *target|
        target.* = switch (item) {
            .string => |text| text,
            else => return error.InvalidBridgePayload,
        };
    return .{
        .value = .{ .skill = .{
            .skill_id = skill_id,
            .catalog_revision = catalog_revision,
            .selection_revision = selection_revision,
            .argument_values = argument_values,
        } },
        .owned_argument_values = argument_values,
    };
}

/// `null`, or exactly `{ skillId, catalogRevision, selectionRevision }`.
fn parseTaskRunSkillSelection(value: std.json.Value) !?TaskRunSkillSelection {
    const object = switch (value) {
        .null => return null,
        .object => |object| object,
        else => return error.InvalidBridgePayload,
    };
    if (object.count() != 3) return error.InvalidBridgePayload;
    const skill_id = switch (object.get("skillId") orelse return error.InvalidBridgePayload) {
        .string => |text| text,
        else => return error.InvalidBridgePayload,
    };
    const catalog_revision = switch (object.get("catalogRevision") orelse return error.InvalidBridgePayload) {
        .string => |text| text,
        else => return error.InvalidBridgePayload,
    };
    const selection_revision = switch (object.get("selectionRevision") orelse return error.InvalidBridgePayload) {
        .string => |text| try parseWireId(text),
        else => return error.InvalidBridgePayload,
    };
    if (skill_id.len == 0 or catalog_revision.len == 0) return error.InvalidBridgePayload;
    return .{
        .skill_id = skill_id,
        .catalog_revision = catalog_revision,
        .selection_revision = selection_revision,
    };
}

pub fn validAttachmentToken(token: []const u8) bool {
    if (token.len != 48) return false;
    for (token) |byte| if (!std.ascii.isHex(byte) or std.ascii.isUpper(byte)) return false;
    return true;
}

pub fn parseScheduledTaskInstruction(value: std.json.Value) ![]const u8 {
    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidBridgePayload,
    };
    if (object.count() != 2) return error.InvalidBridgePayload;
    const kind = switch (object.get("kind") orelse
        return error.InvalidBridgePayload) {
        .string => |text| text,
        else => return error.InvalidBridgePayload,
    };
    if (!std.mem.eql(u8, kind, "text")) return error.InvalidBridgePayload;
    return switch (object.get("text") orelse
        return error.InvalidBridgePayload) {
        .string => |text| text,
        else => return error.InvalidBridgePayload,
    };
}

fn parseScheduleDays(frequency: product_control.ScheduledTaskCalendarFrequency, value: std.json.Value) !u32 {
    const values = switch (value) {
        .array => |array| array.items,
        else => return error.InvalidBridgePayload,
    };
    if (values.len > 31) return error.InvalidBridgePayload;
    var days: [31]u8 = undefined;
    for (values, 0..) |entry, index| {
        days[index] = switch (entry) {
            .integer => |day| if (day > 0 and day <= 31) @intCast(day) else return error.InvalidBridgePayload,
            else => return error.InvalidBridgePayload,
        };
    }
    return product_control.scheduledTaskCalendarDayMask(frequency, days[0..values.len]) catch error.InvalidBridgePayload;
}

const ScheduledTaskTiming = union(enum) {
    absolute: product_control.ScheduledTaskRecurrence,
    local: product_control.ScheduledTaskLocalRecurrence,
};

fn parseScheduleClock(value: std.json.Value) !u16 {
    const time = switch (value) {
        .string => |text| text,
        else => return error.InvalidBridgePayload,
    };
    if (time.len != 5 or time[2] != ':' or
        !std.ascii.isDigit(time[0]) or !std.ascii.isDigit(time[1]) or
        !std.ascii.isDigit(time[3]) or !std.ascii.isDigit(time[4])) return error.InvalidBridgePayload;
    const hour = (time[0] - '0') * 10 + time[1] - '0';
    const minute = (time[3] - '0') * 10 + time[4] - '0';
    if (hour > 23 or minute > 59) return error.InvalidBridgePayload;
    return @as(u16, hour) * 60 + minute;
}

pub fn parseScheduledTaskRecurrence(
    value: std.json.Value,
) !ScheduledTaskTiming {
    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidBridgePayload,
    };
    const kind = switch (object.get("kind") orelse
        return error.InvalidBridgePayload) {
        .string => |text| text,
        else => return error.InvalidBridgePayload,
    };
    if (std.mem.eql(u8, kind, "once")) {
        if (object.count() != 2) return error.InvalidBridgePayload;
        const at = switch (object.get("atUnixSeconds") orelse
            return error.InvalidBridgePayload) {
            .string => |text| try parseWireId(text),
            else => return error.InvalidBridgePayload,
        };
        return .{ .absolute = .{ .once = .{ .at_unix_seconds = at } } };
    }
    if (std.mem.eql(u8, kind, "calendar")) {
        if (object.count() != @as(usize, 4) + @intFromBool(object.contains("days"))) return error.InvalidBridgePayload;
        const timezone = switch (object.get("timezone") orelse return error.InvalidBridgePayload) {
            .string => |text| std.meta.stringToEnum(product_control.ScheduledTaskTimeZone, text) orelse return error.InvalidBridgePayload,
            else => return error.InvalidBridgePayload,
        };
        const frequency = switch (object.get("frequency") orelse return error.InvalidBridgePayload) {
            .string => |text| std.meta.stringToEnum(product_control.ScheduledTaskCalendarFrequency, text) orelse return error.InvalidBridgePayload,
            else => return error.InvalidBridgePayload,
        };
        const days = if (object.get("days")) |value_days| try parseScheduleDays(frequency, value_days) else 0;
        if (object.get("localTime")) |time| {
            if ((frequency == .weekly or frequency == .monthly) and days == 0) return error.InvalidBridgePayload;
            return .{ .local = .{
                .timezone = timezone,
                .minute = try parseScheduleClock(time),
                .frequency = frequency,
                .days = days,
            } };
        }
        const start = switch (object.get("startAtUnixSeconds") orelse return error.InvalidBridgePayload) {
            .string => |text| try parseWireId(text),
            else => return error.InvalidBridgePayload,
        };
        const recurrence: product_control.ScheduledTaskRecurrence = .{ .calendar = .{
            .start_at_unix_seconds = start,
            .timezone = timezone,
            .frequency = frequency,
            .days = days,
        } };
        recurrence.validate() catch return error.InvalidBridgePayload;
        return .{ .absolute = recurrence };
    }
    if (!std.mem.eql(u8, kind, "interval") or object.count() != 3)
        return error.InvalidBridgePayload;
    const start = switch (object.get("startAtUnixSeconds") orelse
        return error.InvalidBridgePayload) {
        .string => |text| try parseWireId(text),
        else => return error.InvalidBridgePayload,
    };
    const every = switch (object.get("everySeconds") orelse
        return error.InvalidBridgePayload) {
        .string => |text| try parseWireId(text),
        else => return error.InvalidBridgePayload,
    };
    return .{ .absolute = .{ .interval = .{
        .start_at_unix_seconds = start,
        .every_seconds = every,
    } } };
}

pub fn acknowledgementSequence(payload: []const u8) !u64 {
    const prefix = "{\"sequence\":";
    if (!std.mem.startsWith(u8, payload, prefix) or !std.mem.endsWith(u8, payload, "}"))
        return error.InvalidAcknowledgement;
    const digits = payload[prefix.len .. payload.len - 1];
    return parseWireId(digits) catch error.InvalidAcknowledgement;
}

pub fn permissionChoice(value: []const u8) ?PermissionChoice {
    if (std.mem.eql(u8, value, "allow_once")) return .allow_once;
    if (std.mem.eql(u8, value, "allow_session")) return .allow_session;
    if (std.mem.eql(u8, value, "deny_once")) return .deny_once;
    if (std.mem.eql(u8, value, "deny_session")) return .deny_session;
    return null;
}

test "Task Run input is an exact text skill or multimodal tagged object" {
    var text_payload = try parsePayload(TaskRun,
        \\{"taskId":"1","expectedBindingEpoch":"2","input":{"kind":"text","text":"inspect"}}
    );
    defer text_payload.deinit();
    var text_input = try parseTaskRunInput(text_payload.value.input);
    defer text_input.deinit();
    try std.testing.expectEqualStrings("inspect", text_input.value.text);

    var skill_payload = try parsePayload(TaskRun,
        \\{"taskId":"1","expectedBindingEpoch":"2","input":{"kind":"skill","skillId":"builtin.review","catalogRevision":"revision","selectionRevision":"1","argumentValues":["src/main.zig","correctness"]}}
    );
    defer skill_payload.deinit();
    var skill_input = try parseTaskRunInput(skill_payload.value.input);
    defer skill_input.deinit();
    try std.testing.expectEqualStrings(
        "builtin.review",
        skill_input.value.skill.skill_id,
    );
    try std.testing.expectEqual(@as(usize, 2), skill_input.value.skill.argument_values.len);

    var multimodal_payload = try parsePayload(TaskRun,
        \\{"taskId":"1","expectedBindingEpoch":"2","input":{"kind":"multimodal","text":"","attachmentTokens":["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"],"skill":null}}
    );
    defer multimodal_payload.deinit();
    var multimodal_input = try parseTaskRunInput(multimodal_payload.value.input);
    defer multimodal_input.deinit();
    try std.testing.expectEqualStrings("", multimodal_input.value.multimodal.text);
    try std.testing.expectEqual(@as(usize, 2), multimodal_input.value.multimodal.attachment_tokens.len);
    try std.testing.expectEqualStrings(
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        multimodal_input.value.multimodal.attachment_tokens[0],
    );
    try std.testing.expect(multimodal_input.value.multimodal.skill == null);

    // #201: one message can carry a selected Skill and attachments together.
    var selected_payload = try parsePayload(TaskRun,
        \\{"taskId":"1","expectedBindingEpoch":"2","input":{"kind":"multimodal","text":"Summarize by month","attachmentTokens":["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"],"skill":{"skillId":"builtin.xlsx","catalogRevision":"revision","selectionRevision":"3"}}}
    );
    defer selected_payload.deinit();
    var selected_input = try parseTaskRunInput(selected_payload.value.input);
    defer selected_input.deinit();
    const selected = selected_input.value.multimodal.skill.?;
    try std.testing.expectEqualStrings("builtin.xlsx", selected.skill_id);
    try std.testing.expectEqualStrings("revision", selected.catalog_revision);
    try std.testing.expectEqual(@as(u64, 3), selected.selection_revision);
    try std.testing.expectEqualStrings("Summarize by month", selected_input.value.multimodal.text);

    var legacy = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"kind":"text","prompt":"inspect"}
    , .{});
    defer legacy.deinit();
    try std.testing.expectError(
        error.InvalidBridgePayload,
        parseTaskRunInput(legacy.value),
    );

    var mixed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"kind":"text","text":"inspect","skillId":"builtin.review"}
    , .{});
    defer mixed.deinit();
    try std.testing.expectError(
        error.InvalidBridgePayload,
        parseTaskRunInput(mixed.value),
    );

    const invalid_multimodal = [_][]const u8{
        \\{"kind":"multimodal","text":"","attachmentTokens":[],"skill":null}
        ,
        \\{"kind":"multimodal","text":"","attachmentTokens":["physical/path.png"],"skill":null}
        ,
        // The Skill key is required, and a flat Skill field is not one.
        \\{"kind":"multimodal","text":"","attachmentTokens":["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"]}
        ,
        \\{"kind":"multimodal","text":"","attachmentTokens":["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"],"skillId":"review"}
        ,
        \\{"kind":"multimodal","text":"","attachmentTokens":["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"],"skill":null,"skillId":"review"}
        ,
        \\{"kind":"multimodal","text":"","attachmentTokens":["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"],"skill":"review"}
        ,
        \\{"kind":"multimodal","text":"","attachmentTokens":["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"],"skill":{"skillId":"review","catalogRevision":"r"}}
        ,
        \\{"kind":"multimodal","text":"","attachmentTokens":["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"],"skill":{"skillId":"review","catalogRevision":"r","selectionRevision":"1","argumentValues":[]}}
        ,
        \\{"kind":"multimodal","text":"","attachmentTokens":["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"],"skill":{"skillId":"","catalogRevision":"r","selectionRevision":"1"}}
        ,
        \\{"kind":"multimodal","text":"","attachmentTokens":["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"],"skill":{"skillId":"review","catalogRevision":"","selectionRevision":"1"}}
        ,
        \\{"kind":"multimodal","text":"","attachmentTokens":["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"],"skill":{"skillId":"review","catalogRevision":"r","selectionRevision":1}}
        ,
    };
    for (invalid_multimodal) |encoded| {
        var parsed = try std.json.parseFromSlice(
            std.json.Value,
            std.testing.allocator,
            encoded,
            .{},
        );
        defer parsed.deinit();
        try std.testing.expectError(
            error.InvalidBridgePayload,
            parseTaskRunInput(parsed.value),
        );
    }
}

test "any kind of message may carry one to eight quotes, each a source and its text" {
    const kinds = [_][]const u8{
        \\"kind":"text","text":"a"
        ,
        \\"kind":"skill","skillId":"review","catalogRevision":"r","selectionRevision":"1","argumentValues":[]
        ,
        \\"kind":"multimodal","text":"","attachmentTokens":["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"],"skill":null
        ,
    };
    const one = "{\"source\":\"assistant\",\"text\":\"b\"}";
    const check = struct {
        fn parse(kind: []const u8, quotes: []const u8) !ParsedTaskRunInput {
            const encoded = try std.mem.concat(std.testing.allocator, u8, &.{ "{", kind, ",\"quotes\":", quotes, "}" });
            defer std.testing.allocator.free(encoded);
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, encoded, .{});
            defer parsed.deinit();
            return parseTaskRunInput(parsed.value);
        }
    }.parse;
    for (kinds) |kind| {
        for ([_]struct { []const u8, usize }{ .{ "[" ++ one ++ "]", 1 }, .{ "[" ++ one ++ ("," ++ one) ** 7 ++ "]", 8 } }) |case| {
            var input = try check(kind, case[0]);
            defer input.deinit();
            try std.testing.expectEqual(case[1], input.quotes.len);
            try std.testing.expectEqual(product_control.quote.Source.assistant, input.quotes[0].source);
        }
        for ([_][]const u8{
            "[]",                                   "null",                                                "\"b\"",
            "[" ++ one ++ ("," ++ one) ** 8 ++ "]", "[{\"source\":\"tool\",\"text\":\"b\"}]",              "[{\"source\":\"user\",\"text\":\" \"}]",
            "[{\"text\":\"b\"}]",                   "[{\"source\":\"user\",\"text\":\"b\",\"id\":\"1\"}]",
        }) |invalid| try std.testing.expectError(error.InvalidBridgePayload, check(kind, invalid));
    }
}

test "dropped attachment paths use one exact bounded payload" {
    var parsed = try parsePayloadWithLimit(
        AttachmentPaths,
        \\{"paths":["C:\\work\\notes.txt","C:\\work\\image.png"]}
    ,
        256,
    );
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.value.paths.len);
    try std.testing.expectEqualStrings("C:\\work\\notes.txt", parsed.value.paths[0]);
    try std.testing.expectError(
        error.InvalidBridgePayload,
        parsePayloadWithLimit(
            AttachmentPaths,
            \\{"paths":["C:\\work\\notes.txt"],"source":"renderer"}
        ,
            256,
        ),
    );
}

test "Task creation requires explicit nullable model and skill selections" {
    var text = try parsePayload(TaskCreate,
        \\{"projectId":null,"workspace":{"kind":"manual","workspaceId":"1","expectedWorkspaceEpoch":"2"},"modelSelection":{"targetModelRef":{"sourceId":"metask","modelId":"model-1"},"expectedSourceGeneration":"3","expectedCatalogGeneration":"4"},"expectedSkillCatalogRevision":null,"expectedSkillSelectionRevision":null,"approvalMode":"manual"}
    );
    defer text.deinit();
    try std.testing.expect(text.value.expectedSkillCatalogRevision == null);
    try std.testing.expect(text.value.expectedSkillSelectionRevision == null);
    try std.testing.expectEqualStrings("model-1", text.value.modelSelection.targetModelRef.modelId);
    try std.testing.expectEqualStrings("4", text.value.modelSelection.expectedCatalogGeneration);
    try std.testing.expectEqual(
        product_control.ApprovalMode.manual,
        approvalMode(text.value.approvalMode).?,
    );
    try std.testing.expect(approvalMode("full_access") != null);
    // The stored profile names are not modes: a schedule sends its mode too.
    try std.testing.expect(approvalMode("approval_required") == null);
    try std.testing.expect(approvalMode("accept_edits") == null);
    var selected = try parsePayload(TaskCreate,
        \\{"projectId":null,"workspace":{"kind":"automatic"},"modelSelection":{"targetModelRef":{"sourceId":"metask","modelId":"model-2"},"expectedSourceGeneration":"5","expectedCatalogGeneration":"6"},"expectedSkillCatalogRevision":null,"expectedSkillSelectionRevision":null,"approvalMode":"full_access"}
    );
    defer selected.deinit();
    try std.testing.expectEqualStrings(
        "metask",
        selected.value.modelSelection.targetModelRef.sourceId,
    );
    try std.testing.expectEqualStrings(
        "model-2",
        selected.value.modelSelection.targetModelRef.modelId,
    );
    try std.testing.expectEqualStrings(
        "5",
        selected.value.modelSelection.expectedSourceGeneration,
    );
    try std.testing.expectEqualStrings(
        "6",
        selected.value.modelSelection.expectedCatalogGeneration,
    );
    try std.testing.expectError(
        error.InvalidBridgePayload,
        parsePayload(TaskCreate,
            \\{"workspace":{"kind":"manual","workspaceId":"1","expectedWorkspaceEpoch":"2"},"expectedExecutionGeneration":"3","expectedSelectionRevision":"4","expectedSkillCatalogRevision":null,"expectedSkillSelectionRevision":null,"approvalMode":"manual"}
        ),
    );
    try std.testing.expectError(
        error.InvalidBridgePayload,
        parsePayload(TaskCreate,
            \\{"workspace":{"kind":"manual","workspaceId":"1","expectedWorkspaceEpoch":"2"},"expectedExecutionGeneration":"3","expectedSkillCatalogRevision":null,"expectedSkillSelectionRevision":null,"approvalMode":"manual"}
        ),
    );
    try std.testing.expectError(
        error.InvalidBridgePayload,
        parsePayload(TaskCreate,
            \\{"workspace":{"kind":"manual","workspaceId":"1","expectedWorkspaceEpoch":"2"},"expectedExecutionGeneration":"3"}
        ),
    );
}

test "Custom Provider create accepts an optional typed first model and rejects malformed input" {
    var provider = try parsePayload(CustomProviderCreate,
        \\{"displayName":"Provider","protocol":"openai_responses","normalizedBaseUrl":"https://api.example.com/v1/responses","apiKey":"secret"}
    );
    defer provider.deinit();
    try std.testing.expectEqualStrings("Provider", provider.value.displayName);
    try std.testing.expectEqualStrings("secret", provider.value.apiKey);
    var initial_model = try parsePayload(CustomProviderCreate,
        \\{"displayName":"Provider","protocol":"openai_responses","normalizedBaseUrl":"https://api.example.com/v1/responses","apiKey":"secret","model":{"id":"gpt-5"}}
    );
    defer initial_model.deinit();
    try std.testing.expectEqualStrings("gpt-5", initial_model.value.model.?.id);
    var builtin_model = try parsePayload(BuiltinProviderCreate,
        \\{"providerId":"deepseek","baseUrl":"https://api.deepseek.com","apiKey":"secret","model":{"id":"deepseek-flash"}}
    );
    defer builtin_model.deinit();
    try std.testing.expectEqualStrings("deepseek-flash", builtin_model.value.model.?.id);
    try std.testing.expectError(
        error.InvalidBridgePayload,
        parsePayload(CustomProviderCreate,
            \\{"displayName":"Provider","protocol":"openai_responses","normalizedBaseUrl":"https://api.example.com/v1/responses"}
        ),
    );
    try std.testing.expectError(
        error.InvalidBridgePayload,
        parsePayload(CustomProviderCreate,
            \\{"displayName":"Provider","protocol":"openai_responses","normalizedBaseUrl":"https://api.example.com/v1/responses","apiKey":"secret","model":"gpt-5"}
        ),
    );
}

test "Custom Provider credential replacement requires the exact API key field" {
    var replacement = try parsePayload(CustomProviderCredentialReplace,
        \\{"providerId":"provider-1","expectedProviderRevision":"7","apiKey":"  opaque secret  "}
    );
    defer replacement.deinit();
    try std.testing.expectEqualStrings("provider-1", replacement.value.providerId);
    try std.testing.expectEqualStrings("  opaque secret  ", replacement.value.apiKey);
    try std.testing.expectError(
        error.InvalidBridgePayload,
        parsePayload(CustomProviderCredentialReplace,
            \\{"providerId":"provider-1","expectedProviderRevision":"7"}
        ),
    );
}

test "file preview targets decode exactly the fields their kind declares" {
    const reference =
        \\{"kind":"reference","taskId":"1","runId":"2","fileReferenceId":"file-1-2-1-1"}
    ;
    const output =
        \\{"kind":"output","taskId":"1","runId":"2","outputId":"03030303030303030303030303030303"}
    ;
    const workspace =
        \\{"kind":"workspace","taskId":"1","workspaceId":"2","workspaceEpoch":"4","path":"docs/说明.md"}
    ;
    {
        var parsed = try parsePayload(FileTarget, reference);
        defer parsed.deinit();
        try std.testing.expectEqualDeep(
            product_control.FileTarget{ .reference = .{ .task_id = 1, .run_id = 2, .id = "file-1-2-1-1" } },
            parsed.value.value,
        );
    }
    {
        var parsed = try parsePayload(FileTarget, output);
        defer parsed.deinit();
        try std.testing.expectEqualDeep(
            product_control.FileTarget{ .output = .{ .task_id = 1, .run_id = 2, .id = @splat(3) } },
            parsed.value.value,
        );
    }
    {
        var parsed = try parsePayload(FileTarget, workspace);
        defer parsed.deinit();
        try std.testing.expectEqualDeep(
            product_control.FileTarget{ .workspace = .{ .task_id = 1, .workspace_id = 2, .workspace_epoch = 4, .path = "docs/说明.md" } },
            parsed.value.value,
        );
    }
    for ([_][]const u8{
        // Not an object, no kind, a kind nothing registers.
        "null",
        "\"reference\"",
        "{}",
        \\{"taskId":"1","runId":"2","fileReferenceId":"file-1-2-1-1"}
        ,
        \\{"kind":null,"taskId":"1","runId":"2","fileReferenceId":"file-1-2-1-1"}
        ,
        \\{"kind":"path","taskId":"1","workspaceId":"2","workspaceEpoch":"4","path":"a"}
        ,
        // A field missing, a field too many, a field of another kind.
        \\{"kind":"reference","taskId":"1","runId":"2"}
        ,
        \\{"kind":"reference","taskId":"1","runId":"2","fileReferenceId":"file-1-2-1-1","path":"src/main.zig"}
        ,
        \\{"kind":"reference","taskId":"1","workspaceId":"2","fileReferenceId":"file-1-2-1-1"}
        ,
        \\{"kind":"output","taskId":"1","runId":"2"}
        ,
        \\{"kind":"output","taskId":"1","runId":"2","outputId":"0303"}
        ,
        \\{"kind":"output","taskId":"1","runId":"2","fileReferenceId":"03030303030303030303030303030303"}
        ,
        \\{"kind":"workspace","taskId":"1","workspaceId":"2","path":"a"}
        ,
        \\{"kind":"workspace","taskId":"1","workspaceId":"2","workspaceEpoch":"4","path":"a","runId":"2"}
        ,
        // A null, zero, padded or non-string identity.
        \\{"kind":"reference","taskId":null,"runId":"2","fileReferenceId":"file-1-2-1-1"}
        ,
        \\{"kind":"reference","taskId":"0","runId":"2","fileReferenceId":"file-1-2-1-1"}
        ,
        \\{"kind":"reference","taskId":"1","runId":"02","fileReferenceId":"file-1-2-1-1"}
        ,
        \\{"kind":"reference","taskId":1,"runId":"2","fileReferenceId":"file-1-2-1-1"}
        ,
        \\{"kind":"workspace","taskId":"0","workspaceId":"2","workspaceEpoch":"4","path":"a"}
        ,
        \\{"kind":"workspace","taskId":"1","workspaceId":"0","workspaceEpoch":"4","path":"a"}
        ,
        \\{"kind":"workspace","taskId":"1","workspaceId":"2","workspaceEpoch":"0","path":"a"}
        ,
        // No reference, no path.
        \\{"kind":"reference","taskId":"1","runId":"2","fileReferenceId":""}
        ,
        \\{"kind":"workspace","taskId":"1","workspaceId":"2","workspaceEpoch":"4","path":""}
        ,
        \\{"kind":"workspace","taskId":"1","workspaceId":"2","workspaceEpoch":"4","path":[97]}
        ,
    }) |payload| try std.testing.expectError(error.InvalidBridgePayload, parsePayload(FileTarget, payload));
    const long_id = "{\"kind\":\"reference\",\"taskId\":\"1\",\"runId\":\"2\",\"fileReferenceId\":\"" ++ "a" ** 129 ++ "\"}";
    try std.testing.expectError(error.InvalidBridgePayload, parsePayload(FileTarget, long_id));
}

test "file preview payload carries one exact target and nothing beside it" {
    var request = try parsePayload(FilePreviewRequest,
        \\{"generation":"1","previewId":"3","target":{"kind":"reference","taskId":"1","runId":"2","fileReferenceId":"file-1-2-1-1"}}
    );
    defer request.deinit();
    try std.testing.expectEqualStrings("3", request.value.previewId);
    try std.testing.expectEqualStrings("file-1-2-1-1", request.value.target.value.reference.id);
    for ([_][]const u8{
        \\{"target":{"kind":"reference","taskId":"1","runId":"2","fileReferenceId":"file-1-2-1-1"}}
        ,
        \\{"generation":"1","previewId":"3"}
        ,
        // The shapes this command replaced.
        \\{"generation":"1","previewId":"3","taskId":"1","runId":"2","fileReferenceId":"file-1-2-1-1"}
        ,
        \\{"generation":"1","previewId":"3","target":{"kind":"reference","taskId":"1","runId":"2","fileReferenceId":"file-1-2-1-1"},"path":"src/main.zig"}
        ,
    }) |payload| try std.testing.expectError(error.InvalidBridgePayload, parsePayload(FilePreviewRequest, payload));
}

test "workspace directory payloads require a Task identity" {
    var request = try parsePayload(ListDirectoryRequest,
        \\{"generation":"1","previewId":"3","taskId":"1","workspaceId":"2","workspaceEpoch":"4","path":"docs"}
    );
    defer request.deinit();
    try std.testing.expectEqualStrings("1", request.value.taskId);
    for ([_][]const u8{
        \\{"generation":"1","previewId":"3","taskId":null,"workspaceId":"2","workspaceEpoch":"4","path":"docs"}
        ,
        \\{"generation":"1","previewId":"3","workspaceId":"2","workspaceEpoch":"4","path":"docs"}
        ,
    }) |payload| try std.testing.expectError(error.InvalidBridgePayload, parsePayload(ListDirectoryRequest, payload));
}

test "media payloads require one exact registered target" {
    const token = "a" ** 48;
    const thumbnail_payload = "{\"generation\":\"1\",\"previewId\":\"3\",\"target\":{\"kind\":\"draftAttachment\",\"token\":\"" ++ token ++ "\"}}";
    const preview_payload = "{\"generation\":\"1\",\"previewId\":\"4\",\"target\":{\"kind\":\"draftAttachment\",\"token\":\"" ++ token ++ "\"}}";
    var thumbnail = try parsePayload(MediaThumbnailRequest, thumbnail_payload);
    defer thumbnail.deinit();
    try std.testing.expectEqualStrings("3", thumbnail.value.previewId);
    try std.testing.expectEqualStrings(token, thumbnail.value.target.media.draft_attachment.token);
    try std.testing.expect(thumbnail.value.target.media.product() == null);
    var preview = try parsePayload(MediaPreviewRequest, preview_payload);
    defer preview.deinit();
    try std.testing.expectEqualStrings("4", preview.value.previewId);
    // A thumbnail is asked with its own preview id, like any other read; no
    // extra or substitute target field, and no flat token outside the target.
    for ([_][]const u8{
        "{\"generation\":\"1\",\"target\":{\"kind\":\"draftAttachment\",\"token\":\"aaa\"}}",
        "{\"generation\":\"1\",\"previewId\":\"3\",\"token\":\"aaa\"}",
        "{\"generation\":\"1\",\"previewId\":\"3\",\"target\":{\"kind\":\"draftAttachment\",\"token\":\"aaa\",\"taskId\":\"3\"}}",
        "{\"generation\":\"1\",\"previewId\":\"3\",\"target\":{\"kind\":\"draftAttachment\"}}",
        "{\"previewId\":\"3\",\"target\":{\"kind\":\"draftAttachment\",\"token\":\"aaa\"}}",
    }) |payload| try std.testing.expectError(error.InvalidBridgePayload, parsePayload(MediaThumbnailRequest, payload));
    try std.testing.expectError(error.InvalidBridgePayload, parsePayload(
        MediaPreviewRequest,
        "{\"generation\":\"1\",\"target\":{\"kind\":\"draftAttachment\",\"token\":\"aaa\"}}",
    ));
}

test "a Task-owned attachment media target carries exactly its own message identity" {
    const prefix = "{\"generation\":\"1\",\"previewId\":\"4\",\"target\":{\"kind\":\"messageAttachment\",\"taskId\":";
    var run = try parsePayload(
        MediaPreviewRequest,
        prefix ++ "\"3\",\"message\":{\"kind\":\"run\",\"runId\":\"9\"},\"index\":2}}",
    );
    defer run.deinit();
    const run_target = run.value.target.product().?.message_attachment;
    try std.testing.expectEqual(@as(u64, 3), run_target.task_id);
    try std.testing.expectEqual(@as(u64, 9), run_target.message.run);
    try std.testing.expectEqual(@as(u32, 2), run_target.index);
    var accepted = try parsePayload(
        MediaPreviewRequest,
        prefix ++ "\"3\",\"message\":{\"kind\":\"submission\",\"operationId\":\"op-7\"},\"index\":0}}",
    );
    defer accepted.deinit();
    const accepted_target = accepted.value.target.product().?.message_attachment;
    try std.testing.expectEqual(@as(u64, 3), accepted_target.task_id);
    try std.testing.expectEqualStrings("op-7", accepted_target.message.submission);
    // A kind takes its own fields and no others: no draft token, no mixing the
    // two message identities, no index beyond what one message can carry, and
    // no id in a shape wire ids are never written in.
    const message = "\"message\":{\"kind\":\"run\",\"runId\":\"9\"}";
    inline for (.{
        "\"3\"," ++ message ++ "}}",
        "\"3\"," ++ message ++ ",\"index\":2,\"token\":\"aa\"}}",
        "\"3\"," ++ message ++ ",\"index\":8}}",
        "\"3\"," ++ message ++ ",\"index\":-1}}",
        "\"3\"," ++ message ++ ",\"index\":\"2\"}}",
        "3," ++ message ++ ",\"index\":2}}",
        "\"0\"," ++ message ++ ",\"index\":2}}",
        "\"03\"," ++ message ++ ",\"index\":2}}",
        "\"3\",\"runId\":\"9\",\"index\":2}}",
        "\"3\",\"message\":\"9\",\"index\":2}}",
        "\"3\",\"message\":{\"kind\":\"run\",\"runId\":\"0\"},\"index\":2}}",
        "\"3\",\"message\":{\"kind\":\"run\",\"operationId\":\"op-7\"},\"index\":2}}",
        "\"3\",\"message\":{\"kind\":\"run\",\"runId\":\"9\",\"operationId\":\"op-7\"},\"index\":2}}",
        "\"3\",\"message\":{\"kind\":\"submission\",\"runId\":\"9\"},\"index\":2}}",
        "\"3\",\"message\":{\"kind\":\"submission\",\"operationId\":\"\"},\"index\":2}}",
        "\"3\",\"message\":{\"kind\":\"task\",\"runId\":\"9\"},\"index\":2}}",
    }) |rest| try std.testing.expectError(error.InvalidBridgePayload, parsePayload(MediaPreviewRequest, prefix ++ rest));
    try std.testing.expectError(error.InvalidBridgePayload, parsePayload(
        MediaPreviewRequest,
        "{\"generation\":\"1\",\"previewId\":\"4\",\"target\":{\"kind\":\"taskAttachment\",\"taskId\":\"3\"," ++ message ++ ",\"index\":2}}",
    ));
}

test "a thumbnail target is a Workspace file or a registered attachment, each in its exact shape" {
    const prefix = "{\"generation\":\"1\",\"previewId\":\"5\",\"target\":";
    var output = try parsePayload(MediaThumbnailRequest, prefix ++ "{\"kind\":\"output\",\"taskId\":\"3\",\"runId\":\"4\",\"outputId\":\"" ++ "0a" ** 16 ++ "\"}}");
    defer output.deinit();
    try std.testing.expectEqual(@as(u64, 4), output.value.target.file.output.run_id);
    var workspace = try parsePayload(MediaThumbnailRequest, prefix ++ "{\"kind\":\"workspace\",\"taskId\":\"3\",\"workspaceId\":\"2\",\"workspaceEpoch\":\"1\",\"path\":\"wallpapers/a.png\"}}");
    defer workspace.deinit();
    try std.testing.expectEqualStrings("wallpapers/a.png", workspace.value.target.file.workspace.path);
    var reference = try parsePayload(MediaThumbnailRequest, prefix ++ "{\"kind\":\"reference\",\"taskId\":\"3\",\"runId\":\"4\",\"fileReferenceId\":\"file-3-4-1-1\"}}");
    defer reference.deinit();
    try std.testing.expectEqualStrings("file-3-4-1-1", reference.value.target.file.reference.id);
    var message = try parsePayload(MediaThumbnailRequest, prefix ++ "{\"kind\":\"messageAttachment\",\"taskId\":\"3\",\"message\":{\"kind\":\"run\",\"runId\":\"9\"},\"index\":1}}");
    defer message.deinit();
    try std.testing.expectEqual(@as(u32, 1), message.value.target.media.message_attachment.index);
    var avatar = try parsePayload(MediaThumbnailRequest, prefix ++ "{\"kind\":\"accountAvatar\",\"revision\":\"7\"}}");
    defer avatar.deinit();
    try std.testing.expectEqual(@as(u64, 7), avatar.value.target.media.account_avatar);
    try std.testing.expectEqual(@as(u64, 7), avatar.value.target.media.product().?.account_avatar);
    // The account picture is named by its revision alone, never by an address.
    inline for (.{
        "{\"kind\":\"accountAvatar\"}}",
        "{\"kind\":\"accountAvatar\",\"revision\":\"0\"}}",
        "{\"kind\":\"accountAvatar\",\"revision\":\"07\"}}",
        "{\"kind\":\"accountAvatar\",\"revision\":7}}",
        "{\"kind\":\"accountAvatar\",\"revision\":\"7\",\"url\":\"https://www.metask-ai.com/api/oauth/avatar/v1\"}}",
        "{\"kind\":\"account_avatar\",\"revision\":\"7\"}}",
    }) |rest| try std.testing.expectError(error.InvalidBridgePayload, parsePayload(MediaThumbnailRequest, prefix ++ rest));
    // A file kind takes a file's fields only, and an unknown kind is neither.
    inline for (.{
        "{\"kind\":\"output\",\"taskId\":\"3\",\"runId\":\"4\",\"outputId\":\"" ++ "0a" ** 16 ++ "\",\"token\":\"aa\"}}",
        "{\"kind\":\"workspace\",\"taskId\":\"3\",\"workspaceId\":\"2\",\"workspaceEpoch\":\"1\",\"path\":\"../a.png\",\"index\":0}}",
        "{\"kind\":\"reference\",\"taskId\":\"3\",\"runId\":\"4\"}}",
        "{\"kind\":\"file\",\"path\":\"a.png\"}}",
        "{\"kind\":\"output\"}}",
    }) |rest| try std.testing.expectError(error.InvalidBridgePayload, parsePayload(MediaThumbnailRequest, prefix ++ rest));
}

test "file change diff payload requires exact Task Run and change identity" {
    var request = try parsePayload(FileChangeDiffRequest,
        \\{"taskId":"1","runId":"2","fileChangeId":"change-1-1-3"}
    );
    defer request.deinit();
    try std.testing.expectEqualStrings("change-1-1-3", request.value.fileChangeId);
    try std.testing.expectError(
        error.InvalidBridgePayload,
        parsePayload(FileChangeDiffRequest,
            \\{"taskId":"1","runId":"2","fileChangeId":"change-1-1-3","path":"src/main.zig"}
        ),
    );
}

test "Scheduled Task recurrence is exact and uses wire integers" {
    var once = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        \\{"kind":"once","atUnixSeconds":"1700000000"}
    ,
        .{},
    );
    defer once.deinit();
    try std.testing.expectEqual(
        @as(u64, 1_700_000_000),
        (try parseScheduledTaskRecurrence(once.value)).absolute.once.at_unix_seconds,
    );
    var interval = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        \\{"kind":"interval","startAtUnixSeconds":"1700000000","everySeconds":"3600"}
    ,
        .{},
    );
    defer interval.deinit();
    try std.testing.expectEqual(
        @as(u64, 3600),
        (try parseScheduledTaskRecurrence(interval.value)).absolute.interval.every_seconds,
    );
    var extra = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        \\{"kind":"once","atUnixSeconds":"1700000000","cron":"* * * * *"}
    ,
        .{},
    );
    defer extra.deinit();
    try std.testing.expectError(
        error.InvalidBridgePayload,
        parseScheduledTaskRecurrence(extra.value),
    );
    var calendar_rule = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"kind":"calendar","startAtUnixSeconds":"1700000000","timezone":"Asia/Shanghai","frequency":"daily"}
    , .{});
    defer calendar_rule.deinit();
    try std.testing.expectEqual(product_control.ScheduledTaskCalendarFrequency.daily, (try parseScheduledTaskRecurrence(calendar_rule.value)).absolute.calendar.frequency);
}

test "Scheduled Task payload rejects Workspace and Skill configuration" {
    var current = try parsePayload(ScheduledTaskMutation,
        \\{"title":"Current","modelSelection":{"targetModelRef":{"sourceId":"metask","modelId":"model-1"},"expectedSourceGeneration":"7","expectedCatalogGeneration":"9"},"reasoningEffort":"low","approvalMode":"manual","input":{"kind":"text","text":"inspect"},"recurrence":{"kind":"once","atUnixSeconds":"2"}}
    );
    defer current.deinit();
    try std.testing.expectEqual(@as(?models_contract.ReasoningEffort, .low), current.value.reasoningEffort);
    try std.testing.expectEqualStrings(
        "metask",
        current.value.modelSelection.targetModelRef.sourceId,
    );
    try std.testing.expectEqualStrings("model-1", current.value.modelSelection.targetModelRef.modelId);
    try std.testing.expectEqualStrings("7", current.value.modelSelection.expectedSourceGeneration);
    try std.testing.expectEqualStrings("9", current.value.modelSelection.expectedCatalogGeneration);

    try std.testing.expectError(
        error.InvalidBridgePayload,
        parsePayload(ScheduledTaskMutation,
            \\{"title":"Legacy","target":{"kind":"default"},"expectedExecutionGeneration":"1","input":{"kind":"text","text":"inspect"},"recurrence":{"kind":"once","atUnixSeconds":"2"}}
        ),
    );

    var skill_input = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        \\{"kind":"skill","skillId":"builtin.summary","catalogRevision":"4","argumentValues":[]}
    ,
        .{},
    );
    defer skill_input.deinit();
    try std.testing.expectError(
        error.InvalidBridgePayload,
        parseScheduledTaskInstruction(skill_input.value),
    );
}

test "expanded Run wire decodes escaped UTF-8 beyond the old payload budget" {
    const prefix = "{\"taskId\":\"1\",\"expectedBindingEpoch\":\"1\",\"input\":{\"kind\":\"text\",\"text\":\"";
    const suffix = "\"}}";
    const count = 52428;
    const unit = "界\\n\\\"";
    const payload = try std.testing.allocator.alloc(u8, prefix.len + unit.len * count + 4 + suffix.len);
    defer std.testing.allocator.free(payload);
    @memcpy(payload[0..prefix.len], prefix);
    for (0..count) |index| @memcpy(payload[prefix.len + index * unit.len ..][0..unit.len], unit);
    @memcpy(payload[prefix.len + count * unit.len ..][0..4], "xxxx");
    @memcpy(payload[payload.len - suffix.len ..], suffix);
    var parsed = try parsePayloadWithLimit(TaskRun, payload, 1024 * 1024);
    defer parsed.deinit();
    var input = try parseTaskRunInput(parsed.value.input);
    defer input.deinit();
    try std.testing.expectEqual(@as(usize, 256 * 1024), input.value.text.len);
    try std.testing.expect(std.mem.startsWith(u8, input.value.text, "界\n\""));
    try std.testing.expect(std.mem.endsWith(u8, input.value.text, "xxxx"));
}

test "Task approval mode payload is typed and requires both exact CAS identities" {
    var parsed = try parsePayload(TaskApprovalMode,
        \\{"taskId":"3","targetMode":"auto_review","expectedBindingEpoch":"7","expectedApprovalRevision":"18446744073709551615"}
    );
    defer parsed.deinit();
    try std.testing.expectEqual(product_control.ApprovalMode.auto_review, parsed.value.targetMode);
    try std.testing.expectEqual(@as(u64, 7), try parseWireId(parsed.value.expectedBindingEpoch));
    try std.testing.expectEqual(std.math.maxInt(u64), try parseWireId(parsed.value.expectedApprovalRevision));
    const invalid = [_][]const u8{
        \\{"taskId":"3","targetMode":"accept_edits","expectedBindingEpoch":"7","expectedApprovalRevision":"1"},
        \\{"taskId":"3","targetMode":"manual","expectedBindingEpoch":"7"},
        \\{"taskId":"3","targetMode":"manual","expectedBindingEpoch":"7","expectedApprovalRevision":1},
        \\{"taskId":"3","targetMode":"full_access","expectedBindingEpoch":"7","expectedApprovalRevision":"1","sessionId":"9"},
    };
    for (invalid) |payload| try std.testing.expectError(error.InvalidBridgePayload, parsePayload(TaskApprovalMode, payload));
    try std.testing.expectError(error.InvalidBridgeId, parseWireId("01"));
}

test "queued message payloads name a delivery, an identity or a place for the queue, exactly" {
    var sent = try parsePayload(TaskSendInput,
        \\{"operationId":"op-1","taskId":"3","input":{"kind":"text","text":"later"},"delivery":"current_run"}
    );
    defer sent.deinit();
    try std.testing.expectEqual(InputDelivery.current_run, sent.value.delivery);
    var queued = try parsePayload(TaskQueuedInput,
        \\{"taskId":"3","operationId":"op-1"}
    );
    defer queued.deinit();
    try std.testing.expectEqualStrings("op-1", queued.value.operationId);
    var stop = try parseTaskStop(
        \\{"taskId":"3"}
    );
    defer stop.deinit();
    try std.testing.expectEqualStrings("3", stop.value.taskId.value);
    const invalid_sends = [_][]const u8{
        \\{"operationId":"op-1","taskId":"3","input":{"kind":"text","text":"later"}},
        \\{"operationId":"op-1","taskId":"3","input":{"kind":"text","text":"later"},"delivery":"now"},
        \\{"operationId":"op-1","taskId":"3","input":{"kind":"text","text":"later"},"delivery":"next_run","runId":"4"},
    };
    for (invalid_sends) |payload| try std.testing.expectError(error.InvalidBridgePayload, parsePayload(TaskSendInput, payload));
    const invalid_queued = [_][]const u8{
        \\{"taskId":"3"},
        \\{"taskId":"3","operationId":"op-1","runId":"4"},
        \\{"taskId":"3","operationId":"op-1","text":"edited"},
    };
    for (invalid_queued) |payload| try std.testing.expectError(error.InvalidBridgePayload, parsePayload(TaskQueuedInput, payload));
    // Stopping a Run for a message names the Run too.
    var interrupt = try parsePayload(TaskInterruptInput,
        \\{"taskId":"3","runId":"4","operationId":"op-1"}
    );
    defer interrupt.deinit();
    try std.testing.expectEqualStrings("4", interrupt.value.runId);
    const invalid_interrupts = [_][]const u8{
        \\{"taskId":"3","operationId":"op-1"},
        \\{"taskId":"3","runId":null,"operationId":"op-1"},
        \\{"taskId":"3","runId":"4","operationId":"op-1","text":"edited"},
    };
    for (invalid_interrupts) |payload| try std.testing.expectError(error.InvalidBridgePayload, parsePayload(TaskInterruptInput, payload));
    // Nothing goes back to a draft any more (#701): a stop names the Task.
    const invalid_stops = [_][]const u8{
        \\{"taskId":"3","returnToDraft":[]},
        \\{"taskId":"3","returnToDraft":["op-1"]},
        \\{"taskId":"3","queuedInputs":"keep"},
        \\{"taskId":"3","runId":"4"},
        // An identity is a JSON string, never the bytes of an array.
        \\{"taskId":[51]},
    };
    for (invalid_stops) |payload| try std.testing.expectError(error.InvalidBridgePayload, parseTaskStop(payload));
    // A message `stopInput` or `deleteInput` names is named by strings only.
    var named = try parsePayload(TaskInputRef,
        \\{"taskId":"3","operationId":"op-1"}
    );
    defer named.deinit();
    try std.testing.expectEqualStrings("3", named.value.taskId.value);
    try std.testing.expectEqualStrings("op-1", named.value.operationId.value);
    for ([_][]const u8{
        \\{"taskId":[49],"operationId":[65]},
        \\{"taskId":"3","operationId":[65]},
        \\{"taskId":3,"operationId":"op-1"},
        \\{"taskId":"3"},
        \\{"taskId":"3","operationId":"op-1","runId":"4"},
        \\{"taskId":"3","operationId":"op-1","returnedToDraft":true},
    }) |payload| try std.testing.expectError(error.InvalidBridgePayload, parsePayload(TaskInputRef, payload));
    // `deleteInput` optionally carries `returnedToDraft` as a boolean.
    var del_default = try parsePayload(TaskDeleteInput,
        \\{"taskId":"3","operationId":"op-1"}
    );
    defer del_default.deinit();
    try std.testing.expectEqual(false, del_default.value.returnedToDraft);
    var del_returned = try parsePayload(TaskDeleteInput,
        \\{"taskId":"3","operationId":"op-1","returnedToDraft":true}
    );
    defer del_returned.deinit();
    try std.testing.expectEqual(true, del_returned.value.returnedToDraft);
    var del_explicit_false = try parsePayload(TaskDeleteInput,
        \\{"taskId":"3","operationId":"op-1","returnedToDraft":false}
    );
    defer del_explicit_false.deinit();
    try std.testing.expectEqual(false, del_explicit_false.value.returnedToDraft);
    for ([_][]const u8{
        \\{"taskId":"3","operationId":"op-1","returnedToDraft":1},
        \\{"taskId":"3","operationId":"op-1","returnedToDraft":"true"},
        \\{"taskId":"3","operationId":"op-1","returnedToDraft":null},
        \\{"taskId":"3","operationId":"op-1","returnedToDraft":true,"runId":"4"},
    }) |payload| try std.testing.expectError(error.InvalidBridgePayload, parsePayload(TaskDeleteInput, payload));
}

test "a recovery names the turn, the action offered and the sentence the user sees, exactly" {
    var recover = try parseTaskRecover(
        \\{"operationId":"op-1","taskId":"3","sourceRunId":"7","action":"continue","text":"继续"}
    );
    defer recover.deinit();
    try std.testing.expectEqualStrings("7", recover.value.sourceRunId.value);
    try std.testing.expectEqualStrings("继续", recover.value.text.?.value);
    var retry = try parseTaskRecover(
        \\{"operationId":"op-1","taskId":"3","sourceRunId":"7","action":"retry","text":null}
    );
    defer retry.deinit();
    try std.testing.expect(retry.value.text == null);
    const invalid = [_][]const u8{
        \\{"operationId":"op-1","taskId":"3","sourceRunId":"7","action":"retry","text":"Continue"},
        \\{"operationId":"op-1","taskId":"3","sourceRunId":"7","action":"retry"},
        \\{"operationId":"op-1","taskId":"3","sourceRunId":"7","action":"continue","text":null},
        \\{"operationId":"op-1","taskId":"3","sourceRunId":"7","action":"rollback","text":null},
        \\{"operationId":"op-1","taskId":"3","sourceRunId":"7","action":"continue","text":""},
        \\{"operationId":"op-1","taskId":"3","sourceRunId":"7","action":"continue","text":"  "},
        \\{"operationId":"op 1","taskId":"3","sourceRunId":"7","action":"continue","text":"Continue"},
        \\{"operationId":"op-1","taskId":"3","sourceRunId":"7","action":"continue"},
        \\{"operationId":"op-1","taskId":"3","sourceRunId":"7","action":"continue","text":"Continue","note":"x"},
        // Every field is a JSON string, never the bytes of an array.
        \\{"operationId":"op-1","taskId":[51],"sourceRunId":"7","action":"continue","text":"Continue"},
        \\{"operationId":"op-1","taskId":"3","sourceRunId":[55],"action":"continue","text":"Continue"},
        \\{"operationId":[111,112],"taskId":"3","sourceRunId":"7","action":"continue","text":"Continue"},
        \\{"operationId":"op-1","taskId":"3","sourceRunId":"7","action":"continue","text":[67,111]},
    };
    for (invalid) |payload| try std.testing.expectError(error.InvalidBridgePayload, parseTaskRecover(payload));
    var long: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer long.deinit();
    try long.writer.writeAll("{\"operationId\":\"op-1\",\"taskId\":\"3\",\"sourceRunId\":\"7\",\"action\":\"continue\",\"text\":\"");
    for (0..max_recover_text_bytes + 1) |_| try long.writer.writeByte('a');
    try long.writer.writeAll("\"}");
    try std.testing.expectError(error.InvalidBridgePayload, parseTaskRecover(long.written()));
}

test "Task model selection payload uses independent intent revision and exact source-qualified target" {
    var parsed = try parsePayload(TaskModelSelection,
        \\{"taskId":"3","expectedSelectionRevision":"0","targetModelRef":{"sourceId":"provider-b","modelId":"model"},"expectedSourceGeneration":"7","expectedCatalogGeneration":"9"}
    );
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u64, 0), try parseWireId(parsed.value.expectedSelectionRevision));
    try std.testing.expectEqualStrings("provider-b", parsed.value.targetModelRef.sourceId);
    const invalid = [_][]const u8{
        \\{"taskId":"3","expectedModel":"model","expectedExecutionGeneration":"1","targetModelRef":{"sourceId":"metask","modelId":"model"},"expectedSourceGeneration":"7","expectedCatalogGeneration":"9"}
        ,
        \\{"taskId":"3","expectedSelectionRevision":"0","targetModelRef":{"modelId":"model"},"expectedSourceGeneration":"7","expectedCatalogGeneration":"9"}
        ,
        \\{"taskId":"3","expectedSelectionRevision":"0","targetModelRef":{"sourceId":"provider-b","modelId":"model","apiKey":"forbidden"},"expectedSourceGeneration":"7","expectedCatalogGeneration":"9"}
        ,
    };
    for (invalid) |payload| try std.testing.expectError(error.InvalidBridgePayload, parsePayload(TaskModelSelection, payload));
    try std.testing.expectError(error.InvalidBridgeId, parseWireId("01"));
    try std.testing.expectError(error.InvalidBridgeId, parseWireId("18446744073709551616"));
}

test "complete model metadata incoming declarations retain capabilities and token fields" {
    var parsed = try parsePayload(ModelMetadata,
        \\{"maxInputTokens":"1000000","maxOutputTokens":"131072","capabilities":{"textInput":true,"audioInput":false,"videoInput":true,"output":{"text":true,"image":false,"audio":false,"video":false,"embedding":false}}}
    );
    defer parsed.deinit();
    try std.testing.expectEqualStrings("1000000", parsed.value.maxInputTokens.?);
    try std.testing.expectEqualStrings("131072", parsed.value.maxOutputTokens.?);
    try std.testing.expectEqual(@as(?bool, true), parsed.value.capabilities.output.text);
    inline for (.{ "{\"limits\":{}}", "{\"capabilities\":{\"output\":{\"audio\":\"true\"}}}" }) |invalid|
        try std.testing.expectError(error.InvalidBridgePayload, parsePayload(ModelMetadata, invalid));

    // A model edit sends back the declaration Host projected, unchanged.
    var projected = try parsePayload(ModelMetadata, std.mem.trimEnd(u8, @import("contract_fixture").model_metadata, "\r\n"));
    defer projected.deinit();
    const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, projected.value, .{});
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqualStrings(std.mem.trimEnd(u8, @import("contract_fixture").model_metadata, "\r\n"), encoded);
}

test "Product view request is closed and validates stable history identity" {
    var parsed = try parsePayload(ProductViewRequest,
        \\{"taskId":"7","beforeRunId":"9","runLimit":4,"management":"skills","search":false,"searchQuery":"","searchCursor":null,"receipts":[],"known":{"securityEpoch":"0","versions":{"context":"0","workspaces":"0","taskIndex":"0","taskPage":"0","historyPage":"0","management":"0","searchIndex":"0"}}}
    );
    defer parsed.deinit();
    var query_storage: [64]product_control.ViewReceiptQuery = undefined;
    const request = try parsed.value.product(&query_storage);
    try std.testing.expectEqual(@as(?u64, 7), request.task_id);
    try std.testing.expectEqual(@as(?u64, 9), request.before_run_id);
    try std.testing.expectEqual(.skills, request.management);
    const invalid = [_][]const u8{
        \\{}
        ,
        \\{"taskId":null,"beforeRunId":null,"runLimit":4,"management":"unknown"}
        ,
        \\{"taskId":null,"beforeRunId":null,"runLimit":4,"management":"none","search":false,"searchQuery":"","searchCursor":null,"receipts":[],"fields":["tasks"]}
    };
    for (invalid) |payload| try std.testing.expectError(error.InvalidBridgePayload, parsePayload(ProductViewRequest, payload));
    parsed.value.taskId = null;
    parsed.value.beforeRunId = .{ .value = 2 };
    try std.testing.expectError(error.InvalidViewRequest, parsed.value.product(&query_storage));
    parsed.value.taskId = .{ .value = 0 };
    parsed.value.beforeRunId = null;
    try std.testing.expectError(error.InvalidViewRequest, parsed.value.product(&query_storage));
}

test "snapshot request scalars reject JSON coercions and accept only canonical wire forms" {
    const valid = "{\"taskId\":\"7\",\"beforeRunId\":null,\"runLimit\":4,\"management\":\"none\",\"search\":false,\"searchQuery\":\"\",\"searchCursor\":null,\"receipts\":[],\"known\":{\"securityEpoch\":\"0\",\"versions\":{\"context\":\"0\",\"workspaces\":\"0\",\"taskIndex\":\"0\",\"taskPage\":\"0\",\"historyPage\":\"0\",\"management\":\"0\",\"searchIndex\":\"0\"}}}";
    for ([_]struct { from: []const u8, to: []const u8 }{
        .{ .from = "\"runLimit\":4", .to = "\"runLimit\":\"4\"" },
        .{ .from = "\"runLimit\":4", .to = "\"runLimit\":4.0" },
        .{ .from = "\"runLimit\":4", .to = "\"runLimit\":4e0" },
        .{ .from = "\"management\":\"none\"", .to = "\"management\":0" },
        .{ .from = "\"taskId\":\"7\"", .to = "\"taskId\":[55]" },
        .{ .from = "\"taskId\":\"7\"", .to = "\"taskId\":7" },
        .{ .from = "\"securityEpoch\":\"0\"", .to = "\"securityEpoch\":[48]" },
    }) |case| {
        const input = try std.mem.replaceOwned(u8, std.testing.allocator, valid, case.from, case.to);
        defer std.testing.allocator.free(input);
        try std.testing.expectError(error.InvalidBridgePayload, parsePayload(ProductViewRequest, input));
    }
    inline for (.{ "{\"preparingSnapshotId\":[49]}", "{\"preparingSnapshotId\":1}", "{\"preparingSnapshotId\":\"01\"}", "{\"preparingSnapshotId\":\"1\",\"extra\":true}" }) |input|
        try std.testing.expectError(error.InvalidBridgePayload, parsePayload(ProductSnapshotContinue, input));
    inline for (.{ "{\"snapshotId\":[49],\"offset\":\"0\"}", "{\"snapshotId\":\"1\",\"offset\":[48]}", "{\"snapshotId\":\"1\",\"offset\":\"+0\"}", "{\"snapshotId\":\"1\",\"offset\":\"00\"}" }) |input|
        try std.testing.expectError(error.InvalidBridgePayload, parsePayload(ProductSnapshotChunk, input));
    var continuation = try parsePayload(ProductSnapshotContinue, "{\"preparingSnapshotId\":\"1\"}");
    defer continuation.deinit();
    try std.testing.expectEqual(@as(u64, 1), continuation.value.preparingSnapshotId.value);
    var chunk = try parsePayload(ProductSnapshotChunk, "{\"snapshotId\":\"1\",\"offset\":\"0\"}");
    defer chunk.deinit();
    try std.testing.expectEqual(@as(u64, 0), chunk.value.offset.value);
}

test "Output action payloads carry one exact file target and a known action" {
    var parsed = try parsePayload(FileActionRequest,
        \\{"generation":"1","operationId":"1","target":{"kind":"output","taskId":"3","runId":"7","outputId":"03030303030303030303030303030303"},"action":"check"}
    );
    defer parsed.deinit();
    try std.testing.expectEqualDeep(
        product_control.FileTarget{ .output = .{ .task_id = 3, .run_id = 7, .id = @splat(3) } },
        parsed.value.target.value,
    );
    try std.testing.expectEqual(product_control.FileAction.check, parsed.value.action.value);
    for ([_][]const u8{ "open", "reveal", "check_current", "save" }) |action| {
        var buffer: [256]u8 = undefined;
        var other = try parsePayload(FileActionRequest, try std.fmt.bufPrint(&buffer, "{{\"generation\":\"1\",\"operationId\":\"2\",\"target\":{{\"kind\":\"workspace\",\"taskId\":\"3\",\"workspaceId\":\"2\",\"workspaceEpoch\":\"1\",\"path\":\"a.txt\"}},\"action\":\"{s}\"}}", .{action}));
        defer other.deinit();
        try std.testing.expectEqualStrings(action, @tagName(other.value.action.value));
    }
    for ([_][]const u8{ "", "00000000000000000000000000000000", "ABCDEFABCDEFABCDEFABCDEFABCDEFAB", "030303" }) |id|
        try std.testing.expectError(error.InvalidBridgeId, parseOutputId(id));
    for ([_][]const u8{
        \\{"generation":[49],"operationId":"1","target":{"kind":"output","taskId":"3","runId":"7","outputId":"03030303030303030303030303030303"},"action":"check"}
        ,
        \\{"generation":"1","operationId":"1","target":{"kind":"output","taskId":"3","runId":"7","outputId":"03030303030303030303030303030303"},"action":"shell"}
        ,
        // Registration is not an action on a file identity.
        \\{"generation":"1","operationId":"1","target":{"kind":"output","taskId":"3","runId":"7","outputId":"03030303030303030303030303030303"},"action":"register"}
        ,
        \\{"generation":"1","operationId":"1","target":{"kind":"output","taskId":"3","runId":"7","outputId":"03030303030303030303030303030303"},"action":"check","path":"C:/secret"}
        ,
        \\{"generation":"1","operationId":"1","target":{"kind":"output","taskId":"3","runId":"7","outputId":"00000000000000000000000000000000"},"action":"check"}
        ,
        \\{"generation":"1","operationId":"1","target":{"kind":"output","taskId":"0","runId":"7","outputId":"03030303030303030303030303030303"},"action":"check"}
        ,
        \\{"generation":"1","operationId":"1","target":{"kind":"output","taskId":"3","runId":"7","outputId":"03030303030303030303030303030303","path":"a"},"action":"check"}
        ,
        \\{"generation":"1","operationId":"1","action":"check"}
        ,
        // The shape this command replaced.
        \\{"generation":"1","operationId":"1","taskId":"3","runId":"7","outputId":"03030303030303030303030303030303","action":"check"}
        ,
    }) |invalid| try std.testing.expectError(error.InvalidBridgePayload, parsePayload(FileActionRequest, invalid));
}

test "Output registration payload names only its recorded change" {
    var parsed = try parsePayload(OutputRegisterRequest,
        \\{"generation":"1","operationId":"2","taskId":"3","runId":"7","changeId":"change-3-1-1"}
    );
    defer parsed.deinit();
    try std.testing.expectEqualStrings("change-3-1-1", parsed.value.changeId.value);
    for ([_][]const u8{
        \\{"generation":"1","operationId":"2","taskId":"3","runId":"7"}
        ,
        \\{"generation":"1","operationId":"2","taskId":"3","runId":"7","changeId":null}
        ,
        \\{"generation":"1","operationId":"2","taskId":"3","runId":"7","changeId":"change-3-1-1","action":"register"}
        ,
        \\{"generation":"1","operationId":"2","taskId":"3","runId":"7","changeId":"change-3-1-1","path":"a.txt"}
        ,
    }) |invalid| try std.testing.expectError(error.InvalidBridgePayload, parsePayload(OutputRegisterRequest, invalid));
}

test "Skill import payloads accept only typed target and exact preparation confirmation" {
    var choice = try parsePayload(SkillImportChoice, "{\"kind\":\"directory\",\"target\":{\"kind\":\"personal\",\"workspaceId\":null,\"expectedWorkspaceEpoch\":null,\"installId\":null}}");
    defer choice.deinit();
    try std.testing.expectEqualStrings("personal", choice.value.target.kind);
    var confirmation = try parsePayload(SkillInstall, "{\"previewId\":\"7\",\"preparationRevision\":\"2\",\"confirmation\":\"update\"}");
    defer confirmation.deinit();
    try std.testing.expectEqualStrings("2", confirmation.value.preparationRevision);
    for ([_][]const u8{
        "{\"previewId\":\"7\",\"scope\":\"personal\",\"workspaceId\":null,\"expectedWorkspaceEpoch\":null,\"allowReplace\":true}",
        "{\"previewId\":\"7\",\"preparationRevision\":\"2\",\"confirmation\":\"update\",\"sourcePath\":\"/tmp/source\"}",
        "{\"previewId\":\"7\",\"preparationRevision\":2,\"confirmation\":\"update\"}",
    }) |payload| try std.testing.expectError(error.InvalidBridgePayload, parsePayload(SkillInstall, payload));
}

test "attachment reference sources reject draft tokens, extra fields and raw paths" {
    for ([_][]const u8{
        "{\"kind\":\"message_file\",\"attachment\":{\"kind\":\"draftAttachment\",\"token\":\"private\"}}",
        "{\"kind\":\"workspace_file\",\"target\":{\"kind\":\"workspace\",\"taskId\":\"1\",\"workspaceId\":\"2\",\"workspaceEpoch\":\"1\",\"path\":\"report.txt\"},\"files\":null}",
        "{\"kind\":\"workspace_file\",\"paths\":[\"report.txt\"]}",
    }) |source| {
        var buffer: [400]u8 = undefined;
        const payload = try std.fmt.bufPrint(&buffer, "{{\"generation\":\"1\",\"batchId\":\"1\",\"source\":{s}}}", .{source});
        try std.testing.expectError(error.InvalidBridgePayload, parsePayload(AttachmentAddBegin, payload));
    }
}

test "attachment remainingFiles is optional and accepts only JSON u32 integer literals" {
    var old = try parsePayload(AttachmentAddBegin, "{\"generation\":\"1\",\"batchId\":\"2\",\"source\":{\"kind\":\"picker\"}}");
    defer old.deinit();
    try std.testing.expectEqual(product_control.max_attachment_batch_files, old.value.remainingFiles.value);
    for ([_][]const u8{ "0", "1", "8", "4294967295" }) |value| {
        var buffer: [256]u8 = undefined;
        const input = try std.fmt.bufPrint(&buffer, "{{\"generation\":\"1\",\"batchId\":\"2\",\"remainingFiles\":{s},\"source\":{{\"kind\":\"picker\"}}}}", .{value});
        var parsed = try parsePayload(AttachmentAddBegin, input);
        defer parsed.deinit();
        try std.testing.expectEqual(try std.fmt.parseInt(u32, value, 10), parsed.value.remainingFiles.value);
    }
    for ([_][]const u8{ "null", "-1", "1.0", "1e0", "\"1\"", "true", "4294967296" }) |value| {
        var buffer: [256]u8 = undefined;
        const input = try std.fmt.bufPrint(&buffer, "{{\"generation\":\"1\",\"batchId\":\"2\",\"remainingFiles\":{s},\"source\":{{\"kind\":\"picker\"}}}}", .{value});
        try std.testing.expectError(error.InvalidBridgePayload, parsePayload(AttachmentAddBegin, input));
    }
}

test "calendar Bridge recurrence validates every frequency and rejects malformed fields" {
    for (std.enums.values(product_control.ScheduledTaskCalendarFrequency)) |frequency| {
        var buffer: [256]u8 = undefined;
        const bytes = try std.fmt.bufPrint(&buffer, "{{\"kind\":\"calendar\",\"startAtUnixSeconds\":\"1700000000\",\"timezone\":\"America/New_York\",\"frequency\":\"{s}\"}}", .{@tagName(frequency)});
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(frequency, (try parseScheduledTaskRecurrence(parsed.value)).absolute.calendar.frequency);
    }
    for ([_][]const u8{
        "{\"kind\":\"calendar\",\"startAtUnixSeconds\":\"1700000000\",\"timezone\":\"Unknown/Zone\",\"frequency\":\"daily\"}",
        "{\"kind\":\"calendar\",\"startAtUnixSeconds\":\"253402300800\",\"timezone\":\"UTC\",\"frequency\":\"daily\"}",
        "{\"kind\":\"calendar\",\"startAtUnixSeconds\":\"1700000000\",\"timezone\":\"UTC\",\"frequency\":\"unknown\"}",
        "{\"kind\":\"calendar\",\"startAtUnixSeconds\":\"1700000000\",\"timezone\":\"UTC\",\"frequency\":\"daily\",\"everySeconds\":\"86400\"}",
    }) |bytes| {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidBridgePayload, parseScheduledTaskRecurrence(parsed.value));
    }
}

test "calendar Bridge accepts ordered day selections and rejects malformed sets" {
    var valid = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"kind":"calendar","startAtUnixSeconds":"1793606400","timezone":"UTC","frequency":"weekly","days":[1,3,7]}
    , .{});
    defer valid.deinit();
    try std.testing.expectEqual(@as(u32, 69), (try parseScheduledTaskRecurrence(valid.value)).absolute.calendar.days);
    for ([_][]const u8{ "[]", "[0]", "[8]", "[1,1]", "[2,1]", "[1.5]", "[\"1\"]", "null" }) |days| {
        var buffer: [256]u8 = undefined;
        const json = try std.fmt.bufPrint(&buffer, "{{\"kind\":\"calendar\",\"startAtUnixSeconds\":\"1793606400\",\"timezone\":\"UTC\",\"frequency\":\"weekly\",\"days\":{s}}}", .{days});
        var invalid = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
        defer invalid.deinit();
        try std.testing.expectError(error.InvalidBridgePayload, parseScheduledTaskRecurrence(invalid.value));
    }
}
