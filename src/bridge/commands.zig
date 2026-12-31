//! Exact Renderer Bridge command identities.

const std = @import("std");

pub const contract_id = "metawork.renderer-bridge";
pub const contract_revision: u32 = 1;

pub const ping = "metawork.smoke.ping";
pub const ping_ack = "metawork.smoke.eventAck";
pub const connect = "metawork.events.connect";
pub const disconnect = "metawork.events.disconnect";
pub const window_chrome_connect = "metawork.host.windowChrome.connect";
pub const window_chrome_refresh = "metawork.host.windowChrome.refresh";
pub const window_chrome_control = "metawork.host.windowChrome.control";
pub const window_chrome_disconnect = "metawork.host.windowChrome.disconnect";
pub const open_external_link = "metawork.host.links.openExternal";
pub const web_page_open = "metawork.host.webPages.open";
pub const web_page_open_file = "metawork.host.webPages.openFile";
pub const web_page_place = "metawork.host.webPages.place";
pub const web_page_act = "metawork.host.webPages.act";
pub const web_page_close = "metawork.host.webPages.close";
pub const register_notification_text = "metawork.host.notifications.registerText";
pub const inbox_retry = "metawork.inbox.retry";
pub const inbox_load_earlier = "metawork.inbox.loadEarlier";
pub const inbox_mark_read = "metawork.inbox.markRead";
pub const inbox_read_conversation = "metawork.inbox.readConversation";
pub const inbox_read_task = "metawork.inbox.readTask";
pub const inbox_open_file = "metawork.inbox.openFile";
pub const inbox_send = "metawork.inbox.send";
pub const inbox_list_people = "metawork.inbox.listPeople";
pub const knowledge_start = "metawork.knowledge.start";
pub const knowledge_list_spaces = "metawork.knowledge.listSpaces";
pub const knowledge_read_measures = "metawork.knowledge.readMeasures";
pub const knowledge_list_files = "metawork.knowledge.listFiles";
pub const knowledge_read_file = "metawork.knowledge.readFile";
pub const knowledge_create = "metawork.knowledge.create";
pub const knowledge_edit = "metawork.knowledge.edit";
pub const knowledge_remove = "metawork.knowledge.remove";
pub const knowledge_remove_material = "metawork.knowledge.removeMaterial";
pub const knowledge_pick_materials = "metawork.knowledge.pickMaterials";
pub const knowledge_begin_upload = "metawork.knowledge.beginUpload";
pub const knowledge_read_upload = "metawork.knowledge.readUpload";
pub const knowledge_stop_upload = "metawork.knowledge.stopUpload";
pub const report_renderer_error = "metawork.renderer.reportError";
pub const feedback_submit = "metawork.feedback.submit";
pub const feedback_describe = "metawork.feedback.describe";
pub const feedback_stage = "metawork.feedback.stage";
pub const settings_describe = "metawork.settings.describe";
pub const settings_update = "metawork.settings.update";
pub const settings_import_legacy = "metawork.settings.importLegacy";
pub const config_recovery_describe = "metawork.configRecovery.describe";
pub const config_recovery_acknowledge = "metawork.configRecovery.acknowledge";
pub const drafts_describe = "metawork.drafts.describe";
pub const drafts_read = "metawork.drafts.read";
pub const drafts_write = "metawork.drafts.write";
pub const drafts_import_legacy = "metawork.drafts.importLegacy";
/// Transition T4: the old credentials the identity migration left for the user.
pub const identity_legacy_credentials = "metawork.identity.legacyCredentials";
pub const add_project = "metawork.workspaces.addProject";
pub const choose_workspace = "metawork.workspaces.choose";
pub const open_workspace = "metawork.workspaces.open";
pub const remove_workspace = "metawork.workspaces.remove";
pub const remove_project = "metawork.workspaces.removeProject";
pub const set_project_pinned = "metawork.workspaces.setProjectPinned";
pub const choose_automatic_workspace_root = "metawork.workspaces.chooseAutomaticRoot";
pub const reset_automatic_workspace_root = "metawork.workspaces.resetAutomaticRoot";
pub const retry_automatic_workspace_root = "metawork.workspaces.retryAutomaticRoot";
pub const read_global_instructions = "metawork.instructions.readGlobal";
pub const save_global_instructions = "metawork.instructions.saveGlobal";
pub const read_memory = "metawork.memory.read";
pub const set_memory_enabled = "metawork.memory.setEnabled";
pub const refresh_workspace_skill_catalog = "metawork.workspaces.refreshSkillCatalog";
pub const read_skill_scope = "metawork.skills.readScope";
pub const refresh_skill_catalog = "metawork.skills.refreshCatalog";
pub const set_skill_enabled = "metawork.skills.setEnabled";
pub const choose_skill_import = "metawork.skills.chooseImport";
pub const prepare_skill_import = "metawork.skills.prepareImport";
pub const install_skill = "metawork.skills.install";
pub const reimport_skill = "metawork.skills.reimport";
pub const uninstall_skill = "metawork.skills.uninstall";
pub const uninstall_external_skill = "metawork.skills.uninstallExternal";
pub const retry_skill = "metawork.skills.retry";
pub const export_skill = "metawork.skills.export";
pub const skill_detail = "metawork.skills.detail";
pub const mcp_cancel_installation = "metawork.mcp.cancelInstallation";
pub const office_answer_request = "metawork.office.answerRequest";
pub const mcp_create_stdio_server = "metawork.mcp.createStdioServer";
pub const mcp_create_http_server = "metawork.mcp.createHttpServer";
pub const mcp_probe_http_draft = "metawork.mcp.probeHttpDraft";
pub const mcp_verify_add_http_draft = "metawork.mcp.verifyAndAddHttpDraft";
pub const mcp_update_stdio_connection = "metawork.mcp.updateStdioConnection";
pub const mcp_update_http_connection = "metawork.mcp.updateHttpConnection";
pub const mcp_rename_server = "metawork.mcp.renameServer";
pub const mcp_approve_connection = "metawork.mcp.approveConnection";
pub const mcp_capture_secret = "metawork.mcp.captureSecret";
pub const mcp_authorize_oauth = "metawork.mcp.authorizeOAuth";
pub const mcp_cancel_authorization = "metawork.mcp.cancelAuthorization";
pub const mcp_set_server_enabled = "metawork.mcp.setServerEnabled";
pub const mcp_set_allowed_tools = "metawork.mcp.setAllowedTools";
pub const mcp_remove_server = "metawork.mcp.removeServer";
pub const mcp_test_connection = "metawork.mcp.testConnection";
pub const mcp_apply_configuration = "metawork.mcp.applyConfiguration";
pub const mcp_refresh_catalog = "metawork.mcp.refreshCatalog";
pub const snapshot = "metawork.app.snapshot";
pub const snapshot_chunk = "metawork.app.snapshot.chunk";
pub const file_action = "metawork.files.action";
pub const cancel_file_action = "metawork.files.cancelAction";
pub const register_output = "metawork.outputs.register";
pub const read_run_process = "metawork.tasks.process";
/// What others wrote into the conversation a Task shares, page by page.
pub const read_shared_messages = "metawork.tasks.sharedMessages";
pub const preview_file = "metawork.files.preview";
pub const describe_file = "metawork.files.describe";
pub const list_directory = "metawork.files.listDirectory";
pub const release_preview = "metawork.files.preview.release";
pub const media_thumbnail = "metawork.media.thumbnail";
pub const media_preview = "metawork.media.preview";
pub const diff_file = "metawork.files.diff";
pub const file_changes = "metawork.files.changes";
pub const begin_attachment_add = "metawork.attachments.beginAdd";
pub const append_attachment_add = "metawork.attachments.appendAdd";
pub const finish_attachment_add = "metawork.attachments.finishAdd";
pub const cancel_attachment_add = "metawork.attachments.cancelAdd";
pub const choose_attachments = "metawork.attachments.choose";
pub const add_dropped_attachments = "metawork.attachments.addDropped";
pub const begin_attachment_receive = "metawork.attachments.beginReceive";
pub const append_attachment_receive = "metawork.attachments.appendReceive";
pub const finish_attachment_receive = "metawork.attachments.finishReceive";
pub const cancel_attachment_receive = "metawork.attachments.cancelReceive";
pub const release_attachment = "metawork.attachments.release";
pub const account_begin_login = "metawork.account.beginLogin";
pub const account_cancel_operation = "metawork.account.cancelOperation";
pub const account_retry_refresh = "metawork.account.retryRefresh";
pub const account_refresh_summary = "metawork.account.refreshSummary";
pub const account_open_recharge = "metawork.account.openRecharge";
pub const account_open_account_page = "metawork.account.openAccountPage";
pub const account_open_membership = "metawork.account.openMembership";
pub const models_refresh_catalog = "metawork.models.refreshCatalog";
pub const models_read_load = "metawork.models.readLoad";
pub const models_read_ratios = "metawork.models.readRatios";
pub const models_set_reasoning_effort = "metawork.models.setReasoningEffort";
pub const custom_provider_create = "metawork.models.customProviders.create";
pub const builtin_provider_create = "metawork.models.builtinProviders.create";
pub const builtin_provider_update_base_url = "metawork.models.builtinProviders.updateBaseUrl";
pub const custom_provider_update = "metawork.models.customProviders.update";
pub const custom_provider_replace_credential = "metawork.models.customProviders.replaceCredential";
pub const custom_provider_remove = "metawork.models.customProviders.remove";
pub const custom_model_test = "metawork.models.customModels.test";
pub const custom_model_add = "metawork.models.customModels.add";
pub const custom_model_replace = "metawork.models.customModels.replace";
pub const custom_model_remove = "metawork.models.customModels.remove";
pub const account_logout = "metawork.account.logout";
pub const task_handoff = "metawork.tasks.handoff";
pub const create_task = "metawork.tasks.create";
pub const run = "metawork.tasks.run";
pub const send_input = "metawork.tasks.sendInput";
pub const retry_input = "metawork.tasks.retryInput";
pub const edit_input = "metawork.tasks.editInput";
pub const discard_input_retry = "metawork.tasks.discardInputRetry";
pub const insert_input = "metawork.tasks.insertInput";
pub const interrupt_with_input = "metawork.tasks.interruptWithInput";
pub const withdraw_input = "metawork.tasks.withdrawInput";
pub const stop_input = "metawork.tasks.stopInput";
pub const answer_turn_start = "metawork.tasks.answerTurnStart";
pub const delete_input = "metawork.tasks.deleteInput";
pub const recover_run = "metawork.tasks.recover";
pub const restart_execution = "metawork.execution.restart";
pub const stop = "metawork.tasks.stop";
pub const control_goal = "metawork.tasks.controlGoal";
pub const set_approval_mode = "metawork.tasks.setApprovalMode";
pub const select_task_model = "metawork.tasks.selectModel";
pub const set_task_reasoning_effort = "metawork.tasks.setReasoningEffort";
pub const restore_task = "metawork.tasks.restore";
pub const retry_session_close = "metawork.tasks.retrySessionClose";
pub const compact = "metawork.tasks.compact";
pub const cancel_compact = "metawork.tasks.cancelCompact";
pub const refresh_task_skill_catalog = "metawork.tasks.refreshSkillCatalog";
pub const cancel = "metawork.tasks.cancel";
pub const respond_ui = "metawork.tasks.respondUi";
pub const set_task_project = "metawork.tasks.setProject";
pub const set_task_pinned = "metawork.tasks.setPinned";
pub const rename_task = "metawork.tasks.rename";
pub const archive_task = "metawork.tasks.archive";
pub const mark_task_completion_seen = "metawork.tasks.markCompletionSeen";
/// Which shared conversations are in sight, so that those are watched.
pub const watch_shared_tasks = "metawork.tasks.watchShared";
/// What the user does about one another application has.
pub const act_on_shared_task = "metawork.tasks.actOnShared";
pub const delete_task = "metawork.tasks.delete";
pub const retry_shared_deletion = "metawork.tasks.retrySharedDeletion";
pub const keep_task_unshared = "metawork.tasks.keepUnshared";
pub const recover_task_history = "metawork.tasks.recoverHistory";
pub const create_scheduled_task = "metawork.scheduledTasks.create";
pub const update_scheduled_task = "metawork.scheduledTasks.update";
pub const set_scheduled_task_enabled = "metawork.scheduledTasks.setEnabled";
pub const run_scheduled_task_now = "metawork.scheduledTasks.runNow";
pub const delete_scheduled_task = "metawork.scheduledTasks.delete";
pub const recover_scheduled_task_store = "metawork.scheduledTasks.recoverStore";

