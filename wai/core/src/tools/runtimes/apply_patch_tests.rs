use super::*;
use crate::tools::sandboxing::SandboxAttempt;
use core_test_support::PathBufExt;
use pretty_assertions::assert_eq;
use std::collections::HashMap;
use wai_protocol::models::PermissionProfile;
use wai_protocol::protocol::GranularApprovalConfig;
use wai_sandboxing::SandboxManager;
use wai_sandboxing::SandboxType;
fn test_turn_environment(environment_id: &str) -> crate::session::turn_context::TurnEnvironment {
    crate::session::turn_context::TurnEnvironment {
        environment_id: environment_id.to_string(),
        environment: std::sync::Arc::new(wai_exec_server::Environment::default_for_tests()),
        cwd: std::env::temp_dir().abs(),
        shell: None,
    }
}

#[tokio::test]
async fn desktop_rechecks_the_same_targets_before_writing() {
    use wai_protocol::dynamic_tools::DynamicToolCallOutputContentItem;
    use wai_protocol::dynamic_tools::DynamicToolResponse;
    use wai_protocol::protocol::EventMsg;

    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("target").abs();
    let (session, mut turn, events) =
        crate::session::tests::make_session_and_context_with_rx().await;
    Arc::make_mut(&mut Arc::get_mut(&mut turn).unwrap().config).island_lane = Some("side".into());
    *session.active_turn.lock().await = Some(crate::state::ActiveTurn::default());
    let ctx = ToolCtx {
        session: session.clone(),
        turn: turn.clone(),
        call_id: "patch".into(),
        tool_name: wai_tools::ToolName::plain("apply_patch"),
    };
    let mut action = ApplyPatchAction::new_add_for_test(&path, "hello".into());
    action.patch = "*** Begin Patch\n*** Add File: target\n+hello\n*** End Patch".into();
    let req = ApplyPatchRequest {
        turn_environment: test_turn_environment(wai_exec_server::LOCAL_ENVIRONMENT_ID),
        action,
        file_paths: vec![path.clone()],
        changes: HashMap::new(),
        exec_approval_requirement: ExecApprovalRequirement::Skip {
            bypass_sandbox: false,
            proposed_execpolicy_amendment: None,
        },
        additional_permissions: None,
        permissions_preapproved: false,
    };
    let attempt = SandboxAttempt {
        sandbox: SandboxType::None,
        permissions: &PermissionProfile::Disabled,
        enforce_managed_network: false,
        manager: &SandboxManager::new(),
        sandbox_cwd: &req.action.cwd,
        workspace_roots: std::slice::from_ref(&req.action.cwd),
        codex_linux_sandbox_exe: None,
        use_legacy_landlock: false,
        network_denial_cancellation_token: None,
    };
    let desktop = async {
        for token in ["original", "changed", "changed", "changed"] {
            let event = events.recv().await.unwrap();
            let EventMsg::IslandToolCallRequest(call) = event.msg else {
                panic!("expected a desktop file check");
            };
            assert_eq!(call.tool, "internal_file_check");
            assert_eq!(call.arguments, serde_json::json!({"paths": [path]}));
            session
                .notify_dynamic_tool_response(
                    &call.call_id,
                    DynamicToolResponse {
                        content_items: vec![DynamicToolCallOutputContentItem::InputText {
                            text: token.into(),
                        }],
                        success: true,
                    },
                )
                .await;
        }
    };
    let patch = async {
        for changed in [true, false] {
            let mut runtime =
                ApplyPatchRuntime::prepare(&session, &turn, &req.turn_environment, &req.file_paths)
                    .await
                    .unwrap();
            let result = runtime.run(&req, &attempt, &ctx).await;
            if changed {
                assert!(matches!(result, Err(ToolError::Rejected(_))));
                assert!(!path.exists());
            } else {
                assert_eq!(result.unwrap().exec_output.exit_code, 0);
                assert_eq!(std::fs::read_to_string(&path).unwrap(), "hello\n");
            }
        }
    };
    tokio::time::timeout(std::time::Duration::from_secs(10), async {
        tokio::join!(desktop, patch)
    })
    .await
    .unwrap();
}

#[test]
fn wants_no_sandbox_approval_granular_respects_sandbox_flag() {
    let runtime = ApplyPatchRuntime::new();
    assert!(runtime.wants_no_sandbox_approval(AskForApproval::OnRequest));
    assert!(
        !runtime.wants_no_sandbox_approval(AskForApproval::Granular(GranularApprovalConfig {
            sandbox_approval: false,
            rules: true,
            skill_approval: true,
            request_permissions: true,
            mcp_elicitations: true,
        }))
    );
    assert!(
        runtime.wants_no_sandbox_approval(AskForApproval::Granular(GranularApprovalConfig {
            sandbox_approval: true,
            rules: true,
            skill_approval: true,
            request_permissions: true,
            mcp_elicitations: true,
        }))
    );
}

