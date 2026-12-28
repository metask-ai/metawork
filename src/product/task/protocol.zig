//! The Task protocol (docs/product-architecture.md §1.1).
//!
//! Task returns what it needs from other owners (`Step.need`); Control
//! executes it and hands back only what happened (`Outcome`); what that
//! means for the unit (wait, fail, go on) is decided in Task's policy
//! (`policy.dispose`). Every transition of Task's own state happens in Task,
//! in `step` or `settle`, with the leaf capabilities it is lent for the call.
//!
//! Pure types: nothing here names Control, the Agent Runtime or any other
//! Runtime. An outcome only reaches types its fact's owner declares (Models,
//! Account, Agent, MCP, Skill, Workspace, the history writer) or the neutral
//! facts below; Task's decision vocabulary never appears in one (G7).

const std = @import("std");
const agent = @import("metawork_agent_contract");
const models_contract = @import("metawork_product_models_contract");
const product_skill = @import("metawork_product_skill");
const checkpoint_record = @import("product_task_checkpoint_record");
const task_state = @import("product_task_state");
const task_attachment = @import("product_task_attachment");
const task_recovery = @import("product_task_recovery");
const recovery_job = @import("product_task_recovery_job");
const task_persistence = @import("product_task_persistence");
const task_view = @import("product_task_view");
const product_instructions = @import("metawork_product_instructions").source;

pub const Unit = enum { input, continuation, approval, model_intent, recovery, deletion, credential_retirement, initial_catalog };

/// The identity of one need. When the binding epoch or the unit has moved
/// on, `settle` only releases what the outcome carries.
pub const Ticket = struct { task_id: u64, unit: Unit, binding_epoch: u64, serial: u64 };

/// What a transition changed that history keeps. S9 adds which records.
pub const DurableChanges = struct { durable: bool = false };

pub const Progress = struct {
    changes: DurableChanges = .{},
    /// The unit stops for this pass, as the queue did after a refused
    /// receipt: stepping again now would only repeat it.
    pass_done: bool = false,
    /// What a deletion's step did, for the deletion pass's report.
    removal: RemovalReport = .{},
};

pub const Step = union(enum) {
    /// Every unit of this Task has ended or waits; nothing to do now.
    idle,
    /// Task made a transition of its own. Always published.
    progressed: Progress,
    /// Task needs work only another owner can do. The unit waits on the
    /// ticket; nothing Task holds is lent with it.
    need: Need,
};

pub const Need = struct { ticket: Ticket, work: Work };

pub const Work = union(enum) {
    prepare_turn_start: TurnStartRequest,
    prepare_skills: SkillStep,
    prepare_mcp_reference: McpMembership,
    resolve_binding: BindingRequest,
    gather_run_resources: RunResourceRequest,
    /// What a restore takes from other owners before Task starts it: the
    /// Workspace binding, the narrowed capability filters and an execution
    /// generation.
    gather_restore_inputs: RestoreRequest,
    persist: Persist,
    /// The history write without the record of a Task whose deletion has
    /// released everything it held, with what of the Workspace and Skill
    /// goes with it (an Automatic Workspace the Task owned).
    commit_removal: Removal,
    /// The history write that says a Task with a shared copy is being
    /// deleted, before that copy is.
    commit_deletion_mark,
    /// A Task's retired credential, still known: Schedule prepares to let it
    /// go and every projection outside Task is scrubbed of it. Task scrubs
    /// its own and releases it in `settle`, only then.
    retire_credential: RetiringCredential,
    /// An Automatic Task's first catalog: Skill's query, or the ready catalog.
    prepare_initial_catalog: InitialCatalogStep,
};

pub const Outcome = union(enum) {
    turn_start: TurnStartResult,
    skills: SkillStepResult,
    mcp: McpReferenceResult,
    binding: BindingResult,
    run_resources: RunResourcesResult,
    restore_inputs: RestoreInputsResult,
    persist: PersistResult,
    removal: RemovalResult,
    deletion_mark: RemovalResult,
    retirement: RetirementResult,
    initial_catalog: InitialCatalogResult,
};

/// What `settle` hands back to Control: what changed, and the leaf effects
/// Control executes after it. `effects` stays valid until the next `settle`.
pub const Settled = struct {
    changes: DurableChanges = .{},
    published: bool = false,
    /// The unit ended in a wait, or an explicit command's admission ended:
    /// this Task's pass is done.
    pass_done: bool = false,
    /// What a deletion's settle did, for the deletion pass's report.
    removal: RemovalReport = .{},
    effects: []const LeafEffect = &.{},
};