pub const product = [_][]const u8{
    ping,
    ping_ack,
    connect,
    disconnect,
    window_chrome_connect,
    window_chrome_refresh,
    window_chrome_control,
    window_chrome_disconnect,
    open_external_link,
    web_page_open,
    web_page_open_file,
    web_page_place,
    web_page_act,
    web_page_close,
    register_notification_text,
    inbox_retry,
    inbox_load_earlier,
    inbox_mark_read,
    inbox_read_conversation,
    inbox_read_task,
    inbox_open_file,
    inbox_send,
    report_renderer_error,
    feedback_submit,
    feedback_describe,
    feedback_stage,
    settings_describe,
    settings_update,
    settings_import_legacy,
    config_recovery_describe,
    config_recovery_acknowledge,
    drafts_describe,
    drafts_read,
    drafts_write,
    drafts_import_legacy,
    identity_legacy_credentials,
    inbox_list_people,
    knowledge_start,
    knowledge_list_spaces,
    knowledge_read_measures,
    knowledge_list_files,
    knowledge_read_file,
    knowledge_create,
    knowledge_edit,
    knowledge_remove,
    knowledge_remove_material,
    knowledge_pick_materials,
    knowledge_begin_upload,
    knowledge_read_upload,
    knowledge_stop_upload,
    choose_workspace,
    add_project,
    open_workspace,
    remove_workspace,
    remove_project,
    set_project_pinned,
    choose_automatic_workspace_root,
    reset_automatic_workspace_root,
    retry_automatic_workspace_root,
    read_global_instructions,
    save_global_instructions,
    read_memory,
    set_memory_enabled,
    refresh_workspace_skill_catalog,
    read_skill_scope,
    refresh_skill_catalog,
    set_skill_enabled,
    choose_skill_import,
    prepare_skill_import,
    install_skill,
    reimport_skill,
    uninstall_skill,
    uninstall_external_skill,
    retry_skill,
    export_skill,
    skill_detail,
    mcp_create_stdio_server,
    mcp_create_http_server,
    mcp_probe_http_draft,
    mcp_verify_add_http_draft,
    mcp_cancel_installation,
    office_answer_request,
    mcp_update_stdio_connection,
    mcp_update_http_connection,
    mcp_rename_server,
    mcp_approve_connection,
    mcp_capture_secret,
    mcp_authorize_oauth,
    mcp_cancel_authorization,
    mcp_set_server_enabled,
    mcp_set_allowed_tools,
    mcp_remove_server,
    mcp_test_connection,
    mcp_apply_configuration,
    mcp_refresh_catalog,
    snapshot,
    snapshot_chunk,
    file_action,
    cancel_file_action,
    register_output,
    read_run_process,
    read_shared_messages,
    preview_file,
    describe_file,
    list_directory,
    release_preview,
    media_thumbnail,
    media_preview,
    diff_file,
    file_changes,
    begin_attachment_add,
    append_attachment_add,
    finish_attachment_add,
    cancel_attachment_add,
    choose_attachments,
    add_dropped_attachments,
    begin_attachment_receive,
    append_attachment_receive,
    finish_attachment_receive,
    cancel_attachment_receive,
    release_attachment,
    account_begin_login,
    account_cancel_operation,
    account_retry_refresh,
    account_refresh_summary,
    account_open_recharge,
    account_open_account_page,
    account_open_membership,
    models_refresh_catalog,
    models_read_load,
    models_read_ratios,
    models_set_reasoning_effort,
    custom_provider_create,
    builtin_provider_create,
    builtin_provider_update_base_url,
    custom_provider_update,
    custom_provider_replace_credential,
    custom_provider_remove,
    custom_model_test,
    custom_model_add,
    custom_model_replace,
    custom_model_remove,
    account_logout,
    create_task,
    task_handoff,
    run,
    send_input,
    retry_input,
    edit_input,
    discard_input_retry,
    insert_input,
    interrupt_with_input,
    withdraw_input,
    stop_input,
    answer_turn_start,
    delete_input,
    recover_run,
    restart_execution,
    stop,
    control_goal,
    set_approval_mode,
    select_task_model,
    set_task_reasoning_effort,
    restore_task,
    retry_session_close,
    compact,
    cancel_compact,
    refresh_task_skill_catalog,
    cancel,
    respond_ui,
    rename_task,
    set_task_project,
    set_task_pinned,
    archive_task,
    mark_task_completion_seen,
    watch_shared_tasks,
    act_on_shared_task,
    delete_task,
    retry_shared_deletion,
    keep_task_unshared,
    recover_task_history,
    create_scheduled_task,
    update_scheduled_task,
    set_scheduled_task_enabled,
    run_scheduled_task_now,
    delete_scheduled_task,
    recover_scheduled_task_store,
};

/// A command identity safe to retain beyond a request's lifetime and log.
pub const Name = @Enum(u8, .exhaustive, &product, &std.simd.iota(u8, product.len));