#[tokio::test]
async fn guardian_review_request_includes_patch_context() {
    let path = std::env::temp_dir()
        .join("guardian-apply-patch-test.txt")
        .abs();
    let action = ApplyPatchAction::new_add_for_test(&path, "hello".to_string());
    let expected_cwd = action.cwd.clone();
    let expected_patch = action.patch.clone();
    let request = ApplyPatchRequest {
        turn_environment: test_turn_environment(wai_exec_server::LOCAL_ENVIRONMENT_ID),
        action,
        file_paths: vec![path.clone()],
        changes: HashMap::from([(
            path.to_path_buf(),
            FileChange::Add {
                content: "hello".to_string(),
            },
        )]),
        exec_approval_requirement: ExecApprovalRequirement::NeedsApproval {
            reason: None,
            proposed_execpolicy_amendment: None,
        },
        additional_permissions: None,
        permissions_preapproved: false,
    };

    let guardian_request = ApplyPatchRuntime::build_guardian_review_request(&request, "call-1");

    assert_eq!(
        guardian_request,
        GuardianApprovalRequest::ApplyPatch {
            id: "call-1".to_string(),
            cwd: expected_cwd,
            files: request.file_paths,
            patch: expected_patch,
        }
    );
}

#[tokio::test]
async fn permission_request_payload_uses_apply_patch_hook_name_and_aliases() {
    let runtime = ApplyPatchRuntime::new();
    let path = std::env::temp_dir()
        .join("apply-patch-permission-request-payload.txt")
        .abs();
    let action = ApplyPatchAction::new_add_for_test(&path, "hello".to_string());
    let expected_patch = action.patch.clone();
    let req = ApplyPatchRequest {
        turn_environment: test_turn_environment(wai_exec_server::LOCAL_ENVIRONMENT_ID),
        action,
        file_paths: vec![path],
        changes: HashMap::new(),
        exec_approval_requirement: ExecApprovalRequirement::NeedsApproval {
            reason: None,
            proposed_execpolicy_amendment: None,
        },
        additional_permissions: None,
        permissions_preapproved: false,
    };

    let payload = runtime
        .permission_request_payload(&req)
        .expect("permission request payload");

    assert_eq!(payload.tool_name.name(), "apply_patch");
    assert_eq!(
        payload.tool_name.matcher_aliases(),
        &["Write".to_string(), "Edit".to_string()]
    );
    assert_eq!(
        payload.tool_input,
        serde_json::json!({ "command": expected_patch })
    );
}

#[tokio::test]
async fn approval_keys_include_environment_id() {
    let runtime = ApplyPatchRuntime::new();
    let path = std::env::temp_dir()
        .join("apply-patch-approval-key.txt")
        .abs();
    let req = ApplyPatchRequest {
        turn_environment: test_turn_environment("remote"),
        action: ApplyPatchAction::new_add_for_test(&path, "hello".to_string()),
        file_paths: vec![path.clone()],
        changes: HashMap::new(),
        exec_approval_requirement: ExecApprovalRequirement::Skip {
            bypass_sandbox: false,
            proposed_execpolicy_amendment: None,
        },
        additional_permissions: None,
        permissions_preapproved: false,
    };

    let keys = runtime.approval_keys(&req);

    assert_eq!(
        serde_json::to_value(&keys).expect("serialize approval keys"),
        serde_json::json!([
            {
                "environment_id": "remote",
                "path": path,
            }
        ])
    );
}

#[tokio::test]
async fn sandbox_cwd_uses_patch_action_cwd() {
    let runtime = ApplyPatchRuntime::new();
    let path = std::env::temp_dir()
        .join("apply-patch-runtime-sandbox-cwd.txt")
        .abs();
    let req = ApplyPatchRequest {
        turn_environment: test_turn_environment(wai_exec_server::LOCAL_ENVIRONMENT_ID),
        action: ApplyPatchAction::new_add_for_test(&path, "hello".to_string()),
        file_paths: vec![path.clone()],
        changes: HashMap::new(),
        exec_approval_requirement: ExecApprovalRequirement::Skip {
            bypass_sandbox: false,
            proposed_execpolicy_amendment: None,
        },
        additional_permissions: None,
        permissions_preapproved: false,
    };

    assert_eq!(runtime.sandbox_cwd(&req), Some(&req.action.cwd));
}

#[tokio::test]
async fn no_sandbox_attempt_has_no_file_system_context() {
    let path = std::env::temp_dir()
        .join("apply-patch-runtime-none.txt")
        .abs();
    let req = ApplyPatchRequest {
        turn_environment: test_turn_environment(wai_exec_server::LOCAL_ENVIRONMENT_ID),
        action: ApplyPatchAction::new_add_for_test(&path, "hello".to_string()),
        file_paths: vec![path.clone()],
        changes: HashMap::new(),
        exec_approval_requirement: ExecApprovalRequirement::Skip {
            bypass_sandbox: false,
            proposed_execpolicy_amendment: None,
        },
        additional_permissions: None,
        permissions_preapproved: false,
    };
    let permissions = PermissionProfile::Disabled;
    let manager = SandboxManager::new();
    let attempt = SandboxAttempt {
        sandbox: SandboxType::None,
        permissions: &permissions,
        enforce_managed_network: false,
        manager: &manager,
        sandbox_cwd: &path,
        workspace_roots: std::slice::from_ref(&path),
        codex_linux_sandbox_exe: None,
        use_legacy_landlock: false,
        network_denial_cancellation_token: None,
    };

    assert_eq!(
        ApplyPatchRuntime::file_system_sandbox_context_for_attempt(&req, &attempt),
        None
    );
}