/// Effects Control executes for Task after `settle`. None of them comes back
/// to Task.
pub const LeafEffect = union(enum) {
    /// Install the MCP reference Control prepared for this Task's need.
    install_mcp_reference,
    /// The Session took no MCP selection: install none.
    install_no_mcp_reference,
    /// Drop the MCP reference Control prepared for this Task's need.
    discard_mcp_reference,
    /// MCP counts this Task's next Run as started.
    mark_mcp_run_starting,
    /// Core refused the selection as stale: MCP refreshes its catalog.
    recover_expired_mcp_catalog,
    /// A Skill catalog replaced the Task's pinned one: the replaced one's
    /// projection bytes are released and the replacement's are charged.
    catalog_installed: CatalogInstalled,
    /// The Run started: the Workspace order Control prepared for it is
    /// committed and what it lent the Run is released.
    commit_run_resources,
    /// No Run started: the Workspace order is rolled back if it is still
    /// prepared, a borrowed attachment batch is returned, and the rest
    /// is released.
    release_run_resources,
    /// A Run that could not be queued left its reserved record terminal:
    /// history takes it now, as the failed submission it is.
    commit_history_now,
    /// A deleted Task's record is gone from history and memory: MCP releases
    /// the reference it held for the Task, and its draft and what AgentCore
    /// kept for its Session are removed.
    task_removed: RemovedTask,
    /// The deleted Task's checkpoint, file change and attachment blobs are
    /// removed: they belong to this history.
    delete_task_storage,
    /// Task scrubbed its projections and preserved history of a retired
    /// credential and released it: what was shown is revoked when anything
    /// was rewritten, and the history store learns the set without it.
    credential_retired: CredentialRetired,
};

pub const RemovedTask = struct {
    /// The Session its checkpoint named, while that is a Session's id.
    session_id: ?checkpoint_record.SessionId,
};

// ---------------------------------------------------------------- facts

/// What Control observes for one Task before each `step`, by value. The
/// projection reads the same observation, so what the window offers and
/// what a command accepts cannot disagree.
pub const TaskFacts = struct {
    shutting_down: bool,
    /// The observation recovery and the projection already share.
    authority: ProjectionAuthority,
    /// Models and Account facts for the Task's binding plan.
    binding: ?BindingFacts,
    /// The Task's own Workspace and epoch, as Workspace answers a Run.
    workspace: WorkspaceRun,
    /// The history writer cannot take this Task's work now.
    history_blocked: bool,
    /// MCP is applying its configuration, or holds restores back for it.
    mcp_applying: bool = false,
    /// The history writer lets a Session be detached for a checkpoint now.
    checkpoint_detach_open: bool,
    /// The Skill catalog of the Task's Workspace, as Skill answers it.
    workspace_catalog: WorkspaceCatalog,
    /// What a deletion waits on outside Task.
    removal: RemovalFacts = .{},
    /// A permission review or an automatic title of this Task is in one of
    /// Control's job lanes: a retired credential it may carry is not
    /// released.
    auxiliary_call_pending: bool = false,
    /// An Automatic Task's first catalog, in Control's initial-catalog pass.
    initial_catalog: ?InitialCatalogFacts = null,
};

/// What the Workspace and Skill say of an Automatic Task's first catalog.
pub const InitialCatalogFacts = struct {
    scope: CatalogScope,
    /// Product Control has a user home to read Skills from.
    home: bool,
    /// The Workspace is available.
    workspace_available: bool,
    /// What Skill says of the Workspace's catalog now.
    catalog: enum { loading, ready, unavailable },
};

pub const RemovalFacts = struct {
    /// Skill's catalog job for the Task's Automatic Workspace and the file
    /// change lane's jobs for the Task have drained.
    quiescent: bool = false,
    /// The checkpoint store can still cancel what a deletion waits on.
    checkpoint_store_available: bool = false,
};

pub const WorkspaceCatalog = union(enum) {
    projection: product_skill.catalog.CatalogProjection,
    /// Workspace's or Skill's own refusal.
    refused: anyerror,
};

pub const WorkspaceRun = union(enum) {
    available,
    /// Workspace's own refusal.
    refused: anyerror,
};

pub const ProjectionAuthorityQuery = struct {
    task_id: u64,
    workspace_id: u64,
    workspace_epoch: u64,
    workspace_root: []const u8,
    execution_generation: u64,
    execution_protocol: task_state.Protocol,
    execution_model: []const u8,
    runtime_attached: bool,
};

