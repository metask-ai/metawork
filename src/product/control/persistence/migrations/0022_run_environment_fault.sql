-- AgentCore's environment-fault breaker ends a Run for a Product reason of
-- its own, and the Run keeps the tool and code that tripped it.
ALTER TABLE runs DROP CONSTRAINT runs_cause_domain;
ALTER TABLE runs ADD CONSTRAINT runs_cause_domain CHECK(cause IS NULL OR cause IN ('user_cancel','approval_mode_change','account_logout','edit_and_rerun','timeout','session_close','app_shutdown','event_pipeline_failure','event_payload_too_large','queue_capacity_failure','ui_pipeline_failure','permission_required','agent_failure','provider_failure','tool_failure','image_input_unsupported','stale_catalog','skill_not_found','invalid_skill_arguments','skill_policy_violation','skill_unavailable','conversation_too_large','checkpoint_item_too_large','admission_budget_unknown','max_turns','resource_limit','dependency_contract_failure','environment_unavailable'));
ALTER TABLE runs ADD COLUMN environment_fault_json TEXT;
ALTER TABLE runs ADD CONSTRAINT runs_environment_fault_domain CHECK(environment_fault_json IS NULL OR CASE
    WHEN cause IS NOT 'environment_unavailable' OR typeof(environment_fault_json)<>'text' OR NOT json_valid(environment_fault_json) THEN 0
    ELSE json_type(environment_fault_json)='object' AND json_type(environment_fault_json,'$.tool')='text' AND json_type(environment_fault_json,'$.code')='text' END);
