//! The Task protocol (docs/plans/product-owner-architecture.md §1.2).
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

const agent = @import("metawork_agent_contract");
const models_contract = @import("metawork_product_models_contract");
const product_skill = @import("metawork_product_skill");
const task_state = @import("product_task_state");
const task_attachment = @import("product_task_attachment");
const task_recovery = @import("product_task_recovery");
const task_view = @import("product_task_view");
const product_instructions = @import("metawork_product_instructions").source;

pub const Unit = enum { input, continuation, approval, model_intent, recovery, deletion, initial_catalog };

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
    prepare_skills: SkillStep,
    prepare_mcp_reference: McpMembership,
    resolve_binding: BindingRequest,
    gather_run_resources: RunResourceRequest,
    persist: Persist,
    /// Transitional (PR 2b removes it): the restore a queued message or a
    /// continuation asks for goes through today's restore entry unchanged.
    restore_legacy: RestoreLegacy,
};

pub const Outcome = union(enum) {
    skills: SkillStepResult,
    mcp: McpReferenceResult,
    binding: BindingResult,
    run_resources: RunResourcesResult,
    persist: PersistResult,
    restore_legacy: RestoreLegacyResult,
};

/// What `settle` hands back to Control: what changed, and the leaf effects
/// Control executes after it. `effects` stays valid until the next `settle`.
pub const Settled = struct {
    changes: DurableChanges = .{},
    published: bool = false,
    /// The unit ended in a wait, or an explicit command's admission ended:
    /// this Task's pass is done.
    pass_done: bool = false,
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
    /// Preserved history could not be redacted with a new credential.
    history_write_failed,
    /// A Run that could not be queued left its reserved record terminal:
    /// history takes it now, as the failed submission it is.
    commit_history_now,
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
    /// The Skill catalog of the Task's Workspace, as Skill answers it.
    workspace_catalog: WorkspaceCatalog,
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
    automatic_owner_exact: bool,
    runtime_admission: task_recovery.RuntimeAdmission,
    authority_stable: bool,
    model_selection_availability: task_view.ModelSelectionAvailability,
    model_rebind_required: bool = false,
    /// What a Metask use may do now, for a Task that uses Metask. Null when
    /// no Account governs the use.
    metask_gate: ?MetaskGate = null,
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
};

pub const RestoreLegacy = union(enum) {
    /// Today's user restore entry, for a queued message.
    conversation,
    /// Today's rebind entry, with the candidate the binding need produced.
    rebind: struct {
        candidate: models_contract.OwnedSourceCandidate,
        continuation_source_id: ?u64,
    },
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
    video: *?task_state.OwnedVideoExecution,
    delivery: *?task_state.OwnedFileDelivery,
    instructions: *const product_instructions.Preparation,
    reasoning_effort: ?models_contract.ReasoningEffort,
    /// The command's input, when the need asked for it.
    command_input: ?task_state.RunInput = null,
    /// Accepting the command's attachment batch cannot be undone.
    command_input_irreversible: bool = false,
};

/// What every Task scrubbed of the credentials Control registered while it
/// executed a need (`Runtime.noteCredentialsLearned`).
pub const CredentialsScrubbed = struct {
    /// A projection was rewritten or dropped: what is shown changed.
    rewrote: bool = false,
    /// A preserved history record could not be rewritten.
    history_write_failed: bool = false,
};

pub const PersistResult = union(enum) {
    committed,
    /// The writer's own refusal.
    failed: anyerror,
};

pub const RestoreLegacyResult = union(enum) {
    started,
    /// The restore entry's error as it returned it.
    refused: anyerror,
};