pub const ProjectionAuthority = struct {
    shutting_down: bool,
    task_persistence_ready: bool,
    checkpoint_store_ready: bool,
    execution_admission: task_recovery.ExecutionAdmission,
    workspace_identity_exact: bool,
    workspace_root: task_view.RootKind = .chosen,
    automatic_owner_exact: bool,
    /// What the Agent answers about one more Session for this Task. Whether
    /// that is enough is Task's to decide.
    restore_capacity: RestoreCapacity,
    authority_stable: bool,
    model_selection_availability: task_view.ModelSelectionAvailability,
    /// For the projection: the effort of the Task's next Run, null when its
    /// model offers none.
    reasoning_effort: ?models_contract.ReasoningEffort = null,
    model_rebind_required: bool = false,
    /// What a Metask use may do now, for a Task that uses Metask. Null when
    /// no Account governs the use.
    metask_gate: ?MetaskGate = null,
};

/// The Agent's answer about restoring one more Session for a Task now.
pub const RestoreCapacity = struct {
    /// Counting the route the Task's own rebind would release.
    admission: Admission,
    /// With capacity reached: releasing the idle Session the Task
    /// collection would yield (`idleReleaseRouteId`) makes room.
    releasable: bool = false,

    pub const Admission = enum { available, mcp_busy, capacity_reached, unavailable };
};

/// One Account sample and the Models answer for the account it follows:
/// the pair of facts, not what they mean for a message (Task decides).
pub const MetaskGate = union(enum) {
    ready: u64,
    account_wait: u64,
    catalog_loading,
    catalog_failed,
    stop,
    /// Models follows no account although Account has one: only for the
    /// instant between an Account commit and the Models follow.
    absent,
};

/// What Control observed for one binding plan. None of it is a credential.
pub const BindingFacts = struct {
    authorized: bool = true,
    /// Account's current generation; zero when no Account governs the use.
    credential_generation: u64 = 0,
    target: ?models_contract.TargetFacts = null,
    /// The installed binding may go on without resolving its target.
    installed_available: bool = false,
};

// ---------------------------------------------------------------- work

pub const TurnStartIdentity = union(enum) {
    queued: struct { bytes: [64]u8, len: u8 },
    continuation: u64,
    command,
};

/// A by-value request. The Task lends neither its input record nor an
/// attachment slice to the asynchronous reader.
pub const TurnStartRequest = struct {
    workspace_id: u64,
    workspace_epoch: u64,
    binding_epoch: u64,
    unattended: bool,
    identity: TurnStartIdentity,
    references: [agent.multimodal_input_limits.max_parts]u64 = @splat(0),
    reference_count: u8 = 0,
};

pub const TurnStartResult = union(enum) { ready, pending, missing_reference, refused: anyerror };

pub const CatalogScope = struct { workspace_id: u64, workspace_epoch: u64 };

/// One step of a Run's Skill catalog preparation.
pub const SkillStep = union(enum) {
    start: CatalogScope,
    restart: CatalogScope,
    poll: struct { scope: CatalogScope, generation: u64 },
    /// Put the prepared catalog in place of the Task's pinned one.
    install: CatalogScope,
};

/// What the Task's Session holds of MCP; Control compares it with the
/// membership a Run would take now.
pub const McpMembership = struct { held_digest: ?[32]u8 };

/// The candidate for the Task's committed intent.
pub const BindingRequest = struct {};

pub const RunResourceRequest = struct {
    workspace_id: u64,
    workspace_epoch: u64,
    /// The Run may produce video: only an interactive Task's.
    video: bool,
    /// The command's own input, which Control borrows for this Run.
    command_input: bool,
};

pub const Persist = enum {
    /// The Run's reserved record, before the Run is submitted.
    projection_before_submit,
    /// A restore's confirmed write: a rebind's baseline, or the adoption of
    /// a candidate's binding. Its outcome when unknown is frozen until a
    /// readback decides it (§1.5, `restore_adoption`).
    restore_adoption,
    /// An approval change's confirmed write of its baseline or its new
    /// mode, captured by the writer and queued by Task on its approval lane.
    /// Its outcome when unknown is frozen until a readback decides it (§1.5).
    approval_confirmation,
};

pub const Removal = struct { workspace_id: u64 };

/// A credential Task holds no more, borrowed until `settle`.
pub const RetiringCredential = struct { value: []const u8 };

pub const RestoreRequest = union(enum) {
    /// A restore's start.
    admit: RestoreAdmit,
    /// A running restore's result is about to be taken: what the Workspace,
    /// Models, Account and the capability filters say now.
    recheck: RestoreRecheck,
};

/// What a restore's start asks of other owners. Its owned values go to
/// Control and come back in `RestoreInputs`; on a refusal Control releases
/// them.
pub const RestoreAdmit = struct {
    /// The candidate the binding need resolved for the Task's intent.
    candidate: models_contract.OwnedSourceCandidate,
    /// What the Session restores with, as Task captured it. Null when there
    /// is nothing to narrow.
    captured: ?agent.SessionRestoreInputs,
    workspace_id: u64,
    workspace_epoch: u64,
    /// The new execution generation follows this one.
    source_execution_generation: u64,
    /// A queued message's restore asks MCP again whether it holds restores
    /// back (D3): what it answers there is MCP's own refusal.
    recheck_mcp: bool,
};

// ---------------------------------------------------------------- outcomes

pub const SkillStepResult = union(enum) {
    started: u64,
    restarted: u64,
    pending,
    stale,
    ready,
    unavailable,
    install: CatalogOffer,
    /// Skill's or Workspace's own refusal.
    refused: anyerror,
};

/// The Workspace's current Skill catalog, offered to a Task: Skill's
/// snapshot and lease, with the grants and projection budget Control gives
/// it. Lent for `settle`. Whether the Task already holds it, and the copy it
/// keeps when it does not, are the Task's.
pub const CatalogOffer = struct {
    snapshot: *const product_skill.catalog.Snapshot,
    lease: *agent.CatalogLease,
    granted_skill_ids: []const []const u8,
    limits: product_skill.catalog.Limits,
    available_projection_bytes: usize,
};

pub const CatalogInstalled = struct { released_bytes: usize, charged_bytes: usize };

pub const McpReferenceResult = union(enum) {
    /// The Session already holds what a Run would take now.
    unchanged: task_attachment.McpAuthority,
    /// Control holds a prepared reference for this selection.
    replace: struct {
        selection: ?*const agent.McpSelection,
        digest: [32]u8,
        authority: task_attachment.McpAuthority,
        /// The replacement drops a member the user no longer configures.
        removes: bool,
        /// The membership of no MCP tool.
        empty_digest: [32]u8,
    },
    /// MCP's own refusal.
    refused: anyerror,
};

pub const BindingResult = union(enum) {
    candidate: struct {
        /// Task takes it.
        value: models_contract.OwnedSourceCandidate,
    },
    /// Models' or Account's own refusal.
    refused: anyerror,
};

pub const RunResourcesResult = union(enum) {
    ready: RunResources,
    /// The owner's own refusal (Workspace, Attachment, Skill, instructions).
    refused: anyerror,
};

/// What a Run borrows from other owners. Control keeps it until Task's
/// `commit_run_resources` or `release_run_resources`; the pointers stay
/// valid until then. The Workspace order, the file readers and the
/// attachment acceptance come with `settle` as leaf capabilities.
pub const RunResources = struct {
    image: *?task_state.OwnedImageExecution,
    video: *?task_state.OwnedMediaJobExecution,
    audio: *?task_state.OwnedMediaJobExecution,
    delivery: *?task_state.OwnedFileDelivery,
    instructions: *const product_instructions.Preparation,
    /// The memory the Run is to carry; null for none.
    memory: ?*const task_state.MemoryPreparation = null,
    reasoning_effort: ?models_contract.ReasoningEffort,
    /// The command's input, when the need asked for it.
    command_input: ?task_state.RunInput = null,
    /// Accepting the command's attachment batch cannot be undone.
    command_input_irreversible: bool = false,
};

/// Credentials every Task scrubs itself of: values lent for the call, or
/// another owner's own read-only walk over the values it holds.
pub const LearnedCredentials = union(enum) {
    values: []const []const u8,
    source: CredentialSource,
};

/// Another owner's walk over the credentials it holds (Account's tokens),
/// each value lent for the visit only. Task visits with its own scrub.
pub const CredentialSource = struct {
    context: *anyopaque,
    visit_fn: *const fn (*anyopaque, *anyopaque, *const fn (*anyopaque, []const u8) std.mem.Allocator.Error!void) std.mem.Allocator.Error!void,
};

/// What every Task scrubbed of the credentials Control registered while it
/// executed a need (`Runtime.noteCredentialsLearned`).
pub const CredentialsScrubbed = struct {
    /// A projection was rewritten or dropped: what is shown changed.
    rewrote: bool = false,
    /// A preserved history record could not be rewritten.
    history_write_failed: bool = false,
};

/// The history writer's own facts about a removal's write.
pub const RemovalResult = enum {
    committed,
    failed,
    outcome_unknown,
    /// The writer cannot take a required write now; nothing was written.
    writer_busy,
};

/// What a deletion step or settle reports to the deletion pass.
pub const RemovalReport = struct {
    /// A person sees something new.
    changed: bool = false,
    failed: ?RemovalFailure = null,
};

pub const RemovalFailure = struct {
    task_id: u64,
    /// Null when the Session could not be released.
    write: ?enum { failed, outcome_unknown } = null,
    /// Why the Session could not be released.
    err: ?anyerror = null,
};

/// One step of an Automatic Task's first catalog.
pub const InitialCatalogStep = union(enum) {
    /// Let Skill query the Workspace and start its catalog.
    begin: CatalogScope,
    /// Offer the ready catalog for the Task to install.
    install: CatalogScope,
};

pub const InitialCatalogResult = union(enum) {
    begun,
    install: CatalogOffer,
    /// Skill's or Workspace's own refusal.
    refused: anyerror,
};

pub const RetirementResult = union(enum) {
    /// Schedule cannot let the credential go yet: it stays held, scrubbed of
    /// nothing, and is asked again on a later pass.
    deferred,
    /// Schedule prepared and every projection outside Task was scrubbed.
    scrubbed_outside_task: ScrubbedOutsideTask,
};

/// Control's report that Schedule let a retired credential go and every
/// projection outside Task was scrubbed of it.
pub const ScrubbedOutsideTask = struct {
    /// A projection outside Task was rewritten.
    rewrote: bool,
};

pub const CredentialRetired = struct {
    /// A projection was rewritten, in Task or outside it.
    rewrote: bool,
    /// A preserved history record could not be rewritten.
    history_write_failed: bool,
};

pub const PersistResult = union(enum) {
    committed,
    /// The writer's own refusal.
    failed: anyerror,
    /// The writer cannot take a confirmed write now: it is busy, or the
    /// approval lane is full.
    writer_busy,
    /// The writer's capture for a restore's confirmed write, which Task
    /// queues on its approval lane. Owned.
    capture: task_persistence.OwnedCandidate,
};

/// What a running restore's result is checked against.
pub const RestoreRecheck = struct {
    workspace_id: u64,
    workspace_epoch: u64,
    /// Ask Account and Models about the intent's target at the generations
    /// the job resolved, with the job's protocol. Not in the original
    /// configuration's restore, nor a restore without a rebind.
    check_target: bool = false,
    target_source_generation: u64 = 0,
    target_catalog_generation: u64 = 0,
    target_protocol: models_contract.Protocol = .anthropic_messages,
    /// The job's provider is Metask, which Account must admit now.
    metask_provider: bool,
    /// Narrow the capability filters again from what the job captured: it
    /// keeps some.
    filters: bool = false,
    /// A copy of the Skill inputs the job captured, handed to Control, which
    /// releases it. Null when none were captured or no copy could be made
    /// (`copy_failed`, and the filters cannot be narrowed now).
    captured_skill: ?*agent.SkillRestoreInputs = null,
    copy_failed: bool = false,
};

pub const RestoreInputsResult = union(enum) {
    ready: RestoreInputs,
    checked: RestoreAuthority,
    /// The owner's own refusal (Workspace, Models, Account, Skill, MCP,
    /// Agent). Control released what the request handed it.
    refused: anyerror,
};

/// What a restore starts with. The slices are lent for `settle`.
pub const RestoreInputs = struct {
    candidate: models_contract.OwnedSourceCandidate,
    /// The captured inputs and the filters Control narrowed from them.
    capabilities: ?recovery_job.RestoreCapabilities,
    workspace: RestoreWorkspace,
    canonical_user_home: []const u8,
    execution_generation: u64,
    /// The intent's authority in Models when Control resolved it.
    authority: IntentAuthority,
};

/// What the owners say about a running restore now. The slice is lent for
/// `settle`; the filters are Task's to keep or release.
pub const RestoreAuthority = struct {
    shutting_down: bool,
    workspace: struct {
        canonical_root: []const u8,
        kind: enum { manual, automatic },
        identity_exact: bool,
        automatic_owner_exact: bool,
    },
    /// Account and Models still answer for the intent's target as the job
    /// resolved it. Null when not asked.
    target_current: ?bool,
    /// Account admits the job's provider now.
    provider_authorized: bool,
    filters: ?union(enum) { ready: RestoreFilters, unavailable },
};

/// Capability filters narrowed from what a restore captured: owned.
pub const RestoreFilters = struct {
    skill: ?*agent.SkillRestoreInputs,
    mcp: ?*agent.McpSelection,
    mcp_catalog_generation: ?u64,
};

pub const RestoreWorkspace = struct {
    id: u64,
    canonical_root: []const u8,
    trust: enum { explicitly_trusted, temporary },
    kind: enum { manual, automatic },
};

pub const IntentAuthority = struct {
    source_id: []const u8,
    selection_revision: u64,
    catalog_generation: u64,
};
